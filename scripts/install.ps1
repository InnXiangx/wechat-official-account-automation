[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Destination,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
$template = Join-Path $skillRoot 'assets\template'
$target = [System.IO.Path]::GetFullPath($Destination)

if (-not (Test-Path -LiteralPath $template -PathType Container)) {
    throw "Template not found: $template"
}

if (Test-Path -LiteralPath $target) {
    $items = @(Get-ChildItem -Force -LiteralPath $target)
    if ($items.Count -gt 0 -and -not $Force) {
        throw "Destination is not empty. Choose an empty directory or pass -Force: $target"
    }
} else {
    New-Item -ItemType Directory -Force -Path $target | Out-Null
}

Copy-Item -Path (Join-Path $template '*') -Destination $target -Recurse -Force
$exampleConfig = Join-Path $target 'config.example.json'
$config = Join-Path $target 'config.json'
if (-not (Test-Path -LiteralPath $config) -and (Test-Path -LiteralPath $exampleConfig)) {
    Copy-Item -LiteralPath $exampleConfig -Destination $config
}

Write-Output "Installed WeChat Official Account automation at: $target"
Write-Output "Next: edit config.json, then create a job under data/inbox/."
