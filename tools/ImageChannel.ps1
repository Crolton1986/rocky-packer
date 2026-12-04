<#
.SYNOPSIS
  Image channel tags on Prism Central. PowerShell twin of tools/image-channel.sh.

.DESCRIPTION
  ./tools/ImageChannel.ps1 [-VarFile FILE] latest   STREAM
  ./tools/ImageChannel.ps1 [-VarFile FILE] list     STREAM
  ./tools/ImageChannel.ps1 [-VarFile FILE] promote  STREAM IMAGE_NAME [--force]
  ./tools/ImageChannel.ps1 [-VarFile FILE] rollback STREAM
  ./tools/ImageChannel.ps1 [-VarFile FILE] ensure   STREAM
  ./tools/ImageChannel.ps1 [-VarFile FILE] delete   IMAGE_NAME
  ./tools/ImageChannel.ps1 [-VarFile FILE] check    [--json] [STREAM...]

  Exit: 0 ok, 1 error, 2 no image carries STREAM-latest, 3 several do (re-run the
  promotion), 64 usage. Credentials and address as for build.ps1. See README.md,
  "Image channels".
#>
#Requires -Version 7.3
param(
  [string[]]$VarFile,
  [switch]$Force,
  [Parameter(Position = 0)][string]$Command,
  [Parameter(Position = 1, ValueFromRemainingArguments)][string[]]$Rest
)
$ErrorActionPreference = 'Stop'
# pwsh -File passes '-VarFile a,b' as one string; split it so both spellings work.
$VarFile = @($VarFile | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
Import-Module (Join-Path $PSScriptRoot 'ImageChannel.psm1') -Force

function Show-Usage { Get-Help $PSCommandPath -Full | Out-String | Write-Host; exit 64 }
$counts = @{ latest = 1; list = 1; ensure = 1; rollback = 1; delete = 1; promote = 2 }
if ($Command -eq 'check') {
  $json = $Rest -contains '--json'
  try { $r = Test-IcReady -VarFile $VarFile -Streams @($Rest | Where-Object { $_ -and $_ -ne '--json' }) }
  catch { [Console]::Error.WriteLine('image-channel: ERROR: ' + $_.Exception.Message); exit 1 }
  if ($json) { ConvertTo-Json -InputObject @($r.Results) -Depth 4 }
  else { $r.Results | ForEach-Object { '  {0,-5}  {1,-12}  {2}' -f $_.status, $_.name, $_.detail } }
  exit $(if ($r.Ready) { 0 } else { 1 })
}
if (-not $counts.ContainsKey("$Command")) { Show-Usage }
# --force (the bash spelling) or -Force both work.
$args_ = @($Rest | Where-Object { $_ -and $_ -ne '--force' })
$force = $Force -or ($Rest -contains '--force')
if ($args_.Count -ne $counts[$Command] -or ($force -and $Command -ne 'promote')) { Show-Usage }
$Arg1 = $args_[0]; $Arg2 = if ($args_.Count -gt 1) { $args_[1] } else { $null }

try {
  $conn = New-IcConnection -VarFile $VarFile
  switch ($Command) {
    latest   { $l = Get-IcLatest -Conn $conn -Stream $Arg1; Write-Output "$($l.Name)`t$($l.ExtId)" }
    list     {
      Write-Output "STATE`tCREATED`tNAME"
      Get-IcStreamImages -Conn $conn -Stream $Arg1 | ForEach-Object { Write-Output "$($_.State)`t$($_.Created.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'))`t$($_.Name)" }
    }
    ensure   { Initialize-IcStream -Conn $conn -Stream $Arg1 }
    promote  { Invoke-IcPromote -Conn $conn -Stream $Arg1 -Name $Arg2 -Force:$force }
    rollback { $null = Invoke-IcRollback -Conn $conn -Stream $Arg1 }
    delete   { Remove-IcImage -Conn $conn -Name $Arg1 }
  }
  exit 0
}
catch {
  $code = if ($_.Exception.PSObject.Properties['ExitCode']) { $_.Exception.ExitCode } else { 1 }
  $prefix = if ($code -eq 1) { 'image-channel: ERROR: ' } else { 'image-channel: ' }
  [Console]::Error.WriteLine($prefix + $_.Exception.Message)
  exit $code
}
