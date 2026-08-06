[CmdletBinding()]
param(
    [ValidateSet('Check', 'Sync')]
    [string]$Mode = 'Sync',
    [string]$JobPath,
    [string]$ArticlePath,
    [switch]$Approved
)

$ErrorActionPreference = 'Stop'
$WriterRoot = Split-Path -Parent $PSScriptRoot
$ConfigPath = Join-Path $WriterRoot 'config.json'
$SecretPath = Join-Path $env:LOCALAPPDATA 'WeChatOfficialAccountAutomation\wechat-app-secret.dpapi'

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
    $temporary = "$Path.tmp"
    [System.IO.File]::WriteAllText($temporary, $Content, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Force -LiteralPath $temporary -Destination $Path
}

function Write-JsonFile {
    param([string]$Path, $Value)
    Write-Utf8File $Path ($Value | ConvertTo-Json -Depth 50)
}

function Get-SecretPlaintext {
    if (-not (Test-Path -LiteralPath $SecretPath -PathType Leaf)) {
        throw "找不到本机加密的公众号 AppSecret：$SecretPath"
    }
    $secure = (Get-Content -Raw -Encoding UTF8 -LiteralPath $SecretPath).Trim() | ConvertTo-SecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        if ([string]::IsNullOrWhiteSpace($plain)) {
            throw '本机加密的公众号 AppSecret 为空。'
        }
        return $plain.Trim()
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
}

function Connect-WeChat {
    $secret = Get-SecretPlaintext
    try {
        $body = @{
            grant_type = 'client_credential'
            appid = "$($script:SyncConfig.app_id)"
            secret = $secret
            force_refresh = $false
        } | ConvertTo-Json -Compress
        $response = Invoke-RestMethod `
            -Method Post `
            -Uri 'https://api.weixin.qq.com/cgi-bin/stable_token' `
            -ContentType 'application/json; charset=utf-8' `
            -Body $body
        if ($response.errcode) {
            throw "公众号认证失败：errcode=$($response.errcode), errmsg=$($response.errmsg)"
        }
        if ([string]::IsNullOrWhiteSpace("$($response.access_token)")) {
            throw '公众号认证失败：没有返回 access_token。'
        }
        $script:AccessToken = "$($response.access_token)"
    } finally {
        $secret = $null
    }
}

function Invoke-WeChatJson {
    param(
        [ValidateSet('GET', 'POST')]
        [string]$Method,
        [string]$Path,
        $Body = $null
    )
    $separator = if ($Path.Contains('?')) { '&' } else { '?' }
    $uri = "https://api.weixin.qq.com$Path$separator" + "access_token=$([uri]::EscapeDataString($script:AccessToken))"
    if ($null -eq $Body) {
        $response = Invoke-RestMethod -Method $Method -Uri $uri
    } else {
        $json = $Body | ConvertTo-Json -Depth 50 -Compress
        $response = Invoke-RestMethod -Method $Method -Uri $uri -ContentType 'application/json; charset=utf-8' -Body $json
    }
    if ($response.errcode) {
        throw "公众号接口失败：$Method $Path；errcode=$($response.errcode), errmsg=$($response.errmsg)"
    }
    return $response
}

function Send-WeChatFile {
    param(
        [string]$Path,
        [string]$ApiPath,
        [string]$FieldName = 'media'
    )
    $file = Get-Item -LiteralPath $Path
    $uri = "https://api.weixin.qq.com$ApiPath" +
        $(if ($ApiPath.Contains('?')) { '&' } else { '?' }) +
        "access_token=$([uri]::EscapeDataString($script:AccessToken))"
    $form = "$FieldName=@$($file.FullName)"
    $json = & curl.exe --silent --show-error --request POST --form $form $uri
    if ($LASTEXITCODE -ne 0) {
        throw "公众号图片上传失败：curl 退出码 $LASTEXITCODE"
    }
    $payload = $json | ConvertFrom-Json
    if ($payload.errcode) {
        throw "公众号图片上传失败：errcode=$($payload.errcode), errmsg=$($payload.errmsg)"
    }
    return $payload
}

function Convert-CoverToJpeg {
    param([string]$SourcePath)
    Add-Type -AssemblyName System.Drawing
    $destination = Join-Path ([System.IO.Path]::GetTempPath()) "wechat-cover-$([guid]::NewGuid().ToString('N')).jpg"
    $targetWidth = [int]$script:Config.cover_generation.width
    $targetHeight = [int]$script:Config.cover_generation.height
    $source = [System.Drawing.Image]::FromFile($SourcePath)
    try {
        $canvas = [System.Drawing.Bitmap]::new($targetWidth, $targetHeight)
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($canvas)
            try {
                $graphics.Clear([System.Drawing.Color]::White)
                $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $graphics.DrawImage($source, 0, 0, $targetWidth, $targetHeight)
            } finally {
                $graphics.Dispose()
            }
            $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
                Where-Object { $_.MimeType -eq 'image/jpeg' } |
                Select-Object -First 1
            $parameters = [System.Drawing.Imaging.EncoderParameters]::new(1)
            $parameters.Param[0] = [System.Drawing.Imaging.EncoderParameter]::new(
                [System.Drawing.Imaging.Encoder]::Quality,
                [long]88
            )
            $canvas.Save($destination, $codec, $parameters)
            $parameters.Dispose()
        } finally {
            $canvas.Dispose()
        }
    } finally {
        $source.Dispose()
    }
    return $destination
}

function Get-MarkdownSection {
    param(
        [string]$Markdown,
        [string]$Heading,
        [string]$NextHeadingPattern = '^##\s+'
    )
    $escaped = [regex]::Escape($Heading)
    $pattern = "(?ms)^##\s+$escaped\s*\r?\n(?<value>.*?)(?=$NextHeadingPattern|\z)"
    $match = [regex]::Match($Markdown, $pattern)
    if (-not $match.Success) {
        throw "文章缺少章节：$Heading"
    }
    return $match.Groups['value'].Value.Trim()
}

function Get-ArticleTitle {
    param([string]$Markdown)
    $match = [regex]::Match($Markdown, '(?m)^# 推荐标题\s*\r?\n(?<title>[^\r\n]+)')
    if (-not $match.Success) { throw '文章缺少推荐标题。' }
    return $match.Groups['title'].Value.Trim()
}

function Convert-LineToHtml {
    param([string]$Line)
    $escaped = [System.Net.WebUtility]::HtmlEncode($Line.Trim())
    if ([string]::IsNullOrWhiteSpace($escaped)) { return '' }
    if ($Line.Trim() -eq '制作方法') {
        return "<h2 style=""margin:32px 0 16px;font-size:20px;line-height:1.5;color:#222;font-weight:700;"">$escaped</h2>"
    }
    return "<p style=""margin:0 0 16px;font-size:16px;line-height:1.85;color:#333;letter-spacing:.02em;"">$escaped</p>"
}

function Convert-ArticleToWeChatHtml {
    param(
        [string]$Body,
        $Job
    )
    $lines = $Body -split '\r?\n'
    $html = [System.Collections.Generic.List[string]]::new()
    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $imageMarker = [regex]::Match($line, '^【配图(?<index>\d+)：(?<caption>.+)】$')
        if ($imageMarker.Success) {
            $index = [int]$imageMarker.Groups['index'].Value
            if ($index -lt 1 -or $index -gt @($Job.images).Count) {
                throw "配图标记超出任务图片范围：配图$index"
            }
            $image = @($Job.images)[$index - 1]
            $path = "$($image.path)"
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                throw "配图不存在：$path"
            }
            $uploaded = Send-WeChatFile $path '/cgi-bin/media/uploadimg'
            if ([string]::IsNullOrWhiteSpace("$($uploaded.url)")) {
                throw "正文配图上传后没有返回 URL：$path"
            }
            $caption = [System.Net.WebUtility]::HtmlEncode($imageMarker.Groups['caption'].Value.Trim())
            $html.Add("<p style=""margin:24px 0 8px;""><img src=""$($uploaded.url)"" style=""display:block;width:100%;height:auto;"" /></p>")
            $html.Add("<p style=""margin:0 0 24px;text-align:center;font-size:13px;line-height:1.6;color:#999;"">$caption</p>")
            continue
        }
        $cta = [regex]::Match($line, '^【行动入口：(?<text>.+)】$')
        if ($cta.Success) {
            $text = [System.Net.WebUtility]::HtmlEncode($cta.Groups['text'].Value.Trim())
            $html.Add("<p style=""margin:30px 0 8px;padding:15px 18px;text-align:center;font-size:16px;line-height:1.7;color:#7b5639;background:#f8f1e9;border-radius:8px;"">$text</p>")
            continue
        }
        $htmlLine = Convert-LineToHtml $line
        if ($htmlLine) { $html.Add($htmlLine) }
    }
    return "<section style=""font-family:-apple-system,BlinkMacSystemFont,'PingFang SC','Microsoft YaHei',sans-serif;"">$($html -join '')</section>"
}

function Get-WeChatLayoutPath {
    param($Job)
    if ($null -eq $Job.wechat_html) { return $null }
    $configured = "$($Job.wechat_html.output_path)"
    if ([string]::IsNullOrWhiteSpace($configured)) { return $null }
    if ([System.IO.Path]::IsPathRooted($configured)) { return $configured }
    return Join-Path $WriterRoot $configured
}

function Convert-LocalImagesForWeChat {
    param([string]$Html)
    $pattern = '(?is)(?<prefix><img\b[^>]*?\bsrc=["''])(?<src>[^"'']+)(?<suffix>["''][^>]*>)'
    $cache = @{}
    return [regex]::Replace($Html, $pattern, {
        param($match)
        $src = [System.Net.WebUtility]::HtmlDecode($match.Groups['src'].Value)
        if ($src -match '^https?://') { return $match.Value }

        $localPath = $src
        if ($localPath -match '^file:///') {
            $localPath = ([uri]$localPath).LocalPath
        } elseif (-not [System.IO.Path]::IsPathRooted($localPath)) {
            $localPath = Join-Path $WriterRoot $localPath
        }
        if (-not (Test-Path -LiteralPath $localPath -PathType Leaf)) {
            throw "排版 HTML 中的图片不存在：$src"
        }
        $resolved = (Resolve-Path -LiteralPath $localPath).Path
        if (-not $cache.ContainsKey($resolved)) {
            $uploaded = Send-WeChatFile $resolved '/cgi-bin/media/uploadimg'
            if ([string]::IsNullOrWhiteSpace("$($uploaded.url)")) {
                throw "正文配图上传后没有返回 URL：$resolved"
            }
            $cache[$resolved] = "$($uploaded.url)"
        }
        return $match.Groups['prefix'].Value + $cache[$resolved] + $match.Groups['suffix'].Value
    })
}

function Get-ContentHash {
    param([string]$Article, $Job)
    $items = [System.Collections.Generic.List[string]]::new()
    $items.Add($Article)
    $paths = [System.Collections.Generic.List[string]]::new()
    $paths.Add("$($Job.cover.output_path)")
    $layoutPath = Get-WeChatLayoutPath $Job
    if (-not [string]::IsNullOrWhiteSpace("$layoutPath")) { $paths.Add("$layoutPath") }
    foreach ($image in @($Job.images)) { $paths.Add("$($image.path)") }
    foreach ($path in @($paths | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $items.Add("$path|$((Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash)")
        }
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($items -join "`n")
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

$script:Config = Read-JsonFile $ConfigPath
$script:SyncConfig = $script:Config.wechat_draft_sync
$script:AccessToken = $null

if ($null -eq $script:SyncConfig -or -not $script:SyncConfig.enabled) {
    Write-Output 'SKIPPED: wechat_draft_sync.enabled is false'
    exit 0
}

if ($Mode -eq 'Sync' -and $script:SyncConfig.explicit_sync_required -and -not $Approved) {
    throw '公众号同步必须显式提供 -Approved。只有用户明确要求“进公众号草稿箱”时才能执行。'
}

Connect-WeChat

if ($Mode -eq 'Check') {
    [pscustomobject]@{
        status = 'connected'
        app_id = "$($script:SyncConfig.app_id)"
    } | ConvertTo-Json
    exit 0
}

if ([string]::IsNullOrWhiteSpace($JobPath) -or [string]::IsNullOrWhiteSpace($ArticlePath)) {
    throw 'Sync 模式必须提供 -JobPath 和 -ArticlePath。'
}

$resolvedJobPath = (Resolve-Path -LiteralPath $JobPath).Path
$resolvedArticlePath = (Resolve-Path -LiteralPath $ArticlePath).Path
$job = Read-JsonFile $resolvedJobPath
$markdown = Get-Content -Raw -Encoding UTF8 -LiteralPath $resolvedArticlePath
$hash = Get-ContentHash $markdown $job

if ($job.wechat_draft -and "$($job.wechat_draft.content_hash)" -eq $hash) {
    Write-Output "UNCHANGED $($job.wechat_draft.media_id)"
    exit 0
}

$title = Get-ArticleTitle $markdown
$digest = Get-MarkdownSection $markdown '摘要'
$body = Get-MarkdownSection $markdown '正文'
$layoutPath = Get-WeChatLayoutPath $job
if (-not [string]::IsNullOrWhiteSpace("$layoutPath")) {
    if (-not (Test-Path -LiteralPath $layoutPath -PathType Leaf)) {
        throw "找不到 gzh-design 排版文件：$layoutPath"
    }
    $content = Get-Content -Raw -Encoding UTF8 -LiteralPath $layoutPath
    $content = Convert-LocalImagesForWeChat $content
} else {
    $content = Convert-ArticleToWeChatHtml $body $job
}
$coverPath = "$($job.cover.output_path)"
if (-not (Test-Path -LiteralPath $coverPath -PathType Leaf)) {
    throw "公众号封面不存在：$coverPath"
}

$temporaryCover = Convert-CoverToJpeg $coverPath
try {
    $cover = Send-WeChatFile $temporaryCover '/cgi-bin/material/add_material?type=thumb'
} finally {
    Remove-Item -Force -LiteralPath $temporaryCover -ErrorAction SilentlyContinue
}
if ([string]::IsNullOrWhiteSpace("$($cover.media_id)")) {
    throw '公众号封面上传后没有返回 media_id。'
}

$article = @{
    title = $title
    author = "$($script:SyncConfig.author)"
    digest = $digest
    content = $content
    content_source_url = "$($script:SyncConfig.content_source_url)"
    thumb_media_id = "$($cover.media_id)"
    need_open_comment = [int]$script:SyncConfig.need_open_comment
    only_fans_can_comment = [int]$script:SyncConfig.only_fans_can_comment
}

if ($job.wechat_draft -and -not [string]::IsNullOrWhiteSpace("$($job.wechat_draft.media_id)")) {
    $draftMediaId = "$($job.wechat_draft.media_id)"
    $null = Invoke-WeChatJson POST '/cgi-bin/draft/update' @{
        media_id = $draftMediaId
        index = 0
        articles = $article
    }
    $action = 'updated'
} else {
    $draft = Invoke-WeChatJson POST '/cgi-bin/draft/add' @{ articles = @($article) }
    $draftMediaId = "$($draft.media_id)"
    if ([string]::IsNullOrWhiteSpace($draftMediaId)) {
        throw '新增草稿成功响应中没有 media_id。'
    }
    $action = 'created'
}

$job | Add-Member -NotePropertyName wechat_draft -NotePropertyValue ([pscustomobject]@{
    media_id = $draftMediaId
    title = $title
    content_hash = $hash
    action = $action
    synced_at = [DateTimeOffset]::Now.ToString('o')
}) -Force
$job.PSObject.Properties.Remove('wechat_draft_sync_error')
$job.PSObject.Properties.Remove('wechat_draft_sync_failed_at')
Write-JsonFile $resolvedJobPath $job
Write-Output "WECHAT_DRAFT_$($action.ToUpperInvariant()) $draftMediaId"

