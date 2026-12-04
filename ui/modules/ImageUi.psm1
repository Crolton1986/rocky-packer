#Requires -Version 7.4
# The local web UI's logic: environments (one per Prism Central: site settings, API key,
# readiness), image channel views and actions (through tools/ImageChannel.psm1), build
# history (output/<pc>/runs) and launching builds. Image setups live in Setups.psm1.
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

# Site settings of an environment: the Prism Central half of a var file. An image setup may
# not set these (Setups.psm1), so a build's environment file + setup file never disagree.
# The package mirror is not one of them: it serves one distro, so it belongs to the image setup.
$script:SiteKeys = 'nutanix_endpoint', 'nutanix_port', 'nutanix_insecure', 'cluster_name', 'subnet_name', 'ntp_servers'
function Get-UiSiteKeys { $script:SiteKeys }

# The var file a build passes first: written from the saved site settings, or (Prism Centrals
# saved before environments had their own settings) the var file they were set up with.
function Get-UiEnvFile($Pc) {
  if (-not $Pc.Contains('site') -or -not $Pc.site) { return $Pc.varFile }
  $dir = Join-Path $script:DataDir 'env'
  $f = Join-Path $dir "$($Pc.id).pkrvars.hcl"
  if (-not (Test-Path -LiteralPath $f)) { Write-UiEnvFile $Pc }
  $f
}
function Write-UiEnvFile($Pc) {
  $dir = Join-Path $script:DataDir 'env'
  $null = New-Item -ItemType Directory -Force $dir
  $s = $Pc.site
  $q = { param($v) '"' + ("$v" -replace '\\', '\\' -replace '"', '\"') + '"' }
  $lines = @("# Environment $($Pc.name), written by the rocky-packer local UI. Site data: keep it out of git.",
    "nutanix_endpoint = $(& $q $s.nutanix_endpoint)", "nutanix_port     = $([int]$s.nutanix_port)",
    "nutanix_insecure = $(if ($s.nutanix_insecure) { 'true' } else { 'false' })",
    "cluster_name     = $(& $q $s.cluster_name)", "subnet_name      = $(& $q $s.subnet_name)")
  # Saved before mirrors moved to setups: still written, so builds keep using it until the
  # environment is saved again (Settings says so). A setup's mirror wins, as the later file.
  if ($s.Contains('repo_mirror_url') -and $s.repo_mirror_url) { $lines += "repo_mirror_url  = $(& $q $s.repo_mirror_url)" }
  if (@($s.ntp_servers).Count) { $lines += 'ntp_servers      = [' + ((@($s.ntp_servers) | ForEach-Object { & $q $_ }) -join ', ') + ']' }
  Set-Content -LiteralPath (Join-Path $dir "$($Pc.id).pkrvars.hcl") -Value $lines -Encoding utf8
}

# Site settings from an existing var file, to fill the form ("Import from var file").
function Read-UiSiteFromVarFile([string]$VarFile) {
  $VarFile = "$VarFile".Trim()
  if (-not $VarFile) { throw 'Give the path of the var file to import from.' }
  $VarFile = [IO.Path]::GetFullPath($VarFile, $script:Root)
  if (-not (Test-Path -LiteralPath $VarFile -PathType Leaf)) { throw "No file at '$VarFile'." }
  $text = Get-Content -LiteralPath $VarFile -Raw
  $ntp = @()
  $m = [regex]::Match($text, '(?ms)^\s*ntp_servers\s*=\s*\[(.*?)\]')
  if ($m.Success) { $ntp = @([regex]::Matches($m.Groups[1].Value, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value }) }
  $port = Get-IcVarValue $VarFile 'nutanix_port'
  [ordered]@{ nutanix_endpoint = "$(Get-IcVarValue $VarFile 'nutanix_endpoint')"; nutanix_port = if ($port) { [int]$port } else { 9440 }
    nutanix_insecure = (Get-IcVarValue $VarFile 'nutanix_insecure') -eq 'true'; cluster_name = "$(Get-IcVarValue $VarFile 'cluster_name')"
    subnet_name = "$(Get-IcVarValue $VarFile 'subnet_name')"; ntp_servers = $ntp
    # Not a site setting any more; returned so the form can say to put it in a setup.
    mirror = "$(Get-IcVarValue $VarFile 'repo_mirror_url')" }
}

function Assert-UiSite($Site) {
  if (-not $Site) { throw 'Fill in the Prism Central settings.' }
  $g = { param($k) if ($Site -is [System.Collections.IDictionary]) { $Site[$k] } elseif ($Site.PSObject.Properties[$k]) { $Site.$k } else { $null } }
  $s = [ordered]@{
    nutanix_endpoint = "$(& $g 'nutanix_endpoint')".Trim(); nutanix_port = "$(& $g 'nutanix_port')".Trim()
    nutanix_insecure = [bool](& $g 'nutanix_insecure'); cluster_name = "$(& $g 'cluster_name')".Trim()
    subnet_name = "$(& $g 'subnet_name')".Trim()
    ntp_servers = @(@(& $g 'ntp_servers') | ForEach-Object { "$_" -split '[,\s]+' } | Where-Object { $_ })
  }
  if ($s.nutanix_endpoint -notmatch '^[A-Za-z0-9][A-Za-z0-9.:\[\]-]{0,252}$') { throw 'Prism Central address: a host name or IP address.' }
  if (-not $s.nutanix_port) { $s.nutanix_port = 9440 }
  if ("$($s.nutanix_port)" -notmatch '^\d{1,5}$' -or [int]$s.nutanix_port -lt 1 -or [int]$s.nutanix_port -gt 65535) { throw 'Port: a number from 1 to 65535.' }
  $s.nutanix_port = [int]$s.nutanix_port
  foreach ($k in 'cluster_name', 'subnet_name') {
    if (-not $s[$k]) { throw "$($k -replace '_', ' ') is required: the name as Prism Central shows it." }
    if ($s[$k] -match '["\\\r\n]' -or $s[$k].Length -gt 80) { throw "$($k -replace '_', ' '): no quotes or backslashes, up to 80 characters." }
  }
  foreach ($n in $s.ntp_servers) { if ($n -notmatch '^[A-Za-z0-9.:-]+$') { throw "NTP server '$n' is not a host name or IP address." } }
  $s
}

function Get-UiPcs {
  $keys = try { Read-UiKeys } catch { @{} }
  @((Get-UiConfig).pcs | ForEach-Object {
      $f = Get-UiEnvFile $_
      $site = if ($_.Contains('site') -and $_.site) { $_.site } else { $null }
      [ordered]@{ id = $_.id; name = $_.name; endpoint = $(try { Get-IcVarValue $f 'nutanix_endpoint' } catch { $null })
        site = $site; varFile = if ($site) { $null } else { $_.varFile }; envFile = $f
        varFileOk = [bool]($f -and (Test-Path -LiteralPath $f)); hasKey = $keys.ContainsKey($_.id)
        readiness = Get-UiReadiness $_ $keys }
    })
}

function ConvertTo-UiId([string]$Name) { ($Name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-') }

# Add (no Id) or change an environment. ApiKey: new key, or empty to keep the saved one.
function Set-UiPc([string]$Id, [string]$Name, $Site, [string]$ApiKey) {
  $c = Get-UiConfig
  $Name = "$Name".Trim()
  if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]{0,39}$') { throw 'Name: letters, digits, spaces, dot, dash or underscore, up to 40 characters.' }
  $Site = Assert-UiSite $Site
  if ($Id) {
    $pc = @($c.pcs | Where-Object { $_.id -eq $Id })
    if (-not $pc) { throw "No Prism Central '$Id'." }
    $pc = $pc[0]; $pc.name = $Name; $pc.site = $Site; $null = $pc.Remove('varFile')
  }
  else {
    $Id = ConvertTo-UiId $Name
    if (-not $Id) { throw 'Pick a name with at least one letter or digit.' }
    if (@($c.pcs | Where-Object { $_.id -eq $Id })) { throw "A Prism Central called '$Name' already exists." }
    if (-not $ApiKey) { throw 'Enter the API key for this Prism Central.' }
    $pc = @{ id = $Id; name = $Name; site = $Site }
    $c.pcs = @($c.pcs) + @($pc)
  }
  Save-UiConfig $c
  Write-UiEnvFile $pc
  if ($ApiKey) { $k = Read-UiKeys; $k[$Id] = $ApiKey.Trim(); Write-UiKeys $k }
  Write-UiAudit 'settings' "Saved Prism Central $Name ($($Site.nutanix_endpoint), cluster $($Site.cluster_name), subnet $($Site.subnet_name))$(if ($ApiKey) { ', new API key' })" $Id
  @{ id = $Id }
}

function Remove-UiPc([string]$Id) {
  $pc = Get-UiPc $Id
  $c = Get-UiConfig
  $c.pcs = @($c.pcs | Where-Object { $_.id -ne $Id })
  Save-UiConfig $c
  $k = Read-UiKeys
  if ($k.ContainsKey($Id)) { $k.Remove($Id); Write-UiKeys $k }
  Remove-Item -LiteralPath (Join-Path $script:DataDir "env/$Id.pkrvars.hcl"), (Join-Path $script:DataDir "checks/$Id.json") -Force -ErrorAction SilentlyContinue
  Write-UiAudit 'settings' "Removed Prism Central $($pc.name)" $Id
}

# --- readiness -------------------------------------------------------------------
# The ready mark is the one build.sh / build.ps1 use (tools/ImageChannel.psm1), in this
# environment's output folder, so a check here and a build there agree. The last check's
# result is also kept in ui/data/checks/<id>.json to show why an environment isn't ready.
function Get-UiReadyHash($Pc, [string]$Key) {
  Get-IcReadyHash -VarFile (Get-UiEnvFile $Pc) -Username 'X-ntnx-api-key' -Password $Key
}
function Get-UiReadiness($Pc, $Keys) {
  if (-not $Keys) { $Keys = try { Read-UiKeys } catch { @{} } }
  $key = $Keys[$Pc.id]
  if (-not $key) { return [ordered]@{ state = 'nokey'; detail = 'No API key saved.' } }
  $mark = Get-IcReadyMark (Get-UiOutputDir $Pc.id) (Get-UiReadyHash $Pc $key)
  if ($mark) {
    $warn = @($mark.results | Where-Object { $_.status -eq 'warn' })
    return [ordered]@{ state = if ($warn) { 'warnings' } else { 'ready' }; checked = $mark.checked; streams = @($mark.streams); results = @($mark.results) }
  }
  $f = Join-Path $script:DataDir "checks/$($Pc.id).json"
  $last = if (Test-Path -LiteralPath $f) { try { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch { $null } } else { $null }
  if ($last -and -not $last.ready) { return [ordered]@{ state = 'notready'; checked = $last.checked; results = @($last.results) } }
  $why = if ($last) { 'Settings changed or a build failed since the last check.' } else { 'Not checked yet.' }
  [ordered]@{ state = 'unchecked'; checked = if ($last) { $last.checked } else { $null }; detail = $why }
}

# Run the readiness check for an environment (and the streams of every image setup, whose
# categories it creates if missing), remember the result, and return the readiness.
function Invoke-UiCheck([string]$Id, [string[]]$Streams = @()) {
  $pc = Get-UiPc $Id
  $key = (Read-UiKeys)[$Id]
  if (-not $key) { throw "No API key saved for $($pc.name). Add it on Settings." }
  $f = Get-UiEnvFile $pc
  $Streams = @($Streams | Where-Object { $_ } | Sort-Object -Unique)
  $r = Test-IcReady -VarFile $f -Streams $Streams -ApiKey $key
  $out = Get-UiOutputDir $Id
  $hash = Get-UiReadyHash $pc $key
  if ($r.Ready) { Save-IcReadyMark $out $hash $Streams $r.Results (Get-IcVarValue $f 'nutanix_endpoint') }
  else { Remove-IcReadyMark $out $hash }
  $dir = Join-Path $script:DataDir 'checks'
  $null = New-Item -ItemType Directory -Force $dir
  Save-UiJson (Join-Path $dir "$Id.json") ([ordered]@{ checked = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); ready = $r.Ready; results = @($r.Results) })
  $fails = @($r.Results | Where-Object { $_.status -eq 'fail' } | ForEach-Object { "$($_.name): $($_.detail)" })
  Write-UiAudit 'check' "$($pc.name) $(if ($r.Ready) { 'is ready to build on' } else { 'is not ready: ' + ($fails -join '; ') })" $Id
  Get-UiReadiness $pc
}

# Connection for one Prism Central. Messages from the tools land in $Messages.
function Get-UiConnection([string]$Id, [System.Collections.Generic.List[string]]$Messages) {
  $pc = Get-UiPc $Id
  $key = (Read-UiKeys)[$Id]
  if (-not $key) { throw "No API key saved for $($pc.name). Add it on Settings." }
  if (-not $Messages) { $Messages = [System.Collections.Generic.List[string]]::new() }
  $log = { param($m) $Messages.Add($m) }.GetNewClosure()
  New-IcConnection -VarFile (Get-UiEnvFile $pc) -ApiKey $key -Log $log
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
  @{ running = -not $p.HasExited; pcId = $Build.PcId; runId = $Build.RunId; started = $Build.Started; setup = $Build.Setup
     exitCode = if ($p.HasExited) { $p.ExitCode } else { $null } }
}

# Build image setup SetupName on environment Id. The environment must be ready; one never
# checked (or whose mark a failed build or a settings change cleared) is checked first.
function Start-UiBuild($Build, [string]$Id, [string]$SetupName, [bool]$KeepFailed, [bool]$NoPromote, [string]$VerifyOnly) {
  if ($Build.Process -and -not $Build.Process.HasExited) { throw "A build is already running ($($Build.RunId)). Wait for it to finish." }
  Update-UiBuild $Build   # audit the previous build if the timer hasn't yet
  $pc = Get-UiPc $Id
  $envFile = Get-UiEnvFile $pc
  if (-not $envFile -or -not (Test-Path -LiteralPath $envFile)) { throw "The var file for $($pc.name) is missing ($envFile). Edit it on Settings." }
  $key = (Read-UiKeys)[$Id]
  if (-not $key) { throw "No API key saved for $($pc.name). Add it on Settings." }
  $setup = Get-UiSetup $SetupName
  $setupFile = Get-UiSetupFile $setup.name
  if ($VerifyOnly -and $VerifyOnly -notmatch '^[A-Za-z0-9._-]{1,80}$') { throw 'Image name to verify: letters, digits, dot, dash or underscore.' }
  $ready = Get-UiReadiness $pc
  if ($ready.state -eq 'unchecked') { $ready = Invoke-UiCheck $Id @(Get-UiSetupStreams) }
  if ($ready.state -notin 'ready', 'warnings') {
    throw "$($pc.name) is not ready to build on. See its check on Settings, fix what failed, then Check again."
  }
  $runId = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-ui'
  $psi = [Diagnostics.ProcessStartInfo]::new()
  $psi.UseShellExecute = $false
  $psi.WorkingDirectory = $script:Root
  # The build writes its own log (output/<pc>/runs/<id>/build.log); drop the console copy.
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  if ($IsWindows) {
    $psi.FileName = (Get-Process -Id $PID).Path
    $a = @('-NoProfile', '-File', (Join-Path $script:Root 'build.ps1'), '-VarFile', "$envFile,$setupFile", '-RunId', $runId)
    if ($KeepFailed) { $a += '-KeepFailed' }; if ($NoPromote) { $a += '-NoPromote' }
    if ($VerifyOnly) { $a += '-VerifyOnly', $VerifyOnly }
  }
  else {
    $psi.FileName = 'bash'
    $a = @((Join-Path $script:Root 'build.sh'), '-var-file', $envFile, '-var-file', $setupFile, '--run-id', $runId)
    if ($KeepFailed) { $a += '--keep-failed' }; if ($NoPromote) { $a += '--no-promote' }
    if ($VerifyOnly) { $a += '--verify-only', $VerifyOnly }
  }
  foreach ($x in $a) { $psi.ArgumentList.Add($x) }
  # The key goes to this child only, never into the UI's own environment. The setup file
  # carries the CIS level, so a CIS_LEVEL from the UI's own environment must not override it.
  $psi.Environment['NUTANIX_API_KEY'] = $key
  foreach ($n in 'NUTANIX_USERNAME', 'NUTANIX_PASSWORD', 'CIS_LEVEL') { $null = $psi.Environment.Remove($n) }
  $psi.Environment['OUTPUT_DIR'] = Get-UiOutputDir $Id
  $p = [Diagnostics.Process]::Start($psi)
  $p.BeginOutputReadLine(); $p.BeginErrorReadLine()
  $Build.Process = $p; $Build.PcId = $Id; $Build.RunId = $runId; $Build.Reported = $false; $Build.Setup = $setup.name
  $Build.Started = (Get-Date).ToUniversalTime().ToString('o')
  $what = if ($VerifyOnly) { "verify of $VerifyOnly (setup $($setup.name))" } else { "build of setup $($setup.name)" }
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

Export-ModuleMember -Function Initialize-ImageUi, Invoke-UiApi, Get-UiPcs, Set-UiPc, Remove-UiPc, Invoke-UiCheck,
  Read-UiSiteFromVarFile, Get-UiSiteKeys, Get-UiConfig, Save-UiConfig, Save-UiJson,
  Get-UiImages, Invoke-UiPromote, Invoke-UiRollback, Get-UiRuns, Get-UiRun, Get-UiRunLog,
  Get-UiBuildStatus, Start-UiBuild, Update-UiBuild, Write-UiAudit, Get-UiAudit
