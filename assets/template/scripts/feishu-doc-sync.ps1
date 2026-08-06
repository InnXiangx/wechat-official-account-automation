[CmdletBinding()]
param(
    [ValidateSet('Check', 'Sync')]
    [string]$Mode = 'Sync',
    [string]$JobPath,
    [string]$ArticlePath
)

$ErrorActionPreference = 'Stop'
$WriterRoot = Split-Path -Parent $PSScriptRoot
$ConfigPath = Join-Path $WriterRoot 'config.json'
$DefaultStatePath = Join-Path $WriterRoot 'data\state\feishu-docs.json'
$SecretPath = Join-Path $env:LOCALAPPDATA 'WeChatOfficialAccountAutomation\feishu-app-secret.dpapi'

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
        throw "找不到本机加密的飞书 App Secret：$SecretPath"
    }
    $secure = (Get-Content -Raw -Encoding UTF8 -LiteralPath $SecretPath).Trim() | ConvertTo-SecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        if ([string]::IsNullOrWhiteSpace($plain)) {
            throw '本机加密的飞书 App Secret 为空。'
        }
        return $plain.Trim()
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
}

function Connect-Feishu {
    $secret = Get-SecretPlaintext
    try {
        $body = @{
            app_id = "$($script:SyncConfig.app_id)"
            app_secret = $secret
        } | ConvertTo-Json -Compress
        $authRequest = @{
            Method = 'Post'
            Uri = 'https://open.feishu.cn/open-apis/auth/v3/tenant_access_token/internal'
            ContentType = 'application/json; charset=utf-8'
            Body = $body
        }
        $response = Invoke-RestMethod @authRequest
        if ($response.code -ne 0) {
            throw "飞书认证失败：code=$($response.code), msg=$($response.msg)"
        }
        $script:TenantToken = $response.tenant_access_token
    } finally {
        $secret = $null
    }
}

function Invoke-FeishuApi {
    param(
        [ValidateSet('GET', 'POST', 'PATCH', 'DELETE')]
        [string]$Method,
        [string]$Path,
        $Body = $null
    )
    $headers = @{ Authorization = "Bearer $($script:TenantToken)" }
    $uri = "https://open.feishu.cn/open-apis$Path"
    if ($null -eq $Body) {
        $response = Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers
    } else {
        $apiRequest = @{
            Method = $Method
            Uri = $uri
            Headers = $headers
            ContentType = 'application/json; charset=utf-8'
            Body = ($Body | ConvertTo-Json -Depth 50 -Compress)
        }
        $response = Invoke-RestMethod @apiRequest
    }
    if ($response.code -ne 0) {
        throw "飞书接口失败：$Method $Path；code=$($response.code), msg=$($response.msg)"
    }
    return $response
}

function Get-WikiPlacement {
    $token = "$($script:SyncConfig.source_wiki_node_token)"
    $response = Invoke-FeishuApi GET "/wiki/v2/spaces/get_node?token=$token"
    $node = $response.data.node
    if ([string]::IsNullOrWhiteSpace("$($node.space_id)")) {
        throw '无法确定飞书知识空间 ID。'
    }
    return [pscustomobject]@{
        space_id = "$($node.space_id)"
        parent_node_token = "$($node.parent_node_token)"
        source_title = "$($node.title)"
    }
}

function New-FeishuWikiDocument {
    param([string]$Title, $Placement)
    $body = @{
        obj_type = 'docx'
        node_type = 'origin'
        parent_node_token = $Placement.parent_node_token
        title = $Title
    }
    $response = Invoke-FeishuApi POST "/wiki/v2/spaces/$($Placement.space_id)/nodes" $body
    $node = $response.data.node
    return [pscustomobject]@{
        document_id = "$($node.obj_token)"
        node_token = "$($node.node_token)"
        url = "$($script:SyncConfig.wiki_url_prefix)$($node.node_token)"
    }
}

function New-TextElements {
    param([string]$Text, [switch]$Bold)
    return @(
        @{
            text_run = @{
                content = $Text
                text_element_style = @{
                    bold = [bool]$Bold
                }
            }
        }
    )
}

function New-TextBlock {
    param(
        [ValidateSet('text', 'heading1', 'heading2', 'heading3', 'bullet', 'ordered', 'quote')]
        [string]$Kind,
        [string]$Text
    )
    $types = @{
        text = 2
        heading1 = 3
        heading2 = 4
        heading3 = 5
        bullet = 12
        ordered = 13
        quote = 15
    }
    return @{
        block_type = $types[$Kind]
        $Kind = @{
            elements = @(New-TextElements $Text)
            style = @{}
        }
    }
}

function Convert-MarkdownToBlocks {
    param([string]$Markdown)
    $blocks = [System.Collections.Generic.List[object]]::new()
    $lines = $Markdown -split "\r?\n"
    foreach ($rawLine in $lines) {
        $line = $rawLine.TrimEnd()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^#\s+(.+)$') {
            $blocks.Add((New-TextBlock heading1 $matches[1]))
        } elseif ($line -match '^##\s+(.+)$') {
            $blocks.Add((New-TextBlock heading2 $matches[1]))
        } elseif ($line -match '^###\s+(.+)$') {
            $blocks.Add((New-TextBlock heading3 $matches[1]))
        } elseif ($line -match '^\d+\.\s+(.+)$') {
            $blocks.Add((New-TextBlock ordered $matches[1]))
        } elseif ($line -match '^-\s+(.+)$') {
            $blocks.Add((New-TextBlock bullet $matches[1]))
        } elseif ($line -match '^【配图\d+：(.+)】$') {
            $blocks.Add((New-TextBlock quote "配图提示：$($matches[1])"))
        } elseif ($line -match '^【行动入口：(.+)】$') {
            $blocks.Add((New-TextBlock quote "行动入口：$($matches[1])"))
        } else {
            $plain = $line -replace '\s{2,}$', ''
            $blocks.Add((New-TextBlock text $plain))
        }
    }
    return @($blocks)
}

function Add-DocumentBlocks {
    param(
        [string]$DocumentId,
        [object[]]$Blocks,
        [switch]$PassThru
    )
    if (@($Blocks).Count -eq 0) { return }
    $current = Invoke-FeishuApi GET "/docx/v1/documents/$DocumentId/blocks?page_size=500"
    $baseIndex = @($current.data.items | Where-Object { "$($_.parent_id)" -eq $DocumentId }).Count
    $created = [System.Collections.Generic.List[object]]::new()
    $index = 0
    while ($index -lt $Blocks.Count) {
        $count = [Math]::Min(50, $Blocks.Count - $index)
        $batch = @($Blocks[$index..($index + $count - 1)])
        $body = @{
            children = $batch
            index = $baseIndex + $index
        }
        $response = Invoke-FeishuApi POST "/docx/v1/documents/$DocumentId/blocks/$DocumentId/children?document_revision_id=-1" $body
        if ($PassThru) {
            foreach ($child in @($response.data.children)) {
                $created.Add($child)
            }
        }
        $index += $count
    }
    if ($PassThru) { return @($created) }
}

function Clear-DocumentBlocks {
    param([string]$DocumentId)
    $response = Invoke-FeishuApi GET "/docx/v1/documents/$DocumentId/blocks?page_size=500"
    $children = @($response.data.items | Where-Object { "$($_.parent_id)" -eq $DocumentId })
    if ($children.Count -eq 0) { return }
    $body = @{
        start_index = 0
        end_index = $children.Count
    }
    $null = Invoke-FeishuApi DELETE "/docx/v1/documents/$DocumentId/blocks/$DocumentId/children/batch_delete?document_revision_id=-1" $body
}

function Send-FeishuMedia {
    param(
        [string]$DocumentId,
        [string]$ImageBlockId,
        [string]$Path,
        [int]$Index
    )
    Add-Type -AssemblyName System.Net.Http
    $fileInfo = Get-Item -LiteralPath $Path
    if ($fileInfo.Length -gt 20MB) {
        throw "图片超过 20MB：$Path"
    }
    $extension = $fileInfo.Extension.ToLowerInvariant()
    $safeName = "article-image-$Index$extension"
    $client = [System.Net.Http.HttpClient]::new()
    $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $script:TenantToken)
    $multipart = [System.Net.Http.MultipartFormDataContent]::new()
    $stream = [System.IO.File]::OpenRead($fileInfo.FullName)
    try {
        $multipart.Add([System.Net.Http.StringContent]::new($safeName), 'file_name')
        $multipart.Add([System.Net.Http.StringContent]::new('docx_image'), 'parent_type')
        $multipart.Add([System.Net.Http.StringContent]::new($ImageBlockId), 'parent_node')
        $multipart.Add([System.Net.Http.StringContent]::new("$($fileInfo.Length)"), 'size')
        $extra = @{ drive_route_token = $DocumentId } | ConvertTo-Json -Compress
        $multipart.Add([System.Net.Http.StringContent]::new($extra), 'extra')
        $fileContent = [System.Net.Http.StreamContent]::new($stream)
        $multipart.Add($fileContent, 'file', $safeName)
        $httpResponse = $client.PostAsync('https://open.feishu.cn/open-apis/drive/v1/medias/upload_all', $multipart).Result
        if ($null -eq $httpResponse -or $null -eq $httpResponse.Content) {
            throw '图片上传接口未返回有效响应'
        }
        $json = $httpResponse.Content.ReadAsStringAsync().Result | ConvertFrom-Json
        if (-not $httpResponse.IsSuccessStatusCode -or $json.code -ne 0) {
            throw "图片上传失败：code=$($json.code), msg=$($json.msg)"
        }
        return "$($json.data.file_token)"
    } finally {
        $stream.Dispose()
        $multipart.Dispose()
        $client.Dispose()
    }
}

function Add-JobImages {
    param([string]$DocumentId, $Job)
    $imageBlocks = [System.Collections.Generic.List[object]]::new()
    $uploadItems = [System.Collections.Generic.List[object]]::new()
    $coverPath = "$($Job.cover.output_path)"
    if (-not [string]::IsNullOrWhiteSpace($coverPath) -and (Test-Path -LiteralPath $coverPath -PathType Leaf)) {
        $imageBlocks.Add((New-TextBlock heading2 '公众号封面（900×383）'))
        $coverCaption = "公众号封面｜$($Job.cover.width)×$($Job.cover.height)｜$($Job.cover.title -replace '[\r\n]+', ' ')"
        $imageBlocks.Add((New-TextBlock text $coverCaption))
        $imageBlocks.Add(@{
            block_type = 27
            image = @{}
        })
        $uploadItems.Add([pscustomobject]@{
            path = $coverPath
            description = $coverCaption
            kind = 'cover'
        })
    }

    $available = @($Job.images | Where-Object {
        "$($_.rights_status)" -ne '不可公开' -and
        (Test-Path -LiteralPath "$($_.path)" -PathType Leaf)
    })
    if ($available.Count -gt 0) {
        $imageBlocks.Add((New-TextBlock heading2 '配图素材'))
        $index = 0
        foreach ($image in $available) {
            $index++
            $caption = if ([string]::IsNullOrWhiteSpace("$($image.description)")) {
                "配图 $index"
            } else {
                "$($image.description)"
            }
            $imageBlocks.Add((New-TextBlock text $caption))
            $imageBlocks.Add(@{
                block_type = 27
                image = @{}
            })
            $uploadItems.Add([pscustomobject]@{
                path = "$($image.path)"
                description = $caption
                kind = 'material'
            })
        }
    }
    if ($uploadItems.Count -eq 0) { return 0 }

    $created = @(Add-DocumentBlocks $DocumentId @($imageBlocks) -PassThru)
    $imageBlockIds = @($created | Where-Object { "$($_.block_type)" -eq '27' } | ForEach-Object { "$($_.block_id)" })
    if ($imageBlockIds.Count -ne $uploadItems.Count) {
        throw "图片块创建数量异常：期望 $($uploadItems.Count)，实际 $($imageBlockIds.Count)"
    }
    for ($imageIndex = 0; $imageIndex -lt $uploadItems.Count; $imageIndex++) {
        $uploaded = $false
        for ($uploadAttempt = 1; $uploadAttempt -le 3; $uploadAttempt++) {
            try {
                $fileToken = Send-FeishuMedia $DocumentId $imageBlockIds[$imageIndex] "$($uploadItems[$imageIndex].path)" ($imageIndex + 1)
                $replaceBody = @{ replace_image = @{ token = $fileToken } }
                $null = Invoke-FeishuApi PATCH "/docx/v1/documents/$DocumentId/blocks/$($imageBlockIds[$imageIndex])?document_revision_id=-1" $replaceBody
                $uploaded = $true
                break
            } catch {
                if ($uploadAttempt -eq 3) {
                    throw "第 $($imageIndex + 1) 张图片上传失败（$($uploadItems[$imageIndex].path)）：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
                }
                Start-Sleep -Milliseconds (750 * $uploadAttempt)
            }
        }
        if (-not $uploaded) {
            throw "第 $($imageIndex + 1) 张图片上传失败：已超过最大重试次数"
        }
        Start-Sleep -Milliseconds 300
    }
    $verifiedCount = 0
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $allBlocks = Invoke-FeishuApi GET "/docx/v1/documents/$DocumentId/blocks?page_size=500"
        $verifiedCount = @($allBlocks.data.items | Where-Object {
            "$($_.block_type)" -eq '27' -and
            $imageBlockIds -contains "$($_.block_id)" -and
            -not [string]::IsNullOrWhiteSpace("$($_.image.token)")
        }).Count
        if ($verifiedCount -eq $uploadItems.Count) { break }
        Start-Sleep -Milliseconds 500
    }
    if ($verifiedCount -ne $uploadItems.Count) {
        throw "图片上传后未全部绑定到文档：期望 $($uploadItems.Count)，实际 $verifiedCount"
    }
    return $uploadItems.Count
}

function Get-ArticleTitle {
    param([string]$Markdown, $Job)
    $match = [regex]::Match($Markdown, '(?m)^# 推荐标题\s*\r?\n(?<title>[^\r\n]+)')
    if ($match.Success) { return $match.Groups['title'].Value.Trim() }
    return "$($Job.play.name)"
}

function Get-ContentHash {
    param([string]$Content)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-SyncHash {
    param([string]$Content, $Job)
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add((Get-ContentHash $Content))
    if ($script:SyncConfig.include_images) {
        $paths = [System.Collections.Generic.List[string]]::new()
        $coverPath = "$($Job.cover.output_path)"
        if (-not [string]::IsNullOrWhiteSpace($coverPath)) { $paths.Add($coverPath) }
        foreach ($image in @($Job.images | Where-Object { "$($_.rights_status)" -ne '不可公开' })) {
            if (-not [string]::IsNullOrWhiteSpace("$($image.path)")) { $paths.Add("$($image.path)") }
        }
        foreach ($path in @($paths | Select-Object -Unique)) {
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $parts.Add("$path|$((Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant())")
            }
        }
    }
    return Get-ContentHash ($parts -join "`n")
}

function Get-State {
    if (-not (Test-Path -LiteralPath $DefaultStatePath -PathType Leaf)) {
        return [pscustomobject]@{ version = 1; documents = [pscustomobject]@{} }
    }
    return Read-JsonFile $DefaultStatePath
}

function Set-StateEntry {
    param($State, [string]$JobId, $Value)
    if ($null -eq $State.documents) {
        $State | Add-Member -NotePropertyName documents -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $State.documents | Add-Member -NotePropertyName $JobId -NotePropertyValue $Value -Force
}

$script:Config = Read-JsonFile $ConfigPath
$script:SyncConfig = $script:Config.feishu_doc_sync
$script:TenantToken = $null

if ($null -eq $script:SyncConfig -or -not $script:SyncConfig.enabled) {
    Write-Output 'SKIPPED: feishu_doc_sync.enabled is false'
    exit 0
}

Connect-Feishu
$placement = Get-WikiPlacement

if ($Mode -eq 'Check') {
    [pscustomobject]@{
        status = 'connected'
        space_id = $placement.space_id
        parent_node_token = $placement.parent_node_token
        source_title = $placement.source_title
    } | ConvertTo-Json -Depth 10
    exit 0
}

if ([string]::IsNullOrWhiteSpace($JobPath) -or [string]::IsNullOrWhiteSpace($ArticlePath)) {
    throw 'Sync 模式必须提供 -JobPath 和 -ArticlePath。'
}

$resolvedJobPath = (Resolve-Path -LiteralPath $JobPath).Path
$resolvedArticlePath = (Resolve-Path -LiteralPath $ArticlePath).Path
$job = Read-JsonFile $resolvedJobPath
$article = Get-Content -Raw -Encoding UTF8 -LiteralPath $resolvedArticlePath
$hash = Get-SyncHash $article $job
$state = Get-State
$existing = $state.documents.PSObject.Properties["$($job.job_id)"]

if ($null -ne $existing -and "$($existing.Value.content_hash)" -eq $hash) {
    Write-Output "UNCHANGED $($existing.Value.url)"
    exit 0
}

$title = Get-ArticleTitle $article $job
$documentTitle = "公众号文章｜$title"
if ($null -eq $existing) {
    $document = New-FeishuWikiDocument $documentTitle $placement
    # 先保存新文档映射。即使后续正文或图片上传失败，重试时也会更新同一篇文档，
    # 避免在知识库中留下同名的重复文章。
    $provisionalEntry = [pscustomobject]@{
        job_id = "$($job.job_id)"
        document_id = $document.document_id
        node_token = $document.node_token
        url = $document.url
        title = $documentTitle
        content_hash = 'pending'
        image_count = 0
        cover_count = 0
        synced_at = [DateTimeOffset]::Now.ToString('o')
    }
    Set-StateEntry $state "$($job.job_id)" $provisionalEntry
    Write-JsonFile $DefaultStatePath $state
} else {
    $document = [pscustomobject]@{
        document_id = "$($existing.Value.document_id)"
        node_token = "$($existing.Value.node_token)"
        url = "$($existing.Value.url)"
    }
    Clear-DocumentBlocks $document.document_id
}

$blocks = Convert-MarkdownToBlocks $article
try {
    $null = Add-DocumentBlocks $document.document_id $blocks
} catch {
    throw "飞书正文写入失败：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
}
try {
$imageCount = if ($script:SyncConfig.include_images) {
    Add-JobImages $document.document_id $job
} else { 0 }
$coverCount = if (
    $script:SyncConfig.include_images -and
    -not [string]::IsNullOrWhiteSpace("$($job.cover.output_path)") -and
    (Test-Path -LiteralPath "$($job.cover.output_path)" -PathType Leaf)
) { 1 } else { 0 }
} catch {
    throw "飞书配图写入失败：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
}

$entry = [pscustomobject]@{
    job_id = "$($job.job_id)"
    document_id = $document.document_id
    node_token = $document.node_token
    url = $document.url
    title = $documentTitle
    content_hash = $hash
    image_count = $imageCount
    cover_count = $coverCount
    synced_at = [DateTimeOffset]::Now.ToString('o')
}
Set-StateEntry $state "$($job.job_id)" $entry
Write-JsonFile $DefaultStatePath $state

$job | Add-Member -NotePropertyName feishu_document -NotePropertyValue $entry -Force
Write-JsonFile $resolvedJobPath $job
Write-Output "SYNCED $($document.url)"
