[CmdletBinding()]
param(
    [ValidateSet('Draft', 'Cover', 'Layout', 'Sync', 'Status')]
    [string]$Mode = 'Status',
    [Parameter(Mandatory = $true)]
    [string]$JobPath,
    [string]$ArticlePath,
    [switch]$Approved
)

$ErrorActionPreference = 'Stop'
$WriterRoot = Split-Path -Parent $PSScriptRoot
$ConfigPath = Join-Path $WriterRoot 'config.json'
$LegacyPipelinePath = Join-Path $PSScriptRoot 'article-pipeline.ps1'
$WeChatSyncPath = Join-Path $PSScriptRoot 'wechat-draft-sync.ps1'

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
    if ($directory) { New-Item -ItemType Directory -Force -Path $directory | Out-Null }
    $temporary = "$Path.tmp"
    [System.IO.File]::WriteAllText($temporary, $Content, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Force -LiteralPath $temporary -Destination $Path
}

function Write-JsonFile {
    param([string]$Path, $Value)
    Write-Utf8File $Path ($Value | ConvertTo-Json -Depth 50)
}

function Add-DefaultProperty {
    param($Object, [string]$Name, $Value)
    if ($null -eq $Object.PSObject.Properties[$Name] -or $null -eq $Object.$Name) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Get-HashText {
    param([string[]]$Items)
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Items -join "`n"))
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-FileHashValue {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Get-ArticleTitle {
    param([string]$Path)
    $content = Get-Content -Raw -Encoding UTF8 -LiteralPath $Path
    $match = [regex]::Match($content, '(?m)^# 推荐标题\s*\r?\n(?<title>[^\r\n]+)')
    if (-not $match.Success) { throw '文章缺少推荐标题。' }
    return $match.Groups['title'].Value.Trim()
}

function Get-NormalizedPath {
    param([string]$Path)
    return [System.IO.Path]::GetFullPath($Path).Replace('\', '/')
}

function Resolve-ArticleFile {
    param($Job, [string]$ExplicitPath)
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        return [System.IO.Path]::GetFullPath($ExplicitPath)
    }
    if (-not [string]::IsNullOrWhiteSpace("$($Job.article_path)")) {
        return [System.IO.Path]::GetFullPath("$($Job.article_path)")
    }
    return Join-Path $WriterRoot "data\outbox\$($Job.job_id).md"
}

function Resolve-CoverFile {
    param($Job)
    $configured = "$($Job.cover.output_path)"
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        if ([System.IO.Path]::IsPathRooted($configured)) { return [System.IO.Path]::GetFullPath($configured) }
        return Join-Path $WriterRoot $configured
    }
    $name = "$($script:Config.cover_generation.output_name)"
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'cover-900x383.png' }
    return Join-Path $WriterRoot "data\assets\$($Job.job_id)\$name"
}

function Resolve-LayoutFile {
    param($Job)
    $configured = "$($Job.wechat_html.output_path)"
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        if ([System.IO.Path]::IsPathRooted($configured)) { return [System.IO.Path]::GetFullPath($configured) }
        return Join-Path $WriterRoot $configured
    }
    return Join-Path $WriterRoot "data\outbox\$($Job.job_id).gzh.html"
}

function Resolve-PreviewFile {
    param($Job, [string]$LayoutPath)
    $configured = "$($Job.wechat_html.preview_path)"
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        if ([System.IO.Path]::IsPathRooted($configured)) { return [System.IO.Path]::GetFullPath($configured) }
        return Join-Path $WriterRoot $configured
    }
    $directory = Split-Path -Parent $LayoutPath
    $name = [System.IO.Path]::GetFileNameWithoutExtension($LayoutPath)
    return Join-Path $directory "${name}_预览.html"
}

function Initialize-JobArtifacts {
    param($Job)
    $assetDirectory = Join-Path $WriterRoot "data\assets\$($Job.job_id)"
    $coverOutput = Join-Path $assetDirectory "$($script:Config.cover_generation.output_name)"
    $images = @($Job.images)
    $preferredSource = @($images | Where-Object { "$($_.role)" -eq 'result' } | Select-Object -First 1)
    if ($preferredSource.Count -eq 0) { $preferredSource = @($images | Select-Object -First 1) }
    $sourcePath = if ($preferredSource.Count -gt 0) { "$($preferredSource[0].path)" } else { '' }
    $supporting = @($images | ForEach-Object { "$($_.path)" } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne $sourcePath } | Select-Object -First ([int]$script:Config.cover_generation.max_supporting_images))

    if ($null -eq $Job.cover) {
        $Job | Add-Member -NotePropertyName cover -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    Add-DefaultProperty $Job.cover 'engine' "$($script:Config.cover_generation.engine)"
    Add-DefaultProperty $Job.cover 'model' "$($script:Config.cover_generation.model)"
    Add-DefaultProperty $Job.cover 'source_image_path' $sourcePath
    Add-DefaultProperty $Job.cover 'supporting_image_paths' $supporting
    Add-DefaultProperty $Job.cover 'output_path' (Get-NormalizedPath $coverOutput)
    Add-DefaultProperty $Job.cover 'width' ([int]$script:Config.cover_generation.width)
    Add-DefaultProperty $Job.cover 'height' ([int]$script:Config.cover_generation.height)
    Add-DefaultProperty $Job.cover 'aspect_ratio' "$($script:Config.cover_generation.aspect_ratio)"

    if ($null -eq $Job.wechat_html) {
        $Job | Add-Member -NotePropertyName wechat_html -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $layoutPath = Join-Path $WriterRoot "data\outbox\$($Job.job_id).gzh.html"
    $previewPath = Join-Path $WriterRoot "data\outbox\$($Job.job_id).gzh_预览.html"
    Add-DefaultProperty $Job.wechat_html 'engine' "$($script:Config.wechat_layout.engine)"
    Add-DefaultProperty $Job.wechat_html 'theme' "$($script:Config.wechat_layout.theme)"
    Add-DefaultProperty $Job.wechat_html 'primary_color' "$($script:Config.wechat_layout.primary_color)"
    Add-DefaultProperty $Job.wechat_html 'output_path' (Get-NormalizedPath $layoutPath)
    Add-DefaultProperty $Job.wechat_html 'preview_path' (Get-NormalizedPath $previewPath)

    if ($null -eq $Job.workflow) {
        $Job | Add-Member -NotePropertyName workflow -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    foreach ($step in @('article', 'cover', 'layout', 'sync')) {
        if ($null -eq $Job.workflow.PSObject.Properties[$step] -or $null -eq $Job.workflow.$step) {
            $Job.workflow | Add-Member -NotePropertyName $step -NotePropertyValue ([pscustomobject]@{ status = 'pending' }) -Force
        }
    }
    return $Job
}

function Set-WorkflowStep {
    param($Job, [string]$Name, $Value)
    $Job.workflow | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

function Invoke-LegacyMode {
    param([string]$LegacyMode, [string]$ResolvedJobPath, [string]$ResolvedArticlePath = '')
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $LegacyPipelinePath, '-Mode', $LegacyMode, '-JobPath', $ResolvedJobPath)
    if (-not [string]::IsNullOrWhiteSpace($ResolvedArticlePath)) {
        $arguments += @('-ArticlePath', $ResolvedArticlePath)
    }
    $output = & powershell.exe @arguments 2>&1
    $exitCode = $LASTEXITCODE
    foreach ($line in @($output)) { Write-Output $line }
    if ($exitCode -ne 0) { throw "文章 $LegacyMode 检查失败，退出码：$exitCode" }
}

function Get-ImageSignatures {
    param($Job)
    $items = [System.Collections.Generic.List[string]]::new()
    foreach ($image in @($Job.images)) {
        $path = "$($image.path)"
        $items.Add("$path|$(Get-FileHashValue $path)")
    }
    return @($items)
}

function Get-CoverInputHash {
    param($Job, [string]$ResolvedArticlePath)
    $items = [System.Collections.Generic.List[string]]::new()
    $items.Add("title=$(Get-ArticleTitle $ResolvedArticlePath)")
    $items.Add("short_title=$($Job.cover.title)")
    $items.Add("theme=$($Job.cover.theme)")
    $items.Add("size=$($script:Config.cover_generation.width)x$($script:Config.cover_generation.height)")
    foreach ($item in @(Get-ImageSignatures $Job)) { $items.Add($item) }
    return Get-HashText @($items)
}

function Get-LayoutInputHash {
    param($Job, [string]$ResolvedArticlePath)
    $items = [System.Collections.Generic.List[string]]::new()
    $items.Add("article=$(Get-FileHashValue $ResolvedArticlePath)")
    $items.Add("theme=$($Job.wechat_html.theme)")
    $items.Add("primary=$($Job.wechat_html.primary_color)")
    foreach ($item in @(Get-ImageSignatures $Job)) { $items.Add($item) }
    return Get-HashText @($items)
}

function Get-SyncInputHash {
    param([string]$ResolvedArticlePath, [string]$CoverPath, [string]$LayoutPath)
    return Get-HashText @(
        "article=$(Get-FileHashValue $ResolvedArticlePath)",
        "cover=$(Get-FileHashValue $CoverPath)",
        "layout=$(Get-FileHashValue $LayoutPath)"
    )
}

function Assert-ArticleCurrent {
    param($Job, [string]$ResolvedArticlePath)
    if (-not (Test-Path -LiteralPath $ResolvedArticlePath -PathType Leaf)) {
        throw "尚未生成文章初稿：$ResolvedArticlePath"
    }
    $currentHash = Get-FileHashValue $ResolvedArticlePath
    if ("$($Job.workflow.article.status)" -ne 'ready' -or "$($Job.workflow.article.content_hash)" -ne $currentHash) {
        throw '文章初稿尚未确认，或确认后又发生了修改。请先运行 Draft。'
    }
}

function Assert-CoverFile {
    param($Job, [string]$CoverPath)
    if ("$($Job.cover.engine)" -ne 'codex_image2') {
        throw '封面必须使用 Image 2 生成，并把 cover.engine 设为 codex_image2。'
    }
    if (-not (Test-Path -LiteralPath $CoverPath -PathType Leaf)) {
        throw "尚未生成封面：$CoverPath"
    }
    Add-Type -AssemblyName System.Drawing | Out-Null
    $image = [System.Drawing.Image]::FromFile($CoverPath)
    try {
        $width = [int]$script:Config.cover_generation.width
        $height = [int]$script:Config.cover_generation.height
        if ($image.Width -ne $width -or $image.Height -ne $height) {
            throw "封面尺寸必须为 $width × $height，当前为 $($image.Width) × $($image.Height)。"
        }
    } finally {
        $image.Dispose()
    }
}

function Assert-LayoutFile {
    param($Job, [string]$LayoutPath, [string]$PreviewPath)
    if (-not (Test-Path -LiteralPath $LayoutPath -PathType Leaf)) {
        throw "尚未生成公众号排版：$LayoutPath"
    }
    $html = Get-Content -Raw -Encoding UTF8 -LiteralPath $LayoutPath
    $forbidden = @(
        '<\/?(?:html|head|body|style|script|div)\b',
        '\s(?:class|id)\s*=',
        'display\s*:\s*grid',
        'position\s*:\s*(?:absolute|fixed|sticky)'
    )
    foreach ($pattern in $forbidden) {
        if ($html -match $pattern) { throw "排版 HTML 命中公众号禁用结构：$pattern" }
    }
    if ($html -notmatch '<section\b') { throw '排版 HTML 缺少 section 正文容器。' }
    if ($html -notmatch '<span\s+leaf=') { throw '排版 HTML 缺少 span leaf 文字包裹。' }
    $primary = "$($Job.wechat_html.primary_color)"
    if (-not [string]::IsNullOrWhiteSpace($primary) -and $html -notmatch [regex]::Escape($primary)) {
        throw "排版 HTML 没有使用主题色：$primary"
    }
    foreach ($match in [regex]::Matches($html, '(?is)<img\b[^>]*?\bsrc=["''](?<src>[^"'']+)["'']')) {
        $src = [System.Net.WebUtility]::HtmlDecode($match.Groups['src'].Value)
        if ($src -match '^https?://') { continue }
        $local = if ([System.IO.Path]::IsPathRooted($src)) { $src } else { Join-Path $WriterRoot $src }
        if (-not (Test-Path -LiteralPath $local -PathType Leaf)) { throw "排版图片不存在：$src" }
    }

    $validator = "$($script:Config.wechat_layout.validator_path)"
    if (-not [string]::IsNullOrWhiteSpace($validator) -and (Test-Path -LiteralPath $validator -PathType Leaf)) {
        $previousEncoding = $env:PYTHONIOENCODING
        try {
            $env:PYTHONIOENCODING = 'utf-8'
            & python $validator $LayoutPath
            if ($LASTEXITCODE -ne 0) { throw 'gzh-design 排版校验失败。' }
        } finally {
            $env:PYTHONIOENCODING = $previousEncoding
        }
    }

    if ([bool]$script:Config.wechat_layout.generate_preview -and -not (Test-Path -LiteralPath $PreviewPath -PathType Leaf)) {
        $wrapper = "$($script:Config.wechat_layout.preview_wrapper_path)"
        if (-not [string]::IsNullOrWhiteSpace($wrapper) -and (Test-Path -LiteralPath $wrapper -PathType Leaf)) {
            $previousEncoding = $env:PYTHONIOENCODING
            try {
                $env:PYTHONIOENCODING = 'utf-8'
                & python $wrapper $LayoutPath
                if ($LASTEXITCODE -ne 0) { throw '排版预览生成失败。' }
            } finally {
                $env:PYTHONIOENCODING = $previousEncoding
            }
        }
    }
    if ([bool]$script:Config.wechat_layout.generate_preview -and -not (Test-Path -LiteralPath $PreviewPath -PathType Leaf)) {
        throw "排版预览不存在：$PreviewPath"
    }
}

function Test-StepCurrent {
    param($Step, [string]$InputHash, [string]$FileHash = '')
    if ("$($Step.status)" -ne 'ready') { return $false }
    if (-not [string]::IsNullOrWhiteSpace($InputHash) -and "$($Step.input_hash)" -ne $InputHash) { return $false }
    if (-not [string]::IsNullOrWhiteSpace($FileHash) -and "$($Step.file_hash)" -ne $FileHash) { return $false }
    return $true
}

$script:Config = Read-JsonFile $ConfigPath
$resolvedJobPath = (Resolve-Path -LiteralPath $JobPath).Path
$job = Initialize-JobArtifacts (Read-JsonFile $resolvedJobPath)
$resolvedArticlePath = Resolve-ArticleFile $job $ArticlePath
$coverPath = Resolve-CoverFile $job
$layoutPath = Resolve-LayoutFile $job
$previewPath = Resolve-PreviewFile $job $layoutPath

switch ($Mode) {
    'Draft' {
        Write-JsonFile $resolvedJobPath $job
        if (-not (Test-Path -LiteralPath $resolvedArticlePath -PathType Leaf)) {
            Invoke-LegacyMode 'Prepare' $resolvedJobPath
            $job = Initialize-JobArtifacts (Read-JsonFile $resolvedJobPath)
            Set-WorkflowStep $job 'article' ([pscustomobject]@{
                status = 'requested'
                requested_at = [DateTimeOffset]::Now.ToString('o')
                output_path = Get-NormalizedPath $resolvedArticlePath
            })
            $job.status = 'draft_requested'
            Write-JsonFile $resolvedJobPath $job
            Write-Output "DRAFT_REQUESTED $($job.request_path)"
            break
        }

        Invoke-LegacyMode 'Validate' $resolvedJobPath $resolvedArticlePath
        $newArticleHash = Get-FileHashValue $resolvedArticlePath
        $newTitleHash = Get-HashText @((Get-ArticleTitle $resolvedArticlePath))
        $previousArticleHash = "$($job.workflow.article.content_hash)"
        $previousTitleHash = "$($job.workflow.article.title_hash)"
        Set-WorkflowStep $job 'article' ([pscustomobject]@{
            status = 'ready'
            content_hash = $newArticleHash
            title_hash = $newTitleHash
            ready_at = [DateTimeOffset]::Now.ToString('o')
            output_path = Get-NormalizedPath $resolvedArticlePath
        })
        if (-not [string]::IsNullOrWhiteSpace($previousArticleHash) -and $previousArticleHash -ne $newArticleHash) {
            Set-WorkflowStep $job 'layout' ([pscustomobject]@{ status = 'stale'; reason = 'article_changed' })
            Set-WorkflowStep $job 'sync' ([pscustomobject]@{ status = 'stale'; reason = 'article_changed' })
        }
        if (-not [string]::IsNullOrWhiteSpace($previousTitleHash) -and $previousTitleHash -ne $newTitleHash) {
            Set-WorkflowStep $job 'cover' ([pscustomobject]@{ status = 'stale'; reason = 'title_changed' })
        }
        $job.status = 'copy_ready'
        $job | Add-Member -NotePropertyName article_path -NotePropertyValue (Get-NormalizedPath $resolvedArticlePath) -Force
        Write-JsonFile $resolvedJobPath $job
        Write-Output "DRAFT_READY $resolvedArticlePath"
    }

    'Cover' {
        Assert-ArticleCurrent $job $resolvedArticlePath
        $inputHash = Get-CoverInputHash $job $resolvedArticlePath
        $previousFileHash = "$($job.workflow.cover.file_hash)"
        Assert-CoverFile $job $coverPath
        $fileHash = Get-FileHashValue $coverPath
        if ("$($job.workflow.cover.status)" -eq 'ready' -and "$($job.workflow.cover.input_hash)" -eq $inputHash -and $previousFileHash -eq $fileHash) {
            Write-Output "COVER_UNCHANGED $coverPath"
            break
        }
        if (-not [string]::IsNullOrWhiteSpace($previousFileHash) -and "$($job.workflow.cover.input_hash)" -ne $inputHash -and $previousFileHash -eq $fileHash) {
            throw '封面输入已经变化，但封面文件没有重新生成。请先重新生成封面，再运行 Cover。'
        }
        Set-WorkflowStep $job 'cover' ([pscustomobject]@{
            status = 'ready'
            input_hash = $inputHash
            file_hash = $fileHash
            ready_at = [DateTimeOffset]::Now.ToString('o')
            output_path = Get-NormalizedPath $coverPath
        })
        Set-WorkflowStep $job 'sync' ([pscustomobject]@{ status = 'stale'; reason = 'cover_changed' })
        $job.status = if ("$($job.workflow.layout.status)" -eq 'ready') { 'ready_to_sync' } else { 'cover_ready' }
        Write-JsonFile $resolvedJobPath $job
        Write-Output "COVER_READY $coverPath"
    }

    'Layout' {
        Assert-ArticleCurrent $job $resolvedArticlePath
        $inputHash = Get-LayoutInputHash $job $resolvedArticlePath
        $previousFileHash = "$($job.workflow.layout.file_hash)"
        Assert-LayoutFile $job $layoutPath $previewPath
        $fileHash = Get-FileHashValue $layoutPath
        if ("$($job.workflow.layout.status)" -eq 'ready' -and "$($job.workflow.layout.input_hash)" -eq $inputHash -and $previousFileHash -eq $fileHash) {
            Write-Output "LAYOUT_UNCHANGED $layoutPath"
            break
        }
        if (-not [string]::IsNullOrWhiteSpace($previousFileHash) -and "$($job.workflow.layout.input_hash)" -ne $inputHash -and $previousFileHash -eq $fileHash) {
            throw '正文或素材已经变化，但排版文件没有重新生成。请先重新排版，再运行 Layout。'
        }
        Set-WorkflowStep $job 'layout' ([pscustomobject]@{
            status = 'ready'
            input_hash = $inputHash
            file_hash = $fileHash
            ready_at = [DateTimeOffset]::Now.ToString('o')
            output_path = Get-NormalizedPath $layoutPath
            preview_path = Get-NormalizedPath $previewPath
        })
        Set-WorkflowStep $job 'sync' ([pscustomobject]@{ status = 'stale'; reason = 'layout_changed' })
        $job.status = if ("$($job.workflow.cover.status)" -eq 'ready') { 'ready_to_sync' } else { 'layout_ready' }
        Write-JsonFile $resolvedJobPath $job
        Write-Output "LAYOUT_READY $layoutPath"
        Write-Output "PREVIEW_READY $previewPath"
    }

    'Sync' {
        if (-not $Approved) {
            throw 'Sync 必须显式提供 -Approved。只有用户明确要求“进公众号草稿箱”时才能使用。'
        }
        Assert-ArticleCurrent $job $resolvedArticlePath
        Assert-CoverFile $job $coverPath
        Assert-LayoutFile $job $layoutPath $previewPath
        $coverInputHash = Get-CoverInputHash $job $resolvedArticlePath
        $layoutInputHash = Get-LayoutInputHash $job $resolvedArticlePath
        if (-not (Test-StepCurrent $job.workflow.cover $coverInputHash (Get-FileHashValue $coverPath))) {
            throw '封面步骤尚未确认或已经过期，请先运行 Cover。'
        }
        if (-not (Test-StepCurrent $job.workflow.layout $layoutInputHash (Get-FileHashValue $layoutPath))) {
            throw '排版步骤尚未确认或已经过期，请先运行 Layout。'
        }
        $syncInputHash = Get-SyncInputHash $resolvedArticlePath $coverPath $layoutPath
        if ("$($job.workflow.sync.status)" -eq 'ready' -and "$($job.workflow.sync.input_hash)" -eq $syncInputHash) {
            Write-Output "SYNC_UNCHANGED $($job.wechat_draft.media_id)"
            break
        }
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WeChatSyncPath -Mode Sync -JobPath $resolvedJobPath -ArticlePath $resolvedArticlePath -Approved 2>&1
        $exitCode = $LASTEXITCODE
        foreach ($line in @($output)) { Write-Output $line }
        if ($exitCode -ne 0) { throw "公众号草稿箱同步失败，退出码：$exitCode" }
        $job = Initialize-JobArtifacts (Read-JsonFile $resolvedJobPath)
        Set-WorkflowStep $job 'sync' ([pscustomobject]@{
            status = 'ready'
            input_hash = $syncInputHash
            synced_at = [DateTimeOffset]::Now.ToString('o')
            media_id = "$($job.wechat_draft.media_id)"
        })
        $job.status = 'synced'
        Write-JsonFile $resolvedJobPath $job
        Write-Output "SYNC_READY $($job.wechat_draft.media_id)"
    }

    'Status' {
        $articleExists = Test-Path -LiteralPath $resolvedArticlePath -PathType Leaf
        $coverExists = Test-Path -LiteralPath $coverPath -PathType Leaf
        $layoutExists = Test-Path -LiteralPath $layoutPath -PathType Leaf
        $previewExists = Test-Path -LiteralPath $previewPath -PathType Leaf
        $articleCurrent = $articleExists -and "$($job.workflow.article.status)" -eq 'ready' -and "$($job.workflow.article.content_hash)" -eq (Get-FileHashValue $resolvedArticlePath)
        $coverCurrent = $false
        $layoutCurrent = $false
        $syncCurrent = $false
        if ($articleExists -and $coverExists) {
            $coverCurrent = Test-StepCurrent $job.workflow.cover (Get-CoverInputHash $job $resolvedArticlePath) (Get-FileHashValue $coverPath)
        }
        if ($articleExists -and $layoutExists) {
            $layoutCurrent = Test-StepCurrent $job.workflow.layout (Get-LayoutInputHash $job $resolvedArticlePath) (Get-FileHashValue $layoutPath)
        }
        if ($articleExists -and $coverExists -and $layoutExists) {
            $syncCurrent = "$($job.workflow.sync.status)" -eq 'ready' -and "$($job.workflow.sync.input_hash)" -eq (Get-SyncInputHash $resolvedArticlePath $coverPath $layoutPath)
        }
        $nextAction = if (-not $articleCurrent) {
            '运行 Draft：生成或确认初稿'
        } elseif (-not $coverCurrent) {
            '生成封面后运行 Cover'
        } elseif (-not $layoutCurrent) {
            '生成排版后运行 Layout'
        } elseif (-not $syncCurrent) {
            '确认后运行 Sync -Approved'
        } else {
            '已同步，无需操作'
        }
        [pscustomobject]@{
            job_id = "$($job.job_id)"
            job_status = "$($job.status)"
            article = [pscustomobject]@{ ready = $articleCurrent; exists = $articleExists; path = Get-NormalizedPath $resolvedArticlePath }
            cover = [pscustomobject]@{ ready = $coverCurrent; exists = $coverExists; path = Get-NormalizedPath $coverPath }
            layout = [pscustomobject]@{ ready = $layoutCurrent; exists = $layoutExists; path = Get-NormalizedPath $layoutPath; preview_exists = $previewExists }
            sync = [pscustomobject]@{ ready = $syncCurrent; media_id = "$($job.wechat_draft.media_id)" }
            next_action = $nextAction
        } | ConvertTo-Json -Depth 10
    }
}
