# Local credential setup

Keep platform secrets outside the repository. The bundled Windows scripts expect DPAPI-encrypted values under the current user's local app-data directory.

## WeChat AppSecret

Run this interactively in PowerShell on the Windows account that will perform synchronization:

```powershell
$secret = Read-Host 'WeChat AppSecret' -AsSecureString
$path = Join-Path $env:LOCALAPPDATA 'WeChatOfficialAccountAutomation\wechat-app-secret.dpapi'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
$secret | ConvertFrom-SecureString | Set-Content -Encoding UTF8 -LiteralPath $path
```

Put the public AppID in `config.json`; never put AppSecret there.

## Feishu App Secret

Feishu synchronization is disabled by default. If enabled, store its secret in:

`%LOCALAPPDATA%\WeChatOfficialAccountAutomation\feishu-app-secret.dpapi`

Use the same DPAPI procedure. DPAPI ciphertext is tied to the Windows user and normally cannot be moved to another machine or account.
