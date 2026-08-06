[CmdletBinding()]
param(
    [ValidateSet('New', 'Prepare', 'Validate', 'Complete', 'List')]
    [string]$Mode = 'List',
    [string]$JobPath,
    [string]$ArticlePath,
    [string]$PlayName,
    [string]$OneLineEffect,
    [string]$TargetUser,
    [string]$UseScenario,
    [string]$SuitablePhotos,
    [string]$CtaText,
    [string]$CtaUrl,
    [string[]]$ImagePath,
    [ValidateSet('可公开', '内部示例', '待确认', '不可公开')]
    [string]$RightsStatus = '待确认',
    [string]$PublishDate
)

$ErrorActionPreference = 'Stop'
$WriterRoot = Split-Path -Parent $PSScriptRoot
$ConfigPath = Join-Path $WriterRoot 'config.json'
$PromptPath = Join-Path $WriterRoot 'prompts\article-writer.md'
$StyleGuidePath = Join-Path $WriterRoot 'prompts\style-guide.md'
$FeishuDocSyncPath = Join-Path $PSScriptRoot 'feishu-doc-sync.ps1'
$WeChatDraftSyncPath = Join-Path $PSScriptRoot 'wechat-draft-sync.ps1'
$CoverGeneratorPath = Join-Path $PSScriptRoot 'cover-generator.ps1'

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "找不到 JSON 文件：$Path"
    }
    return Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json
}

function Write-Utf8File {
    param([string]$Path, [string]$Content)
    $directory = Split-Path -Parent $Path
    if ($directory) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Write-JsonFile {
    param([string]$Path, $Value)
    Write-Utf8File $Path ($Value | ConvertTo-Json -Depth 30)
}

function Get-ConfiguredPath {
    param([string]$Name)
    $relative = $script:Config.paths.$Name
    if ([string]::IsNullOrWhiteSpace("$relative")) {
        throw "config.json 缺少 paths.$Name"
    }
    return Join-Path $WriterRoot "$relative"
}

function Initialize-Directories {
    foreach ($name in @('inbox', 'requests', 'outbox', 'archive', 'state')) {
        New-Item -ItemType Directory -Force -Path (Get-ConfiguredPath $name) | Out-Null
    }
}

function Get-SafeJobId {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw '任务缺少 job_id。'
    }
    if ($Value -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]{2,79}$') {
        throw "job_id 只能使用字母、数字、下划线和连字符，长度为 3—80：$Value"
    }
    return $Value
}

function Resolve-ImagePath {
    param([string]$Path, [string]$BaseDirectory)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $BaseDirectory $Path))
}

function Get-CoverOutputPath {
    param($Job)
    $configured = "$($Job.cover.output_path)"
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        if ([System.IO.Path]::IsPathRooted($configured)) {
            return [System.IO.Path]::GetFullPath($configured)
        }
        return [System.IO.Path]::GetFullPath((Join-Path $WriterRoot $configured))
    }
    $jobId = Get-SafeJobId "$($Job.job_id)"
    $outputName = "$($script:Config.cover_generation.output_name)"
    if ([string]::IsNullOrWhiteSpace($outputName)) { $outputName = 'cover-900x383.png' }
    return Join-Path $WriterRoot "data\assets\$jobId\$outputName"
}

function Assert-Image2Cover {
    param($Job)
    if ("$($Job.cover.engine)" -ne 'codex_image2') {
        throw '任务尚未生成 Image 2 封面。请先按 prompts/cover-image2.md 调用 Image 2，并把 cover.engine 写为 codex_image2。'
    }
    $coverPath = Get-CoverOutputPath $Job
    if (-not (Test-Path -LiteralPath $coverPath -PathType Leaf)) {
        throw "找不到 Image 2 封面：$coverPath"
    }

    Add-Type -AssemblyName System.Drawing | Out-Null
    $image = [System.Drawing.Image]::FromFile($coverPath)
    try {
        $expectedWidth = [int]$script:Config.cover_generation.width
        $expectedHeight = [int]$script:Config.cover_generation.height
        if ($image.Width -ne $expectedWidth -or $image.Height -ne $expectedHeight) {
            throw "Image 2 封面尺寸必须为 $expectedWidth × $expectedHeight，当前为 $($image.Width) × $($image.Height)。"
        }
    } finally {
        $image.Dispose()
    }
    return $coverPath
}

function Test-Job {
    param($Job, [string]$SourcePath)
    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $baseDirectory = Split-Path -Parent $SourcePath

    try { $null = Get-SafeJobId "$($Job.job_id)" } catch { $errors.Add($_.Exception.Message) }
    if ([string]::IsNullOrWhiteSpace("$($Job.play.name)")) {
        $errors.Add('缺少 play.name（玩法名称）。')
    }
    if ([string]::IsNullOrWhiteSpace("$($Job.play.one_line_effect)")) {
        $errors.Add('缺少 play.one_line_effect（一句话效果）。')
    }
    if (@($Job.images).Count -eq 0) {
        $errors.Add('至少需要 1 张例图。')
    }

    $resolvedImages = [System.Collections.Generic.List[object]]::new()
    foreach ($image in @($Job.images)) {
        $resolved = Resolve-ImagePath "$($image.path)" $baseDirectory
        if (-not $resolved -or -not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
            $errors.Add("例图不存在：$($image.path)")
            continue
        }
        $extension = [System.IO.Path]::GetExtension($resolved).ToLowerInvariant()
        if ($extension -notin @('.png', '.jpg', '.jpeg', '.webp')) {
            $errors.Add("不支持的图片格式：$resolved")
        }
        if ("$($image.role)" -notin @($script:Config.image_roles)) {
            $errors.Add("未知图片角色：$($image.role)")
        }
        if ("$($image.rights_status)" -notin @($script:Config.rights_statuses)) {
            $errors.Add("未知授权状态：$($image.rights_status)")
        }
        if ("$($image.rights_status)" -eq '不可公开') {
            $errors.Add("图片标记为不可公开，不能进入公众号写稿任务：$resolved")
        }
        if ("$($image.rights_status)" -eq '待确认') {
            $warnings.Add("图片授权待确认，文章可以起草，但发布前必须人工确认：$resolved")
        }
        if ("$($image.rights_status)" -eq '内部示例') {
            $warnings.Add("图片为内部示例，正文不能包装成真实用户案例：$resolved")
        }
        $resolvedImages.Add([pscustomobject]@{
            path = $resolved.Replace('\', '/')
            role = "$($image.role)"
            rights_status = "$($image.rights_status)"
            description = "$($image.description)"
        })
    }

    $ctaText = "$($Job.cta.text)"
    if ([string]::IsNullOrWhiteSpace($ctaText)) {
        $warnings.Add("未填写 CTA，准备任务时将使用默认文案：$($script:Config.article.default_cta_text)")
    }

    return [pscustomobject]@{
        valid = ($errors.Count -eq 0)
        errors = @($errors)
        warnings = @($warnings)
        images = @($resolvedImages)
    }
}

function Convert-JobToPrompt {
    param($Job, $Check, [string]$SourcePath)
    $brandPath = [System.IO.Path]::GetFullPath("$($script:Config.brand_context)").Replace('\', '/')
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add((Get-Content -Raw -Encoding UTF8 -LiteralPath $PromptPath).Trim())
    if (Test-Path -LiteralPath $StyleGuidePath -PathType Leaf) {
        $lines.Add('')
        $lines.Add('---')
        $lines.Add('')
        $lines.Add((Get-Content -Raw -Encoding UTF8 -LiteralPath $StyleGuidePath).Trim())
    }
    $lines.Add('')
    $lines.Add('---')
    $lines.Add('')
    $lines.Add('# 当前任务')
    $lines.Add('')
    $lines.Add("- 任务 ID：$($Job.job_id)")
    $lines.Add("- 任务文件：$([System.IO.Path]::GetFullPath($SourcePath).Replace('\', '/'))")
    $lines.Add("- 品牌上下文：$brandPath")
    $lines.Add("- 玩法名称：$($Job.play.name)")
    $lines.Add("- 一句话效果：$($Job.play.one_line_effect)")
    $lines.Add("- 目标用户：$($Job.play.target_user)")
    $lines.Add("- 使用场景：$($Job.play.use_scenario)")
    $lines.Add("- 适合照片：$($Job.play.suitable_photos)")
    $lines.Add("- 额外说明：$($Job.play.notes)")
    $cta = if ([string]::IsNullOrWhiteSpace("$($Job.cta.text)")) {
        "$($script:Config.article.default_cta_text)"
    } else { "$($Job.cta.text)" }
    $lines.Add("- CTA：$cta")
    if (-not [string]::IsNullOrWhiteSpace("$($Job.cta.url)")) {
        $lines.Add("- CTA 链接：$($Job.cta.url)")
    }
    $lines.Add("- 正文字数：$($script:Config.article.body_min_chars)—$($script:Config.article.body_max_chars) 个中文字符左右")
    $lines.Add('')
    if (@($Job.play.variants).Count -gt 0) {
        $lines.Add('## 子玩法')
        foreach ($variant in @($Job.play.variants)) {
            $lines.Add("- 名称：$($variant.name)")
            if (-not [string]::IsNullOrWhiteSpace("$($variant.tagline)")) {
                $lines.Add("  - 画面短标题：$($variant.tagline)")
            }
            if (-not [string]::IsNullOrWhiteSpace("$($variant.effect)")) {
                $lines.Add("  - 效果说明：$($variant.effect)")
            }
            if (-not [string]::IsNullOrWhiteSpace("$($variant.image_path)")) {
                $lines.Add("  - 对应图片：$($variant.image_path)")
            }
        }
        $lines.Add('')
    }
    if (@($Job.play.steps).Count -gt 0) {
        $lines.Add('## 做法')
        foreach ($step in @($Job.play.steps)) { $lines.Add("- $step") }
        $lines.Add('')
    }
    if (@($Job.constraints.must_include).Count -gt 0) {
        $lines.Add('## 必须包含')
        foreach ($item in @($Job.constraints.must_include)) { $lines.Add("- $item") }
        $lines.Add('')
    }
    if (@($Job.constraints.must_avoid).Count -gt 0) {
        $lines.Add('## 必须避免')
        foreach ($item in @($Job.constraints.must_avoid)) { $lines.Add("- $item") }
        $lines.Add('')
    }
    $lines.Add('## 例图')
    $number = 0
    foreach ($image in @($Check.images)) {
        $number++
        $lines.Add("$number. $($image.path)")
        $lines.Add("   - 角色：$($image.role)")
        $lines.Add("   - 授权：$($image.rights_status)")
        $lines.Add("   - 说明：$($image.description)")
    }
    if (@($Check.warnings).Count -gt 0) {
        $lines.Add('')
        $lines.Add('## 发布前警告')
        foreach ($warning in @($Check.warnings)) { $lines.Add("- $warning") }
    }
    $lines.Add('')
    $lines.Add('生成后将 Markdown 保存到：')
    $outbox = Get-ConfiguredPath 'outbox'
    $outputPath = [System.IO.Path]::GetFullPath((Join-Path $outbox "$($Job.job_id).md")).Replace('\', '/')
    $lines.Add($outputPath)
    return $lines -join [Environment]::NewLine
}

function Get-ArticleSections {
    param([string]$Content)
    $matches = [regex]::Matches($Content, '(?ms)^## (?<name>备选标题|摘要|正文|配图清单|朋友圈分享文案)\s*\r?\n(?<body>.*?)(?=^## |\z)')
    $sections = @{}
    foreach ($match in $matches) {
        $sections[$match.Groups['name'].Value] = $match.Groups['body'].Value.Trim()
    }
    return $sections
}

function Test-Article {
    param([string]$Content, $Job)
    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    $titleMatch = [regex]::Match($Content, '(?m)^# 推荐标题\s*\r?\n(?<title>[^\r\n]+)')
    if (-not $titleMatch.Success) {
        $errors.Add('缺少“# 推荐标题”或标题正文。')
    } else {
        $title = $titleMatch.Groups['title'].Value.Trim()
        if ($title.Length -lt 8) { $warnings.Add('推荐标题可能过短。') }
        if ($title.Length -gt 40) { $warnings.Add('推荐标题可能过长，发布前请检查公众号显示效果。') }
    }

    $sections = Get-ArticleSections $Content
    foreach ($required in @('备选标题', '摘要', '正文', '配图清单', '朋友圈分享文案')) {
        if (-not $sections.ContainsKey($required) -or [string]::IsNullOrWhiteSpace("$($sections[$required])")) {
            $errors.Add("缺少 [## $required] 内容。")
        }
    }

    if ($sections.ContainsKey('备选标题')) {
        $alternatives = [regex]::Matches("$($sections['备选标题'])", '(?m)^\s*\d+\.\s+.+$')
        if ($alternatives.Count -ne [int]$script:Config.article.alternative_title_count) {
            $errors.Add("备选标题必须正好有 $($script:Config.article.alternative_title_count) 个，当前为 $($alternatives.Count) 个。")
        }
    }

    if ($sections.ContainsKey('正文')) {
        $body = "$($sections['正文'])"
        $bodyWithoutMarkers = [regex]::Replace($body, '【配图\d+：.*?】|【行动入口：.*?】|\s', '')
        if ($bodyWithoutMarkers.Length -lt [int]$script:Config.article.body_min_chars) {
            $errors.Add("正文过短：$($bodyWithoutMarkers.Length) 字，最低要求 $($script:Config.article.body_min_chars) 字。")
        }
        if ($bodyWithoutMarkers.Length -gt [int]$script:Config.article.body_max_chars) {
            $warnings.Add("正文较长：$($bodyWithoutMarkers.Length) 字，建议不超过 $($script:Config.article.body_max_chars) 字。")
        }
        if ($script:Config.article.require_product_intro) {
            foreach ($term in @($script:Config.article.product_intro_terms)) {
                if (-not [string]::IsNullOrWhiteSpace("$term") -and $body -notlike "*$term*") {
                    $errors.Add("正文缺少产品引导词：$term")
                }
            }
        }
        if ($script:Config.article.require_how_to) {
            $howToHeading = "$($script:Config.article.how_to_heading)"
            if (-not [string]::IsNullOrWhiteSpace($howToHeading) -and $body -notlike "*$howToHeading*") {
                $errors.Add("正文缺少制作方法部分：$howToHeading")
            }
        }
        $preferredMax = [int]$script:Config.article.preferred_paragraph_max_chars
        if ($preferredMax -gt 0) {
            $paragraphs = [regex]::Split($body, '\r?\n\s*\r?\n')
            foreach ($paragraph in $paragraphs) {
                $plainParagraph = [regex]::Replace($paragraph, '【.*?】|\s', '')
                if ($plainParagraph.Length -gt $preferredMax) {
                    $warnings.Add("正文存在较长段落（$($plainParagraph.Length) 字），建议控制在 $preferredMax 字以内。")
                }
            }
        }
    }

    foreach ($variant in @($Job.play.variants)) {
        $variantName = "$($variant.name)"
        if (-not [string]::IsNullOrWhiteSpace($variantName) -and $Content -notlike "*$variantName*") {
            $errors.Add("文章缺少子玩法名称：$variantName")
        }
        $tagline = "$($variant.tagline)"
        if (-not [string]::IsNullOrWhiteSpace($tagline) -and $Content -notlike "*$tagline*") {
            $warnings.Add("文章没有使用子玩法的画面短标题：$tagline")
        }
    }

    $ctaMatches = [regex]::Matches($Content, '【行动入口：.+?】')
    if ($ctaMatches.Count -ne 1) {
        $errors.Add("必须且只能有一个 [行动入口]，当前为 $($ctaMatches.Count) 个。")
    }
    $expectedCta = if ([string]::IsNullOrWhiteSpace("$($Job.cta.text)")) {
        "$($script:Config.article.default_cta_text)"
    } else { "$($Job.cta.text)" }
    if ($ctaMatches.Count -eq 1 -and $ctaMatches[0].Value -notlike "*$expectedCta*") {
        $warnings.Add("行动入口没有使用任务指定 CTA：$expectedCta")
    }
    $imageMarkers = [regex]::Matches($Content, '【配图\d+：.+?】')
    if ($imageMarkers.Count -eq 0) {
        $errors.Add('正文至少需要一个配图位置。')
    }

    foreach ($phrase in @($script:Config.forbidden_phrases)) {
        if ($Content -like "*$phrase*") { $errors.Add("命中禁用表达：$phrase") }
    }
    foreach ($pattern in @($script:Config.unsupported_claim_patterns)) {
        if ($Content -like "*$pattern*") { $warnings.Add("出现可能需要证据支持的表达：$pattern") }
    }
    foreach ($phrase in @($Job.constraints.must_include)) {
        if (-not [string]::IsNullOrWhiteSpace("$phrase") -and $Content -notlike "*$phrase*") {
            $warnings.Add("没有出现任务要求包含的表达：$phrase")
        }
    }
    foreach ($phrase in @($Job.constraints.must_avoid)) {
        if (-not [string]::IsNullOrWhiteSpace("$phrase") -and $Content -like "*$phrase*") {
            $errors.Add("命中任务要求避免的表达：$phrase")
        }
    }

    return [pscustomobject]@{
        valid = ($errors.Count -eq 0)
        errors = @($errors)
        warnings = @($warnings)
    }
}

$script:Config = Read-JsonFile $ConfigPath
Initialize-Directories

switch ($Mode) {
    'New' {
        if ([string]::IsNullOrWhiteSpace($PlayName)) { throw 'New 模式必须提供 -PlayName。' }
        if ([string]::IsNullOrWhiteSpace($OneLineEffect)) { throw 'New 模式必须提供 -OneLineEffect。' }
        if (@($ImagePath).Count -eq 0) { throw 'New 模式必须提供至少一个 -ImagePath。' }
        foreach ($path in @($ImagePath)) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "图片不存在：$path" }
        }
        $jobId = "$(Get-Date -Format 'yyyyMMdd-HHmmss')-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        $images = @()
        $index = 0
        foreach ($path in @($ImagePath)) {
            $index++
            $images += [pscustomobject]@{
                path = [System.IO.Path]::GetFullPath($path).Replace('\', '/')
                role = if ($index -eq 1) { 'result' } else { 'other' }
                rights_status = $RightsStatus
                description = ''
            }
        }
        $job = [pscustomobject]@{
            version = 1
            job_id = $jobId
            status = 'pending'
            created_at = [DateTimeOffset]::Now.ToString('o')
            publish_date = if ($PublishDate) { $PublishDate } else { $null }
            play = [pscustomobject]@{
                name = $PlayName
                one_line_effect = $OneLineEffect
                target_user = $TargetUser
                use_scenario = $UseScenario
                suitable_photos = $SuitablePhotos
                steps = @()
                notes = ''
            }
            cta = [pscustomobject]@{
                text = if ($CtaText) { $CtaText } else { "$($script:Config.article.default_cta_text)" }
                url = $CtaUrl
            }
            images = $images
            constraints = [pscustomobject]@{
                must_include = @()
                must_avoid = @()
            }
        }
        $destination = Join-Path (Get-ConfiguredPath 'inbox') "$jobId.json"
        Write-JsonFile $destination $job
        Write-Output "CREATED $destination"
    }
    'Prepare' {
        if ([string]::IsNullOrWhiteSpace($JobPath)) { throw 'Prepare 模式必须提供 -JobPath。' }
        $resolvedJobPath = (Resolve-Path -LiteralPath $JobPath).Path
        $job = Read-JsonFile $resolvedJobPath
        $check = Test-Job $job $resolvedJobPath
        if (-not $check.valid) {
            $job.status = 'needs_input'
            $job | Add-Member -NotePropertyName validation -NotePropertyValue $check -Force
            Write-JsonFile $resolvedJobPath $job
            throw "任务未通过检查：$($check.errors -join '；')"
        }
        $request = Convert-JobToPrompt $job $check $resolvedJobPath
        $requestPath = Join-Path (Get-ConfiguredPath 'requests') "$($job.job_id).md"
        Write-Utf8File $requestPath $request
        $job.status = if ($check.warnings.Count -gt 0) { 'prepared_with_warnings' } else { 'prepared' }
        $job | Add-Member -NotePropertyName prepared_at -NotePropertyValue ([DateTimeOffset]::Now.ToString('o')) -Force
        $job | Add-Member -NotePropertyName request_path -NotePropertyValue ([System.IO.Path]::GetFullPath($requestPath).Replace('\', '/')) -Force
        $job | Add-Member -NotePropertyName validation -NotePropertyValue $check -Force
        Write-JsonFile $resolvedJobPath $job
        Write-Output "PREPARED $requestPath"
        foreach ($warning in @($check.warnings)) { Write-Warning $warning }
    }
    'Validate' {
        if ([string]::IsNullOrWhiteSpace($JobPath)) { throw 'Validate 模式必须提供 -JobPath。' }
        if ([string]::IsNullOrWhiteSpace($ArticlePath)) { throw 'Validate 模式必须提供 -ArticlePath。' }
        $job = Read-JsonFile ((Resolve-Path -LiteralPath $JobPath).Path)
        $content = Get-Content -Raw -Encoding UTF8 -LiteralPath ((Resolve-Path -LiteralPath $ArticlePath).Path)
        $result = Test-Article $content $job
        $result | ConvertTo-Json -Depth 10
        if (-not $result.valid) { exit 2 }
    }
    'Complete' {
        if ([string]::IsNullOrWhiteSpace($JobPath)) { throw 'Complete 模式必须提供 -JobPath。' }
        if ([string]::IsNullOrWhiteSpace($ArticlePath)) { throw 'Complete 模式必须提供 -ArticlePath。' }
        $resolvedJobPath = (Resolve-Path -LiteralPath $JobPath).Path
        $resolvedArticlePath = (Resolve-Path -LiteralPath $ArticlePath).Path
        $job = Read-JsonFile $resolvedJobPath
        $content = Get-Content -Raw -Encoding UTF8 -LiteralPath $resolvedArticlePath
        $result = Test-Article $content $job
        $coverReady = $true
        $coverRequired = [bool]$script:Config.cover_generation.required_on_complete
        if ($result.valid -and $script:Config.cover_generation.enabled) {
            try {
                $coverEngine = "$($script:Config.cover_generation.engine)"
                if ([string]::IsNullOrWhiteSpace($coverEngine)) { $coverEngine = 'system_drawing' }
                switch ($coverEngine) {
                    'codex_image2' {
                        $validatedCoverPath = Assert-Image2Cover $job
                        Write-Output "COVER_READY $($validatedCoverPath.Replace('\', '/'))"
                    }
                    'system_drawing' {
                        & $CoverGeneratorPath -JobPath $resolvedJobPath -ArticlePath $resolvedArticlePath
                        $job = Read-JsonFile $resolvedJobPath
                    }
                    default {
                        throw "不支持的封面生成引擎：$coverEngine"
                    }
                }
                $job.PSObject.Properties.Remove('cover_generation_error')
                $job.PSObject.Properties.Remove('cover_generation_failed_at')
            } catch {
                $coverReady = $false
                $job = Read-JsonFile $resolvedJobPath
                $job | Add-Member -NotePropertyName cover_generation_error -NotePropertyValue $_.Exception.Message -Force
                $job | Add-Member -NotePropertyName cover_generation_failed_at -NotePropertyValue ([DateTimeOffset]::Now.ToString('o')) -Force
                Write-Warning "文章已通过检查，但公众号封面生成失败：$($_.Exception.Message)"
            }
        }
        $completionReady = $result.valid -and ($coverReady -or -not $coverRequired)
        $job.status = if ($completionReady) { 'ready_for_review' } else { 'needs_revision' }
        $job | Add-Member -NotePropertyName article_path -NotePropertyValue ($resolvedArticlePath.Replace('\', '/')) -Force
        $job | Add-Member -NotePropertyName completed_at -NotePropertyValue ([DateTimeOffset]::Now.ToString('o')) -Force
        $job | Add-Member -NotePropertyName article_validation -NotePropertyValue $result -Force
        Write-JsonFile $resolvedJobPath $job
        if ($completionReady) {
            Write-Output "READY_FOR_REVIEW $resolvedArticlePath"
            Write-Output 'LOCAL_ONLY：Complete 兼容模式不会同步飞书或公众号。公众号同步请使用 article-workflow.ps1 -Mode Sync -Approved。'
        } else {
            $reasons = @($result.errors)
            if ($result.valid -and -not $coverReady -and $coverRequired) {
                $reasons += '公众号封面生成失败'
            }
            Write-Output "NEEDS_REVISION $($reasons -join '；')"
            exit 2
        }
    }
    'List' {
        $jobs = @()
        foreach ($directory in @((Get-ConfiguredPath 'inbox'), (Get-ConfiguredPath 'archive'))) {
            foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
                try {
                    $job = Read-JsonFile $file.FullName
                    $jobs += [pscustomobject]@{
                        job_id = $job.job_id
                        status = $job.status
                        play_name = $job.play.name
                        publish_date = $job.publish_date
                        path = $file.FullName
                    }
                } catch {
                    $jobs += [pscustomobject]@{
                        job_id = $file.BaseName
                        status = 'invalid_json'
                        play_name = ''
                        publish_date = ''
                        path = $file.FullName
                    }
                }
            }
        }
        if ($jobs.Count -eq 0) {
            Write-Output '没有文章任务。'
        } else {
            $jobs | Sort-Object path | Format-Table -AutoSize
        }
    }
}
