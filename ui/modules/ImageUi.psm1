#Requires -Version 7.4
# The local web UI's logic: saved Prism Centrals, image channel views and actions (through
# tools/ImageChannel.psm1), build history (output/<pc>/runs) and launching builds.
Set-StrictMode -Version Latest

# Pode imports modules again in every request runspace, so the paths come from the
# environment Start-ImageUi.ps1 sets, not from state set at start-up.
$script:Root = $env:IMAGEUI_ROOT
$script:DataDir = $env:IMAGEUI_DATA

function Initialize-ImageUi([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$DataDir) {
  $script:Root = $Root
  if (-not (Test-Path -LiteralPath $DataDir)) {
    $null = New-Item -ItemType Directory -Path $DataDir -Force
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($DataDir, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
  }
  $script:DataDir = (Resolve-Path -LiteralPath $DataDir).Path
  Initialize-UiSecrets -DataDir $script:DataDir
}

# --- API glue ------------------------------------------------------------------
# Runs a route body and writes its last output as JSON; errors become 400 { error }.
function Invoke-UiApi([Parameter(Mandatory, Position = 0)][scriptblock]$ScriptBlock, [switch]$Lock) {
  try {
    $out = @(if ($Lock) { Lock-PodeObject -Return -ScriptBlock $ScriptBlock } else { & $ScriptBlock })
    $result = if ($out.Count -gt 0) { $out[$out.Count - 1] } else { @{ ok = $true } }
    Write-PodeJsonResponse -Value $result -Depth 10
  }
  catch { Write-PodeJsonResponse -StatusCode 400 -Value @{ error = $_.Exception.Message } }
}

# --- config ----------------------------------------------------------------------
function Save-UiJson([string]$Path, $Value) {
  $tmp = "$Path.tmp"
  $Value | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $tmp -Encoding utf8
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Get-UiConfig {
  $p = Join-Path $script:DataDir 'config.json'
  $c = if (Test-Path -LiteralPath $p) { Get-Content -LiteralPath $p -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
  if (-not $c.ContainsKey('pcs') -or $null -eq $c.pcs) { $c.pcs = @() }
  $c.pcs = @($c.pcs)
  $c
}
function Save-UiConfig($Config) { Save-UiJson (Join-Path $script:DataDir 'config.json') $Config }

function Get-UiPc([string]$Id) {
  $pc = @((Get-UiConfig).pcs | Where-Object { $_.id -eq $Id })
  if (-not $pc) { throw "No Prism Central '$Id' is set up. Add it on Settings." }
  $pc[0]
}

function Get-UiPcs {
  $keys = try { Read-UiKeys } catch { @{} }
  @((Get-UiConfig).pcs | ForEach-Object {
      $endpoint = try { Get-IcVarValue $_.varFile 'nutanix_endpoint' } catch { $null }
      [ordered]@{ id = $_.id; name = $_.name; varFile = $_.varFile; endpoint = $endpoint
        varFileOk = [bool](Test-Path -LiteralPath $_.varFile); hasKey = $keys.ContainsKey($_.id) }
    })
}

function ConvertTo-UiId([string]$Name) { ($Name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-') }

function Assert-UiVarFile([string]$VarFile) {
  if (-not $VarFile) { throw 'Give the path to this Prism Central''s var file (site.pkrvars.hcl).' }
  if (-not (Test-Path -LiteralPath $VarFile -PathType Leaf)) { throw "No file at '$VarFile'." }
  if (-not (Get-IcVarValue $VarFile 'nutanix_endpoint')) { throw "'$VarFile' has no nutanix_endpoint line." }
}

# Add (no Id) or change a Prism Central. ApiKey: new key, or empty to keep the saved one.
function Set-UiPc([string]$Id, [string]$Name, [string]$VarFile, [string]$ApiKey) {
  $c = Get-UiConfig
  $Name = "$Name".Trim()
  if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]{0,39}$') { throw 'Name: letters, digits, spaces, dot, dash or underscore, up to 40 characters.' }
  $VarFile = "$VarFile".Trim()
  if ($VarFile) { $VarFile = [IO.Path]::GetFullPath($VarFile, $script:Root) }
  Assert-UiVarFile $VarFile
  if ($Id) {
    $pc = @($c.pcs | Where-Object { $_.id -eq $Id })
    if (-not $pc) { throw "No Prism Central '$Id'." }
    $pc[0].name = $Name; $pc[0].varFile = $VarFile
  }
  else {
    $Id = ConvertTo-UiId $Name
    if (-not $Id) { throw 'Pick a name with at least one letter or digit.' }
    if (@($c.pcs | Where-Object { $_.id -eq $Id })) { throw "A Prism Central called '$Name' already exists." }
    if (-not $ApiKey) { throw 'Enter the API key for this Prism Central.' }
    $c.pcs = @($c.pcs) + @(@{ id = $Id; name = $Name; varFile = $VarFile })
  }
  Save-UiConfig $c
  if ($ApiKey) { $k = Read-UiKeys; $k[$Id] = $ApiKey.Trim(); Write-UiKeys $k }
  Write-UiAudit 'settings' "Saved Prism Central $Name ($VarFile)$(if ($ApiKey) { ', new API key' })" $Id
  @{ id = $Id }
}

function Remove-UiPc([string]$Id) {
  $pc = Get-UiPc $Id
  $c = Get-UiConfig
  $c.pcs = @($c.pcs | Where-Object { $_.id -ne $Id })
  Save-UiConfig $c
  $k = Read-UiKeys
  if ($k.ContainsKey($Id)) { $k.Remove($Id); Write-UiKeys $k }
  Write-UiAudit 'settings' "Removed Prism Central $($pc.name)" $Id
}

# Connection for one Prism Central. Messages from the tools land in $Messages.
function Get-UiConnection([string]$Id, [System.Collections.Generic.List[string]]$Messages) {
  $pc = Get-UiPc $Id
  $key = (Read-UiKeys)[$Id]
  if (-not $key) { throw "No API key saved for $($pc.name). Add it on Settings." }
  if (-not $Messages) { $Messages = [System.Collections.Generic.List[string]]::new() }
  $log = { param($m) $Messages.Add($m) }.GetNewClosure()
  New-IcConnection -VarFile $pc.varFile -ApiKey $key -Log $log
}

function Invoke-UiChannel([string]$Id, [scriptblock]$Action) {
  $msgs = [System.Collections.Generic.List[string]]::new()
  $conn = Get-UiConnection $Id $msgs
  try { $result = & $Action $conn }
  catch {
    $m = ($msgs + @($_.Exception.Message)) -join "`n"
    throw $m
  }
  @{ ok = $true; messages = @($msgs); result = $result }
}

function Test-UiPc([string]$Id) {
  Invoke-UiChannel $Id { param($c) @(Get-IcStreams -Conn $c) }
}

function Get-UiImages([string]$Id) {
  $r = Invoke-UiChannel $Id {
    param($c)
    @(Get-IcStreams -Conn $c | ForEach-Object {
        $s = $_
        [ordered]@{ stream = $s; images = @(Get-IcStreamImages -Conn $c -Stream $s | ForEach-Object {
              [ordered]@{ state = $_.State; name = $_.Name; extId = $_.ExtId; created = $_.Created.UtcDateTime.ToString('o') } }) }
      })
  }
  @{ streams = @($r.result) }
}

function Invoke-UiPromote([string]$Id, [string]$Stream, [string]$Name, [bool]$Force) {
  $pc = Get-UiPc $Id
  try { $r = Invoke-UiChannel $Id { param($c) Invoke-IcPromote -Conn $c -Stream $Stream -Name $Name -Force:$Force } }
  catch { Write-UiAudit 'promote' "FAILED: promote $Name to $Stream-latest on $($pc.name): $($_.Exception.Message)" $Id; throw }
  Write-UiAudit 'promote' "Promoted $Name to $Stream-latest on $($pc.name)$(if ($Force) { ' (forced)' })" $Id
  $r
}

function Invoke-UiRollback([string]$Id, [string]$Stream) {
  $pc = Get-UiPc $Id
  try { $r = Invoke-UiChannel $Id { param($c) Invoke-IcRollback -Conn $c -Stream $Stream } }
  catch { Write-UiAudit 'rollback' "FAILED: roll back $Stream on $($pc.name): $($_.Exception.Message)" $Id; throw }
  Write-UiAudit 'rollback' "Rolled back $Stream on $($pc.name): $($r.result.Latest) is latest, $($r.result.Revoked) revoked" $Id
  $r
}

# --- runs ------------------------------------------------------------------------
# Each Prism Central builds into its own output folder, so their runs and files never mix.
function Get-UiOutputDir([string]$Id) {
  $base = if ($env:IMAGEUI_OUTPUT) { $env:IMAGEUI_OUTPUT } else { Join-Path $script:Root 'output' }
  Join-Path $base $Id
}

function Read-UiRunFile([string]$Path) {
  $h = [ordered]@{}
  if (Test-Path -LiteralPath $Path) {
    foreach ($line in Get-Content -LiteralPath $Path) { if ($line -match '^([a-z_]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } }
  }
  $h
}

function Assert-UiRunId([string]$RunId) { if ($RunId -notmatch '^[A-Za-z0-9._-]+$') { throw 'Bad run id.' } }

function Get-UiRuns([string]$Id, $Build) {
  $null = Get-UiPc $Id
  $dir = Join-Path (Get-UiOutputDir $Id) 'runs'
  if (-not (Test-Path -LiteralPath $dir)) { return @{ items = @() } }
  $items = @(Get-ChildItem -LiteralPath $dir -Directory | Sort-Object Name -Descending | Select-Object -First 100 | ForEach-Object {
      $r = Read-UiRunFile (Join-Path $_.FullName 'run.txt')
      $r['run_id'] = $_.Name
      if (-not $r.Contains('result')) {
        $r['result'] = if ($Build -and $Build.RunId -eq $_.Name -and $Build.PcId -eq $Id -and -not $Build.Process.HasExited) { 'running' } else { 'unknown' }
      }
      $r
    })
  @{ items = $items }
}

function Get-UiRun([string]$Id, [string]$RunId) {
  $null = Get-UiPc $Id
  Assert-UiRunId $RunId
  $dir = Join-Path (Get-UiOutputDir $Id) 'runs' $RunId
  if (-not (Test-Path -LiteralPath $dir)) { throw "No run $RunId." }
  $checks = [ordered]@{}
  foreach ($c in 'clone_a', 'clone_b') {
    $f = Join-Path $dir 'verify' $c 'checks.txt'
    if (Test-Path -LiteralPath $f) { $checks[$c] = Get-Content -LiteralPath $f -Raw }
  }
  @{ run = Read-UiRunFile (Join-Path $dir 'run.txt'); checks = $checks }
}

# Log text from byte Offset on, so the page can follow a running build.
function Get-UiRunLog([string]$Id, [string]$RunId, [long]$Offset) {
  $null = Get-UiPc $Id
  Assert-UiRunId $RunId
  $f = Join-Path (Get-UiOutputDir $Id) 'runs' $RunId 'build.log'
  if (-not (Test-Path -LiteralPath $f)) { return @{ text = ''; offset = 0 } }
  $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
  try {
    if ($Offset -gt $fs.Length -or $Offset -lt 0) { $Offset = 0 }
    $null = $fs.Seek($Offset, 'Begin')
    $buf = [byte[]]::new([Math]::Min(1MB, $fs.Length - $Offset))
    $n = $fs.Read($buf, 0, $buf.Length)
    # Strip terminal colour codes; the page shows plain text.
    $text = [Text.Encoding]::UTF8.GetString($buf, 0, $n) -replace "`e\[[0-9;]*[A-Za-z]", ''
    @{ text = $text; offset = $Offset + $n }
  }
  finally { $fs.Dispose() }
}

# --- builds ----------------------------------------------------------------------
# One build at a time: the builds share .tools/ and Packer's plugin folder.
function Get-UiBuildStatus($Build) {
  if (-not $Build.Process) { return @{ running = $false } }
  $p = $Build.Process
  @{ running = -not $p.HasExited; pcId = $Build.PcId; runId = $Build.RunId; started = $Build.Started
     exitCode = if ($p.HasExited) { $p.ExitCode } else { $null } }
}

function Start-UiBuild($Build, [string]$Id, [int]$CisLevel, [bool]$KeepFailed, [bool]$NoPromote, [string]$VerifyOnly) {
  if ($Build.Process -and -not $Build.Process.HasExited) { throw "A build is already running ($($Build.RunId)). Wait for it to finish." }
  Update-UiBuild $Build   # audit the previous build if the timer hasn't yet
  $pc = Get-UiPc $Id
  Assert-UiVarFile $pc.varFile
  $key = (Read-UiKeys)[$Id]
  if (-not $key) { throw "No API key saved for $($pc.name). Add it on Settings." }
  if ($CisLevel -notin 1, 2) { throw 'CIS level must be 1 or 2.' }
  $runId = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-ui'
  $psi = [Diagnostics.ProcessStartInfo]::new()
  $psi.UseShellExecute = $false
  $psi.WorkingDirectory = $script:Root
  # The build writes its own log (output/<pc>/runs/<id>/build.log); drop the console copy.
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  if ($IsWindows) {
    $psi.FileName = (Get-Process -Id $PID).Path
    $a = @('-NoProfile', '-File', (Join-Path $script:Root 'build.ps1'), '-VarFile', $pc.varFile, '-RunId', $runId)
    if ($KeepFailed) { $a += '-KeepFailed' }; if ($NoPromote) { $a += '-NoPromote' }
    if ($VerifyOnly) { $a += '-VerifyOnly', $VerifyOnly }
  }
  else {
    $psi.FileName = 'bash'
    $a = @((Join-Path $script:Root 'build.sh'), '-var-file', $pc.varFile, '--run-id', $runId)
    if ($KeepFailed) { $a += '--keep-failed' }; if ($NoPromote) { $a += '--no-promote' }
    if ($VerifyOnly) { $a += '--verify-only', $VerifyOnly }
  }
  foreach ($x in $a) { $psi.ArgumentList.Add($x) }
  # The key goes to this child only, never into the UI's own environment.
  $psi.Environment['NUTANIX_API_KEY'] = $key
  $null = $psi.Environment.Remove('NUTANIX_USERNAME'); $null = $psi.Environment.Remove('NUTANIX_PASSWORD')
  $psi.Environment['OUTPUT_DIR'] = Get-UiOutputDir $Id
  $psi.Environment['CIS_LEVEL'] = "$CisLevel"
  $p = [Diagnostics.Process]::Start($psi)
  $p.BeginOutputReadLine(); $p.BeginErrorReadLine()
  $Build.Process = $p; $Build.PcId = $Id; $Build.RunId = $runId; $Build.Reported = $false
  $Build.Started = (Get-Date).ToUniversalTime().ToString('o')
  $what = if ($VerifyOnly) { "verify of $VerifyOnly" } else { "build (CIS level $CisLevel)" }
  Write-UiAudit 'build' "Started $what on $($pc.name), run $runId$(if ($NoPromote) { ', no promote' })$(if ($KeepFailed) { ', keep failed' })" $Id
  Get-UiBuildStatus $Build
}

# Called by a timer: audit a finished build once.
function Update-UiBuild($Build) {
  if (-not $Build.Process -or -not $Build.Process.HasExited -or $Build.Reported) { return }
  $Build.Reported = $true
  $r = Read-UiRunFile (Join-Path (Get-UiOutputDir $Build.PcId) 'runs' $Build.RunId 'run.txt')
  $result = if ($r.Contains('result')) { $r.result } elseif ($Build.Process.ExitCode -eq 0) { 'passed' } else { 'failed' }
  $detail = "Run $($Build.RunId) $result"
  if ($r.Contains('image_name') -and $r.image_name) { $detail += ": $($r.image_name)" }
  if ($r.Contains('promoted') -and $r.promoted) { $detail += ", promoted $($r.promoted)" }
  if ($r.Contains('failed_step')) { $detail += " (stopped while: $($r.failed_step))" }
  Write-UiAudit 'build' $detail $Build.PcId
}

# --- audit -----------------------------------------------------------------------
function Write-UiAudit([string]$Event, [string]$Detail, [string]$PcId) {
  $line = [ordered]@{ time = (Get-Date).ToUniversalTime().ToString('o'); event = $Event; pc = $PcId; detail = $Detail } | ConvertTo-Json -Compress
  Add-Content -LiteralPath (Join-Path $script:DataDir 'audit.jsonl') -Value $line -Encoding utf8
}
function Get-UiAudit {
  $f = Join-Path $script:DataDir 'audit.jsonl'
  if (-not (Test-Path -LiteralPath $f)) { return @{ items = @() } }
  $lines = @(Get-Content -LiteralPath $f -Tail 300)
  [array]::Reverse($lines)
  @{ items = @($lines | ForEach-Object { $_ | ConvertFrom-Json }) }
}

Export-ModuleMember -Function Initialize-ImageUi, Invoke-UiApi, Get-UiPcs, Set-UiPc, Remove-UiPc, Test-UiPc,
  Get-UiImages, Invoke-UiPromote, Invoke-UiRollback, Get-UiRuns, Get-UiRun, Get-UiRunLog,
  Get-UiBuildStatus, Start-UiBuild, Update-UiBuild, Write-UiAudit, Get-UiAudit
