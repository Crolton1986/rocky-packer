#Requires -Version 7.4
<#
.SYNOPSIS
  Local web UI for the image builds: what each Prism Central has tagged latest, build history,
  and buttons to build, promote and roll back.

.DESCRIPTION
  Listens on http://localhost:8090 only (no sign-in; only this computer can open it). Nothing
  central: each person runs it on their own machine, with their own API keys.

  Settings (Prism Centrals, which var file each uses) live in ui/data/config.json. API keys
  are encrypted in ui/data: Windows DPAPI, or AES-256-GCM with a key in
  ~/.config/rocky-packer-ui/master.key elsewhere (IMAGEUI_MASTER_KEY_FILE overrides).
  ui/data is gitignored.

  Needs Pode once per user (no admin): Install-Module -Name Pode -Scope CurrentUser
  Builds run build.ps1 on Windows and build.sh elsewhere, with the same requirements.

.EXAMPLE
  ./ui/Start-ImageUi.ps1
#>
[CmdletBinding()]
param([int]$Port)
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
if (-not $Port) { $Port = if ($env:IMAGEUI_PORT) { [int]$env:IMAGEUI_PORT } else { 8090 } }
$env:IMAGEUI_PORT = $Port
$env:IMAGEUI_ROOT = $root
$env:IMAGEUI_UI = $PSScriptRoot
if (-not $env:IMAGEUI_DATA) { $env:IMAGEUI_DATA = Join-Path $PSScriptRoot 'data' }

if (-not (Get-Module -ListAvailable Pode)) { throw 'Pode not found. Run: Install-Module -Name Pode -Scope CurrentUser' }
Import-Module Pode -Force
$modules = @((Join-Path $root 'tools' 'ImageChannel.psm1'), (Join-Path $PSScriptRoot 'modules' 'Secrets.psm1'),
  (Join-Path $PSScriptRoot 'modules' 'ImageUi.psm1'), (Join-Path $PSScriptRoot 'modules' 'Setups.psm1'))
$modules | ForEach-Object { Import-Module $_ -Force }

# Fail now, not on the first request, if keys can't be protected or the data folder is unusable.
Initialize-ImageUi -Root $root -DataDir $env:IMAGEUI_DATA
$env:IMAGEUI_DATA = (Resolve-Path -LiteralPath $env:IMAGEUI_DATA).Path
Initialize-UiSetups -DataDir $env:IMAGEUI_DATA
Write-Host "API keys: $((Get-UiKeyProtection).Description)"
Write-Host "Open http://localhost:$Port"

Start-PodeServer -Threads 4 -ScriptBlock {
  Add-PodeEndpoint -Address localhost -Port $env:IMAGEUI_PORT -Protocol Http
  New-PodeLogFileMethod -Name 'ui' -Path (Join-Path $env:IMAGEUI_DATA 'logs') -MaxDays 30 | Enable-PodeErrorLogging
  foreach ($m in (Join-Path $env:IMAGEUI_ROOT 'tools' 'ImageChannel.psm1'), (Join-Path $env:IMAGEUI_UI 'modules' 'Secrets.psm1'),
    (Join-Path $env:IMAGEUI_UI 'modules' 'ImageUi.psm1'), (Join-Path $env:IMAGEUI_UI 'modules' 'Setups.psm1')) { Import-PodeModule -Path $m }

  # The running build, shared by all request threads.
  Set-PodeState -Name 'build' -Value ([hashtable]::Synchronized(@{ Process = $null })) | Out-Null

  # Right Host header (blocks DNS rebinding) and, for anything that changes data, a custom
  # header a cross-site form can't send.
  Add-PodeMiddleware -Name 'guard' -ScriptBlock {
    $h = "$($WebEvent.Request.Headers['Host'])" -replace ':\d+$', ''
    if ($h -notin 'localhost', '127.0.0.1') { Set-PodeResponseStatus -Code 403 -NoErrorPage; return $false }
    if ($WebEvent.Method -in 'post', 'put', 'delete' -and $WebEvent.Request.Headers['X-Image-Ui'] -ne '1') {
      Write-PodeJsonResponse -StatusCode 403 -Value @{ error = 'Missing X-Image-Ui header.' }; return $false
    }
    Add-PodeHeader -Name 'X-Content-Type-Options' -Value 'nosniff'
    Add-PodeHeader -Name 'X-Frame-Options' -Value 'DENY'
    Add-PodeHeader -Name 'Referrer-Policy' -Value 'same-origin'
    Add-PodeHeader -Name 'Content-Security-Policy' -Value "default-src 'self'; style-src 'self'; script-src 'self'"
    return $true
  }

  Add-PodeTimer -Name 'build-watch' -Interval 5 -ScriptBlock { Lock-PodeObject -ScriptBlock { Update-UiBuild (Get-PodeState -Name 'build') } }

  Add-PodeStaticRoute -Path '/public' -Source (Join-Path $env:IMAGEUI_UI 'public')
  Add-PodeRoute -Method Get -Path '/' -ScriptBlock {
    Write-PodeFileResponse -Path (Join-Path $env:IMAGEUI_UI 'public' 'index.html') -ContentType 'text/html; charset=utf-8'
  }

  Add-PodeRoute -Method Get -Path '/api/status' -ScriptBlock {
    Invoke-UiApi {
      @{ build = Get-UiBuildStatus (Get-PodeState -Name 'build'); pcs = @(Get-UiPcs); keys = (Get-UiKeyProtection).Description
         setups = @(Get-UiSetups); setupRepo = Get-UiSetupRepo; setupDefaults = New-UiSetupDefaults; distros = @(Get-UiDistros) }
    }
  }

  # --- Environments (Prism Centrals) ------------------------------------------
  # Saving runs the readiness check, so the answer says right away whether it is ready.
  Add-PodeRoute -Method Post -Path '/api/pcs' -ScriptBlock {
    Invoke-UiApi -Lock {
      $d = $WebEvent.Data; $r = Set-UiPc -Name $d.name -Site $d.site -ApiKey $d.apiKey
      @{ id = $r.id; readiness = Invoke-UiCheck $r.id @(Get-UiSetupStreams) }
    }
  }
  Add-PodeRoute -Method Put -Path '/api/pcs/:id' -ScriptBlock {
    Invoke-UiApi -Lock {
      $d = $WebEvent.Data; $r = Set-UiPc -Id $WebEvent.Parameters['id'] -Name $d.name -Site $d.site -ApiKey $d.apiKey
      @{ id = $r.id; readiness = Invoke-UiCheck $r.id @(Get-UiSetupStreams) }
    }
  }
  Add-PodeRoute -Method Post -Path '/api/pcs/import' -ScriptBlock {
    Invoke-UiApi { @{ site = Read-UiSiteFromVarFile $WebEvent.Data.varFile } }
  }
  Add-PodeRoute -Method Delete -Path '/api/pcs/:id' -ScriptBlock {
    Invoke-UiApi -Lock { Remove-UiPc -Id $WebEvent.Parameters['id']; @{ ok = $true } }
  }
  Add-PodeRoute -Method Post -Path '/api/pcs/:id/check' -ScriptBlock {
    Invoke-UiApi -Lock { @{ readiness = Invoke-UiCheck $WebEvent.Parameters['id'] @(Get-UiSetupStreams) } }
  }

  # --- Image setups -----------------------------------------------------------
  Add-PodeRoute -Method Post -Path '/api/setups' -ScriptBlock { Invoke-UiApi -Lock { Save-UiSetup $WebEvent.Data } }
  Add-PodeRoute -Method Put -Path '/api/setups/:name' -ScriptBlock {
    Invoke-UiApi -Lock { Save-UiSetup $WebEvent.Data -OldName $WebEvent.Parameters['name'] }
  }
  Add-PodeRoute -Method Delete -Path '/api/setups/:name' -ScriptBlock {
    Invoke-UiApi -Lock { Remove-UiSetup $WebEvent.Parameters['name']; @{ ok = $true } }
  }
  Add-PodeRoute -Method Get -Path '/api/setups-export' -ScriptBlock {
    try {
      $bytes = Export-UiSetups @("$($WebEvent.Query['names'])" -split ',')
      Add-PodeHeader -Name 'Content-Disposition' -Value 'attachment; filename="image-setups.zip"'
      Write-PodeTextResponse -Bytes $bytes -ContentType 'application/zip'
    }
    catch { Write-PodeJsonResponse -StatusCode 400 -Value @{ error = $_.Exception.Message } }
  }
  Add-PodeRoute -Method Post -Path '/api/setups-import' -ScriptBlock { Invoke-UiApi -Lock { Import-UiSetups $WebEvent.Data.zip } }
  Add-PodeRoute -Method Put -Path '/api/setup-repo' -ScriptBlock {
    Invoke-UiApi -Lock { $d = $WebEvent.Data; Set-UiSetupRepo -Url $d.url -Branch $d.branch -Folder $d.folder }
  }
  Add-PodeRoute -Method Post -Path '/api/setups/:name/git' -ScriptBlock { Invoke-UiApi -Lock { Send-UiSetupToGit $WebEvent.Parameters['name'] } }
  Add-PodeRoute -Method Post -Path '/api/setups-pull' -ScriptBlock { Invoke-UiApi -Lock { Import-UiSetupsFromGit } }

  # --- Images and tags --------------------------------------------------------
  Add-PodeRoute -Method Get -Path '/api/pcs/:id/images' -ScriptBlock {
    Invoke-UiApi { Get-UiImages -Id $WebEvent.Parameters['id'] }
  }
  Add-PodeRoute -Method Post -Path '/api/pcs/:id/promote' -ScriptBlock {
    Invoke-UiApi -Lock { $d = $WebEvent.Data; Invoke-UiPromote -Id $WebEvent.Parameters['id'] -Stream $d.stream -Name $d.name -Force ([bool]$d.force) }
  }
  Add-PodeRoute -Method Post -Path '/api/pcs/:id/rollback' -ScriptBlock {
    Invoke-UiApi -Lock { Invoke-UiRollback -Id $WebEvent.Parameters['id'] -Stream $WebEvent.Data.stream }
  }

  # --- Builds and history -----------------------------------------------------
  Add-PodeRoute -Method Post -Path '/api/builds' -ScriptBlock {
    Invoke-UiApi -Lock {
      $d = $WebEvent.Data
      Start-UiBuild (Get-PodeState -Name 'build') -Id $d.pcId -SetupName "$($d.setup)" -KeepFailed ([bool]$d.keepFailed) `
        -NoPromote ([bool]$d.noPromote) -VerifyOnly "$($d.verifyOnly)"
    }
  }
  Add-PodeRoute -Method Get -Path '/api/pcs/:id/runs' -ScriptBlock {
    Invoke-UiApi { Get-UiRuns -Id $WebEvent.Parameters['id'] -Build (Get-PodeState -Name 'build') }
  }
  Add-PodeRoute -Method Get -Path '/api/pcs/:id/runs/:run' -ScriptBlock {
    Invoke-UiApi { Get-UiRun -Id $WebEvent.Parameters['id'] -RunId $WebEvent.Parameters['run'] }
  }
  Add-PodeRoute -Method Get -Path '/api/pcs/:id/runs/:run/log' -ScriptBlock {
    Invoke-UiApi { Get-UiRunLog -Id $WebEvent.Parameters['id'] -RunId $WebEvent.Parameters['run'] -Offset ([long]("0$($WebEvent.Query['offset'])")) }
  }
  Add-PodeRoute -Method Get -Path '/api/audit' -ScriptBlock { Invoke-UiApi { Get-UiAudit } }
}
