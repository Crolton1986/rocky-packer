<#
.SYNOPSIS
  Build, publish and verify a CIS image on Nutanix AHV (Windows wrapper). Rocky Linux 10
  by default; the var file's distro picks another definition in distros/.

.DESCRIPTION
  Same steps as build.sh: get the latest Packer (signature checked), resolve the newest
  base image of the distro and verify its signed checksum, build, then boot two clones and
  check them.

  Needs PowerShell 7.3+, Git for Windows (its bundled gpg.exe checks signatures) and
  ssh-keygen.exe (Windows OpenSSH client).
  Credentials come from the environment: NUTANIX_API_KEY (service account) or
  NUTANIX_USERNAME and NUTANIX_PASSWORD. The Prism Central address goes in the var file
  (nutanix_endpoint) or NUTANIX_ENDPOINT.

.EXAMPLE
  ./build.ps1 -VarFile .\site.pkrvars.hcl
.EXAMPLE
  ./build.ps1 -VarFile .\env.pkrvars.hcl, .\setup.pkrvars.hcl   # environment file, then image setup
.EXAMPLE
  ./build.ps1 -VarFile .\site.pkrvars.hcl -Check   # is this Prism Central ready? (also runs before a build)
.EXAMPLE
  ./build.ps1 -Lint    # fmt and validate only, no Nutanix access needed
.EXAMPLE
  ./build.ps1 -VarFile .\site.pkrvars.hcl -Rollback rocky10-cis-l1   # move <stream>-latest back one image

  After verify passes the image is promoted: tagged <stream>-latest in Prism (README,
  "Image channels"). -NoPromote skips that. An image that fails verify is deleted unless
  -KeepFailed.
#>
#Requires -Version 7.3
[CmdletBinding()]
param(
  [string[]]$VarFile,  # one or more; later files win (an environment file, then an image setup file)
  [switch]$Check,
  [switch]$SkipVerify,
  [switch]$Lint,
  [string]$VerifyOnly,
  [switch]$NoPromote,
  [switch]$KeepFailed,
  [string]$Stream,     # stream for -VerifyOnly; default from the var file or the CIS level
  [string]$Rollback,
  [string]$RunId       # name of this run's history folder, output/runs/<RunId> (default: UTC timestamp)
)
$ErrorActionPreference = 'Stop'
# pwsh -File passes '-VarFile a,b' as one string; split it so both spellings work.
$VarFile = @($VarFile | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
Set-StrictMode -Version Latest

$Root = $PSScriptRoot
$Out = if ($env:OUTPUT_DIR) { $env:OUTPUT_DIR } else { Join-Path $Root 'output' }
$Tools = Join-Path $Root '.tools'
$HashicorpFpr = 'C874011F0AB405110D02105534365D9472D7468F'

$script:Step = 'starting up'
$script:Reported = $false
$script:Failed = $false
$script:GpgDetail = @()
function Log([string]$m) { Write-Host "==> $m" }
function Die([string]$m) { throw "ERROR: $m" }
function Need([string]$c) { if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { Die "$c is required on PATH" } }
# Record what the script is doing, so a failure can say where it stopped.
function Set-Step([string]$m) { $script:Step = $m; Write-Host "--> $m" }

# The templates ask for the newest Nutanix plugin ('>= floor'). An exact pin or upper bound in the
# working tree (for example a leftover local edit) silently builds with an old plugin, and
# plugin 1.2.0 failed VM creation where the current one works. Refuse unless told otherwise.
function Assert-PluginConstraint {
  if ($env:ALLOW_PLUGIN_PIN) { return }
  foreach ($t in 'build', 'verify') {
    $f = Join-Path $Root "packer/$t/plugins.pkr.hcl"
    $m = [regex]::Match((Get-Content $f -Raw), '(?m)^\s*version\s*=\s*"([^"]+)"')
    if ($m.Success -and $m.Groups[1].Value -notmatch '^>=\s*\d') {
      Die "packer/$t/plugins.pkr.hcl pins the Nutanix plugin to '$($m.Groups[1].Value)', so builds will not use the newest release. Restore it with: git diff packer/ ; git checkout -- packer/   (set ALLOW_PLUGIN_PIN=1 to build with a pin on purpose)"
    }
  }
}

# These files run on the Linux builder VM. CRLF line endings (a Windows checkout with
# core.autocrlf=true) make bash fail with ": invalid option name" mid-build, so stop early.
function Assert-LfLineEndings {
  $bad = foreach ($d in 'scripts', 'hooks', 'scap', 'cloud-init', 'packer') {
    $p = Join-Path $Root $d
    if (Test-Path $p) {
      Get-ChildItem $p -Recurse -File | Where-Object { $_.Extension -in '.sh', '.hcl', '.cfg', '.yaml', '.yml', '.xml', '.conf', '' -or $_.FullName -match '[\\/](hooks|cloud-init)[\\/]' } |
        Where-Object { [IO.File]::ReadAllText($_.FullName).Contains("`r") } | ForEach-Object { $_.FullName.Substring($Root.Length + 1) }
    }
  }
  if ($bad) {
    Die ("CRLF line endings in files that run on Linux (the builder VM would fail with ': invalid option name'):`n  " + (($bad | Select-Object -First 10) -join "`n  ") +
      "`nFix: git pull (needs .gitattributes), then  git checkout -- scripts hooks scap cloud-init packer  to re-check them out with LF.")
  }
}

# Say what failed, the last Packer step reached, the error lines, and the Nutanix
# permission or setting that usually causes them.
function Write-Failure([string]$What, [int]$Code, [string[]]$Lines, [string]$SavedTo) {
  $text = $Lines -join "`n"
  $last = $Lines | Where-Object { $_ -match '==> [\w.-]+: ' -and $_ -notmatch '(?i)unable|error|denied|fail' } |
    Select-Object -Last 1
  if ($last) { $last = $last -replace '^.*?==> ', '' }
  $errs = $Lines | Where-Object { $_ -match '(?i)error|denied|fail|unable|timeout|refused|x509|unauthor|forbidden|not found|rate limit' } | Select-Object -Last 8
  $o = @('', "ERROR: $What failed (exit $Code)")
  if ($last) { $o += "  last Packer step: $last" }
  if ($errs) { $o += '  error output:'; $o += $errs | ForEach-Object { "    $_" } }
  if ($text -match 'ACCESS_DENIED|No permission') {
    $need = switch -Regex ($last) {
      'Creating Packer Builder virtual machine' { 'needs Create Virtual Machine, plus View on the cluster, subnet and the base image.'; break }
      '(?i)image|upload|download' { 'needs Create/Update Image (and View Image) on Prism Central.'; break }
      '(?i)power' { 'needs Update Virtual Machine Power State.'; break }
      '(?i)delete|destroy|clean' { 'needs Delete Virtual Machine / Delete Image.'; break }
      default { 'needs a role granting the permission for that operation.' }
    }
    $o += "  hint: Prism denied access. `"$(if ($last) { $last } else { $What })`" $need"
    $o += '        Check the user/service account role and that it covers this cluster and project.'
  }
  if ($text -match 'api\.github\.com|github\.com/.*plugin') { $o += '  hint: Packer could not download its Nutanix plugin from GitHub. Check proxy/firewall access to github.com and api.github.com (GitHub rate limits or a 403 also show up here). If it says "rate limit", wait for the reset it names or set PACKER_GITHUB_API_TOKEN to a GitHub token (no scopes needed).' }
  if ($text -match '(?i)\b401\b|unauthorized|authentication failed|invalid credentials') { $o += '  hint: Prism rejected the credentials. Check NUTANIX_API_KEY, or NUTANIX_USERNAME and NUTANIX_PASSWORD.' }
  if ($text -match 'x509|certificate') { $o += '  hint: TLS certificate problem talking to Prism Central. For a self-signed cert set nutanix_insecure = true in the var file.' }
  if ($text -match 'no such host|connection refused|i/o timeout|dial tcp') { $o += '  hint: cannot reach Prism Central. Check nutanix_endpoint/NUTANIX_ENDPOINT, DNS, VPN and port 9440.' }
  if ($text -match 'Timeout waiting for SSH') { $o += '  hint: the VM booted but SSH never answered. Check the subnet has DHCP and this host can route to it.' }
  $o += "  while: $script:Step"
  if ($SavedTo) { $o += "  saved copy: $SavedTo" }
  $o | ForEach-Object { Write-Host $_ -ForegroundColor Red }
}

# Run a native command, keep a copy of its output, and explain a non-zero exit code.
function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
  if ($What) { Set-Step $What } else { $What = "$(Split-Path $Exe -Leaf) $($Arguments[0])" }
  $captured = [System.Collections.Generic.List[string]]::new()
  & $Exe @Arguments 2>&1 | ForEach-Object { $line = "$_"; $captured.Add($line); Write-Host $line }
  if ($LASTEXITCODE -ne 0) {
    $saved = $null
    try {
      New-Item -ItemType Directory -Force $Out | Out-Null
      $saved = Join-Path $Out 'last-packer-failure.log'
      Set-Content $saved $captured
    } catch { $saved = $null }
    Write-Failure "$(Split-Path $Exe -Leaf) $($Arguments[0]) ($What)" $LASTEXITCODE $captured $saved
    $script:Reported = $true
    throw "$What failed"
  }
}

# gpg.exe from PATH, otherwise the copy Git for Windows ships in <Git>\usr\bin.
function Find-Gpg {
  $cmd = Get-Command gpg -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $candidates = @()
  $git = Get-Command git -ErrorAction SilentlyContinue
  if ($git) {
    # git.exe lives in <Git>\cmd or <Git>\mingw64\bin; gpg.exe in <Git>\usr\bin.
    $dir = Split-Path $git.Source
    $candidates += (Join-Path $dir '..\usr\bin\gpg.exe'), (Join-Path $dir '..\..\usr\bin\gpg.exe')
  }
  foreach ($base in $env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path ($env:LOCALAPPDATA ?? '') 'Programs')) {
    if ($base) { $candidates += Join-Path $base 'Git\usr\bin\gpg.exe' }
  }
  foreach ($c in $candidates) { if (Test-Path $c) { return (Resolve-Path $c).Path } }
  Die 'gpg not found. Install Git for Windows (it includes gpg.exe) or put gpg on PATH.'
}

function Test-GpgSignature([string]$KeyFile, [string]$Fpr, [string]$Sig, [string]$Data) {
  # Git's gpg is an MSYS build and treats 'C:/x' as a relative path, so hand it /c/x.
  $msys = { param($p) if ($IsWindows) { $p -replace '^([A-Za-z]):', { '/' + $_.Groups[1].Value.ToLower() } -replace '\\', '/' } else { $p } }
  $home_ = Join-Path $Work ("gnupg-" + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory $home_ | Out-Null
  $KeyFile, $Sig, $Data, $home_ = @($KeyFile, $Sig, $Data, $home_) | ForEach-Object { & $msys $_ }
  # Public keys only: skip gpg-agent (it often can't start under Git's MSYS gpg) and judge by the verify result.
  $imp = & $Gpg --homedir $home_ --batch --no-autostart --import $KeyFile 2>&1
  $impCode = $LASTEXITCODE
  $status = & $Gpg --homedir $home_ --batch --no-autostart --status-fd 1 --verify $Sig $Data 2>&1
  $verCode = $LASTEXITCODE
  $script:GpgDetail = @("gpg import exit $impCode", ($imp | ForEach-Object { "$_" }), "gpg verify exit $verCode", ($status | ForEach-Object { "$_" })) |
    ForEach-Object { $_ } | Where-Object { $_ }
  if ($verCode -ne 0) { return $false }
  $valid = $status | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\[GNUPG:\] VALIDSIG ' } | ForEach-Object { ($_ -split ' ')[-1] }
  if ($valid -notcontains $Fpr) {
    $script:GpgDetail += "signature is good but not from the expected key $Fpr (got: $($valid -join ', '))"
    return $false
  }
  return $true
}

function Get-Packer {
  Set-Step 'checking the latest Packer version (checkpoint-api.hashicorp.com)'
  $latest = (Invoke-RestMethod 'https://checkpoint-api.hashicorp.com/v1/check/packer').current_version
  if (-not $latest) { Die 'could not read the current Packer version' }
  foreach ($p in @('packer', (Join-Path $Tools 'packer.exe'), (Join-Path $Tools 'packer'))) {
    $cmd = Get-Command $p -ErrorAction SilentlyContinue
    if ($cmd -and ((& $cmd.Source version | Select-Object -First 1) -eq "Packer v$latest")) {
      Log "Packer $latest ($($cmd.Source))"; return $cmd.Source
    }
  }
  $os = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'darwin' } else { 'linux' }
  $arch = if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64') { 'arm64' } else { 'amd64' }
  $base = "https://releases.hashicorp.com/packer/$latest"
  $zip = "packer_${latest}_${os}_${arch}.zip"
  Set-Step "downloading Packer $latest from releases.hashicorp.com"
  Invoke-WebRequest "$base/$zip" -OutFile (Join-Path $Work $zip)
  Invoke-WebRequest "$base/packer_${latest}_SHA256SUMS" -OutFile (Join-Path $Work 'SHA256SUMS')
  Invoke-WebRequest "$base/packer_${latest}_SHA256SUMS.sig" -OutFile (Join-Path $Work 'SHA256SUMS.sig')
  Set-Step 'verifying the Packer download signature and checksum'
  if (-not (Test-GpgSignature (Join-Path $Root 'keys/hashicorp.asc') $HashicorpFpr (Join-Path $Work 'SHA256SUMS.sig') (Join-Path $Work 'SHA256SUMS'))) {
    Die 'Packer SHA256SUMS signature check failed'
  }
  $expected = (Get-Content (Join-Path $Work 'SHA256SUMS') | Where-Object { $_ -match " $([regex]::Escape($zip))$" }) -split '\s+' | Select-Object -First 1
  $actual = (Get-FileHash (Join-Path $Work $zip) -Algorithm SHA256).Hash.ToLower()
  if ($expected -ne $actual) { Die 'Packer checksum mismatch' }
  New-Item -ItemType Directory -Force $Tools | Out-Null
  Expand-Archive (Join-Path $Work $zip) -DestinationPath $Tools -Force
  $exe = if ($IsWindows) { Join-Path $Tools 'packer.exe' } else { Join-Path $Tools 'packer' }
  Log ((& $exe version | Select-Object -First 1) + " ($exe)")
  return $exe
}

# A distro that has a definition but no build path yet stops here, before anything starts.
function Assert-Distro {
  if (-not $Def.supported) { Die "$($Def.label) (distro = ""$Distro"") is not built yet; see README, ""Distros"". Pick another distro in the image setup." }
}

# Newest base image of the distro, its checksum signed by the distro's key (distros/<distro>.json).
function Resolve-Base {
  $b = $Def.base
  $dir = if ($b.dir_url_env -and [Environment]::GetEnvironmentVariable($b.dir_url_env)) { [Environment]::GetEnvironmentVariable($b.dir_url_env) } else { $b.dir_url }
  Set-Step "finding the newest $($Def.label) base image at $dir"
  $listing = (Invoke-WebRequest "$dir/").Content
  $minorOf = { param($n) [regex]::Match($n, $b.minor_regex).Value }
  $name = [regex]::Matches($listing, "$($b.file_regex)(?="")") | ForEach-Object Value | Sort-Object -Unique |
    Sort-Object { [version](& $minorOf $_) }, { $_ } | Select-Object -Last 1
  if (-not $name) { Die "no image matching $($b.file_regex) at $dir" }
  $sumName = $b.checksum_file.Replace('{file}', $name); $sigName = $b.signature_file.Replace('{file}', $name)
  Set-Step "downloading and verifying the signed checksum for $name"
  $sumFile = Join-Path $Work 'CHECKSUM'; $ascFile = Join-Path $Work 'CHECKSUM.asc'
  $key = Join-Path $Root $b.key
  $ok = $false
  foreach ($attempt in 1, 2) {
    Invoke-WebRequest "$dir/$sumName" -OutFile $sumFile
    Invoke-WebRequest "$dir/$sigName" -OutFile $ascFile
    $problems = @()
    foreach ($f in $sumFile, $ascFile) {
      $len = (Get-Item $f).Length
      if ($len -eq 0) { $problems += "$(Split-Path $f -Leaf) is empty" }
      elseif ((Get-Content $f -TotalCount 1) -match '(?i)<html|<!doctype') { $problems += "$(Split-Path $f -Leaf) is an HTML page, not the expected file" }
    }
    if (-not (Test-Path $key) -or (Get-Item $key).Length -eq 0) { $problems += "key file missing or empty: $key" }
    if ($problems) { $script:GpgDetail = $problems }
    elseif (Test-GpgSignature $key $b.fingerprint $ascFile $sumFile) { $ok = $true; break }
    if ($attempt -eq 1) { Write-Host "    signature check failed, downloading again" -ForegroundColor Yellow }
  }
  if (-not $ok) {
    New-Item -ItemType Directory -Force $Out | Out-Null
    $dbg = Join-Path $Out 'checksum-failure'
    New-Item -ItemType Directory -Force $dbg | Out-Null
    Copy-Item $sumFile, $ascFile -Destination $dbg -Force
    Set-Content (Join-Path $dbg 'gpg.txt') $script:GpgDetail
    $script:GpgDetail | ForEach-Object { Write-Host "    $_" -ForegroundColor Red }
    Die "$sumName did not verify against the $($Def.label) key ($($b.key)). Source: $dir/$sumName and $sigName. Files and gpg output saved in $dbg"
  }
  $n = [regex]::Escape($name)
  $re = switch ($b.checksum_format) {
    'bsd' { "^SHA256 \($n\) = ([0-9a-f]{64})$" }
    'gnu' { "^([0-9a-f]{64}) [ *]$n$" }
    default { Die "distros/$Distro.json: checksum_format must be bsd or gnu" }
  }
  $m = Get-Content $sumFile | ForEach-Object { [regex]::Match($_, $re) } | Where-Object Success | Select-Object -First 1
  if (-not $m) { Die "no SHA256 for $name in $sumName" }
  $sha = $m.Groups[1].Value
  $minor = & $minorOf $name
  if (-not $minor) { Die "no release matching $($b.minor_regex) in $name" }
  Log "base $name (sha256 $sha, signature OK)"
  return @{ Name = $name; Url = "$dir/$name"; Sha = $sha; Minor = $minor }
}

function New-BuildKey {
  Set-Step "generating a throwaway SSH build key in $(Join-Path $Out '.keys')"
  $dir = Join-Path $Out '.keys'
  New-Item -ItemType Directory -Force $dir | Out-Null
  $key = Join-Path $dir 'build_ed25519'
  Remove-Item "$key*" -Force -ErrorAction SilentlyContinue
  # PowerShell 7.3+ passes the empty passphrase through as a real empty argument.
  Invoke-Native 'ssh-keygen' @('-q', '-t', 'ed25519', '-N', '', '-C', 'rocky-packer-build', '-f', $key)
  return @('-var', "ssh_private_key_file=$key", '-var', "ssh_public_key=$((Get-Content "$key.pub" -Raw).Trim())")
}

# enable_hooks with no hooks/*.sh fails inside the builder VM minutes in (50-hooks.sh), so
# stop before anything starts. hooks/ ships only *.example files.
function Assert-Hooks {
  if ("$(Get-IcVarValue $VarFile 'enable_hooks')" -ne 'true') { return }
  if (-not (Get-ChildItem (Join-Path $Root 'hooks') -Filter '*.sh' -File -ErrorAction SilentlyContinue)) {
    Die 'enable_hooks = true but hooks/ has no *.sh files (only examples). Copy one, e.g. Copy-Item hooks/10-site-ca.sh.example hooks/10-site-ca.sh, or set enable_hooks = false'
  }
}

function Write-PluginVersion {
  $p = (& $Packer plugins installed 2>$null) | Where-Object { $_ -match 'nutanix' } | ForEach-Object { Split-Path "$_" -Leaf }
  Log "Nutanix plugin: $(if ($p) { $p -join ', ' } else { 'not found' })"
}

# Stream for -VerifyOnly, where there is no fresh manifest: -Stream, else image_stream from the
# var file, else the distro's default (distros/<distro>.json), as packer/build does.
function Get-DefaultStream {
  if ($Stream) { return $Stream }
  $level = $env:CIS_LEVEL
  if (-not $level) { $level = Get-IcVarValue $VarFile 'cis_level' }
  $s = Get-IcVarValue $VarFile 'image_stream'
  if (-not $s) { $s = $Def.stream }
  $s.Replace('{level}', $(if ($level) { $level } else { '1' }))
}

# For messages a person copies: one quoted, comma-separated -VarFile. PowerShell refuses the
# parameter given twice, and paths may hold spaces.
function Get-VarFileHint {
  $f = @($VarFile | Where-Object { $_ })
  if ($f) { "-VarFile ""$($f -join ',')"" " } else { '' }
}

function Get-VarFileArgs { @($VarFile | Where-Object { $_ } | ForEach-Object { "-var-file=$((Resolve-Path $_).Path)" }) }

# Readiness of this Prism Central (README, "Ready to build"): checked once, then remembered in
# $Out/.ready/<hash>.json (shared with build.sh and the UI). Changing the endpoint, cluster,
# subnet or credentials checks again; so does -Check, and any failed run after the check.
function Assert-Ready([string]$ForStream, [switch]$Force) {
  $hash = Get-IcReadyHash -VarFile $VarFile
  $mark = Get-IcReadyMark $Out $hash
  if (-not $Force -and $mark) {
    if (@($mark.streams) -contains $ForStream) { Log "Prism Central ready (checked $($mark.checked); ./build.ps1 -Check to check again)" }
    else {
      Set-Step "creating the categories for stream $ForStream"
      Initialize-IcStream -Conn (New-IcConnection -VarFile $VarFile) -Stream $ForStream
      Save-IcReadyMark $Out $hash (@($mark.streams) + $ForStream) $mark.results $mark.prism
    }
    $script:ReadyHash = $hash
    return
  }
  Set-Step 'checking Prism Central is ready to build on'
  Remove-IcReadyMark $Out $hash
  $r = Test-IcReady -VarFile $VarFile -Streams $ForStream
  $r.Results | ForEach-Object { Write-Host ('  {0,-5}  {1,-12}  {2}' -f $_.status, $_.name, $_.detail) -ForegroundColor $(if ($_.status -eq 'fail') { 'Red' } else { 'Gray' }) }
  if (-not $r.Ready) {
    $vf = (Get-VarFileHint)
    Die "Prism Central is not ready to build on: fix the fail lines above, then run again (./build.ps1 ${vf}-Check checks without building)"
  }
  Save-IcReadyMark $Out $hash @($ForStream) $r.Results (Get-IcVarValue $VarFile 'nutanix_endpoint')
  $script:ReadyHash = $hash
  Log "Prism Central ready; remembered in $(Join-Path $Out ".ready/$hash.json")"
}

# The key-to-password mapping below must not leak into the caller's shell, or the next run
# sees both variables set. Restored in finally.
$SavedUser = $env:NUTANIX_USERNAME; $SavedPass = $env:NUTANIX_PASSWORD
Import-Module (Join-Path $Root 'tools/ImageChannel.psm1') -Force
$script:ReadyHash = $null
$script:BuiltImage = $null; $script:Verifying = $false; $script:Promoted = ''; $imageStream = ''
$script:VerifyState = 'not run'; $script:Deleted = ''; $script:RunDir = $null; $imageName = ''
$script:Started = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$Work = Join-Path ([IO.Path]::GetTempPath()) ("rocky-packer-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $Work | Out-Null
try {
  Need 'ssh-keygen'
  # The distro to build (README, "Distros"): distros/<distro>.json says where its base image comes
  # from, which key signs it, its repo files and its SCAP content.
  $Distro = Get-IcVarValue $VarFile 'distro'
  if (-not $Distro) { $Distro = 'rocky10' }
  $defFile = Join-Path $Root "distros/$Distro.json"
  if ($Distro -cnotmatch '^[a-z][a-z0-9]*$' -or -not (Test-Path -LiteralPath $defFile)) {
    $have = (Get-ChildItem (Join-Path $Root 'distros') -Filter '*.json' | ForEach-Object BaseName | Sort-Object -Culture '') -join ' '
    Die "distro = ""$Distro"" in the var file, but there is no distros/$Distro.json (have: $have)"
  }
  $Def = Get-Content -LiteralPath $defFile -Raw | ConvertFrom-Json -AsHashtable

  # Service accounts authenticate with an API key. The Nutanix plugin takes it as the
  # password with the fixed username X-ntnx-api-key.
  if ($env:NUTANIX_API_KEY) {
    if ($env:NUTANIX_PASSWORD) { Die 'set NUTANIX_API_KEY or NUTANIX_PASSWORD, not both' }
    $env:NUTANIX_USERNAME = 'X-ntnx-api-key'
    $env:NUTANIX_PASSWORD = $env:NUTANIX_API_KEY
  }
  if ($Rollback) {
    Set-Step "rolling back $Rollback"
    $null = Invoke-IcRollback -Conn (New-IcConnection -VarFile $VarFile) -Stream $Rollback
    return
  }
  if ($Check) {
    New-Item -ItemType Directory -Force $Out | Out-Null
    Assert-Ready (Get-DefaultStream) -Force
    return
  }
  # History for people and the local UI: output/runs/<id>/ keeps build.log (everything this run
  # printed), run.txt (one key=value per line) and copies of build-info and verify results.
  if (-not $Lint) {
    if (-not $RunId) { $RunId = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') }
    if ($RunId -notmatch '^[A-Za-z0-9._-]+$') { Die "-RunId may only use letters, digits, '.', '_' and '-'" }
    $script:RunDir = Join-Path $Out "runs/$RunId"
    New-Item -ItemType Directory -Force $script:RunDir | Out-Null
    $null = Start-Transcript -LiteralPath (Join-Path $script:RunDir 'build.log') -Append -UseMinimalHeader
    Log "run $RunId, history in $script:RunDir"
  }
  if (-not $Lint -and -not $VerifyOnly) { Assert-Distro; Assert-Hooks }
  if (-not $Lint) { New-Item -ItemType Directory -Force $Out | Out-Null; Assert-Ready (Get-DefaultStream) }
  $Gpg = Find-Gpg
  Log "gpg: $Gpg"
  New-Item -ItemType Directory -Force $Out | Out-Null
  $Packer = Get-Packer
  Assert-PluginConstraint
  Assert-LfLineEndings
  $keyArgs = New-BuildKey

  if ($Lint) {
    # Placeholder values only; nothing here talks to Prism Central.
    foreach ($n in 'NUTANIX_ENDPOINT', 'NUTANIX_USERNAME', 'NUTANIX_PASSWORD') {
      if (-not [Environment]::GetEnvironmentVariable($n)) { [Environment]::SetEnvironmentVariable($n, 'lint.example.invalid') }
    }
    $common = $keyArgs + @('-var', 'cluster_name=lint', '-var', 'subnet_name=lint')
    $baseVars = @('-var', 'base_image_url=https://example.invalid/base.qcow2', '-var', "base_image_sha256=$('0' * 64)", '-var', 'os_minor=10.0')
    Set-Step 'lint: distro definitions (distros/*.json)'
    foreach ($f in Get-ChildItem (Join-Path $Root 'distros') -Filter '*.json') {
      $d = Get-Content $f -Raw | ConvertFrom-Json -AsHashtable
      if ($d.id -cne $f.BaseName -or -not $d.label -or $d.family -notin 'el', 'ubuntu' -or $d.method -notin 'cloud', 'iso' -or $d.supported -isnot [bool]) {
        Die "distros/$($f.Name): needs id ($($f.BaseName)), label, family (el or ubuntu), method (cloud or iso) and supported"
      }
      # Field completeness and key fingerprints are checked by build.sh --lint (CI).
    }
    Invoke-Native $Packer @('fmt', '-check', '-recursive', '-diff', (Join-Path $Root 'packer')) 'lint: packer fmt'
    Invoke-Native $Packer @('init', (Join-Path $Root 'packer/build')) 'lint: packer init'
    Invoke-Native $Packer (@('validate') + $common + $baseVars + @((Join-Path $Root 'packer/build'))) 'lint: validate build template (CIS level 1)'
    Invoke-Native $Packer (@('validate') + $common + $baseVars + @('-var', 'cis_level=2', (Join-Path $Root 'packer/build'))) 'lint: validate build template (CIS level 2)'
    Invoke-Native $Packer (@('validate') + $common + @('-var', 'image_name=lint', (Join-Path $Root 'packer/verify'))) 'lint: validate verify template'
    if ((Get-FileHash (Join-Path $Root 'packer/build/connection.pkr.hcl')).Hash -ne (Get-FileHash (Join-Path $Root 'packer/verify/connection.pkr.hcl')).Hash) {
      Die 'packer/build/connection.pkr.hcl and packer/verify/connection.pkr.hcl differ'
    }
    Log 'lint passed (shellcheck runs in build.sh --lint and CI)'
    return
  }

  if ($VerifyOnly) {
    $imageName = $VerifyOnly; $base = $null; $imageStream = Get-DefaultStream
  } else {
    $base = Resolve-Base
    $now = (Get-Date).ToUniversalTime()
    $date = $now.ToString('yyyyMMdd')
    $time = $now.ToString('HHmm')
    Invoke-Native $Packer @('init', '-upgrade', (Join-Path $Root 'packer/build')) 'installing Packer plugins for the build template'
    Write-PluginVersion
    Remove-Item (Join-Path $Out 'build') -Recurse -Force -ErrorAction SilentlyContinue
    Invoke-Native $Packer (@('build', '-timestamp-ui') + (Get-VarFileArgs) + $keyArgs + @(
        '-var', "output_dir=$Out", '-var', "base_image_url=$($base.Url)", '-var', "base_image_sha256=$($base.Sha)",
        '-var', "distro=$Distro", '-var', "os_minor=$($base.Minor)", '-var', "image_date=$date", '-var', "image_time=$time", (Join-Path $Root 'packer/build'))) 'building the image (create builder VM, provision, CIS hardening, publish to Prism image service)'
    Set-Step 'reading packer-manifest.json'
    $manifest = Get-Content (Join-Path $Out 'packer-manifest.json') -Raw | ConvertFrom-Json
    $imageName = $manifest.builds[-1].custom_data.image_name
    if (-not $imageName) { Die 'image name not found in packer-manifest.json' }
    $script:BuiltImage = $imageName
    $imageStream = $manifest.builds[-1].custom_data.image_stream
    if (-not $imageStream) { Die 'image_stream not found in packer-manifest.json' }
    Log "published $imageName (stream $imageStream)"
  }

  if (-not $SkipVerify) {
    $script:Verifying = $true
    Remove-Item (Join-Path $Out 'verify') -Recurse -Force -ErrorAction SilentlyContinue
    Invoke-Native $Packer @('init', '-upgrade', (Join-Path $Root 'packer/verify')) 'installing Packer plugins for the verify template'
    Write-PluginVersion
    Invoke-Native $Packer (@('build', '-timestamp-ui') + (Get-VarFileArgs) + $keyArgs + @(
        '-var', "output_dir=$Out", '-var', "image_name=$imageName", (Join-Path $Root 'packer/verify'))) 'verifying the image (boot two clones from the published image and run checks)'
    Set-Step "reading verify results from $Out\verify"
    foreach ($c in 'clone_a', 'clone_b') {
      $r = Join-Path $Out "verify/$c/result"
      if (-not (Test-Path $r)) { Die "no verify result for $c at $r (download missing or in another folder)" }
      if ((Get-Content $r -Raw).Trim() -ne 'PASS') { Die "verify failed on $c, see $Out/verify/$c/checks.txt" }
    }
    $a = (Get-Content (Join-Path $Out 'verify/clone_a/machine-id') -Raw).Trim()
    $b = (Get-Content (Join-Path $Out 'verify/clone_b/machine-id') -Raw).Trim()
    if (-not $a -or $a -eq $b) { Die "clones share machine-id '$a'; generalize did not work" }
    $ka = (Get-Content (Join-Path $Out 'verify/clone_a/hostkey') -Raw).Trim()
    $kb = (Get-Content (Join-Path $Out 'verify/clone_b/hostkey') -Raw).Trim()
    if ($ka -eq $kb) { Die 'clones share an SSH host key' }
    $script:Verifying = $false; $script:VerifyState = 'passed'
    Log 'verify passed: both clones PASS, machine-ids and host keys differ'
    if ($NoPromote) { $script:Promoted = 'no (-NoPromote)'; Log "not promoting $imageName (-NoPromote)" }
    else {
      Set-Step "promoting $imageName to $imageStream-latest (Prism categories)"
      try { Invoke-IcPromote -Conn (New-IcConnection -VarFile $VarFile) -Stream $imageStream -Name $imageName }
      catch {
        $script:Promoted = 'failed'
        $vf = (Get-VarFileHint)
        Die "verify passed but promotion failed: $($_.Exception.Message). $imageName stays in Prism. Retry with: ./tools/ImageChannel.ps1 ${vf}promote $imageStream $imageName"
      }
      $script:Promoted = 'yes'
    }
  }
  else { $script:Promoted = 'no (verify skipped)'; $script:VerifyState = 'skipped' }

  Set-Step 'writing build-info.txt and SHA256SUMS'
  $info = @("image_name=$imageName", "packer=$(& $Packer version | Select-Object -First 1)")
  $info += (& $Packer plugins installed) | ForEach-Object { "plugin=$_" }
  if ($base) { $info += "base_image=$($base.Name)", "base_image_sha256=$($base.Sha)" }
  $info += "verify=$(if ($SkipVerify) { 'skipped' } else { 'passed' })"
  $info += "image_stream=$imageStream", "promoted=$script:Promoted"
  Set-Content (Join-Path $Out 'build-info.txt') $info
  $sums = Get-ChildItem $Out -Recurse -File | Where-Object { $_.FullName -notmatch '[\\/](\.keys|runs)[\\/]' -and $_.Name -ne 'SHA256SUMS' } |
    Sort-Object FullName | ForEach-Object {
      "$((Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLower())  ./$([IO.Path]::GetRelativePath($Out, $_.FullName) -replace '\\', '/')"
    }
  Set-Content (Join-Path $Out 'SHA256SUMS') $sums
  Log "artifacts in $Out (build-info.txt, build/, verify/, SHA256SUMS)"
}
catch {
  if (-not $script:Reported) {
    $e = $_
    Write-Host ''
    Write-Host "ERROR: $($e.Exception.Message -replace '^ERROR: ')" -ForegroundColor Red
    Write-Host "  while: $script:Step" -ForegroundColor Red
    Write-Host "  at: $($e.InvocationInfo.ScriptName):$($e.InvocationInfo.ScriptLineNumber): $($e.InvocationInfo.Line.Trim())" -ForegroundColor Red
  }
  $script:Failed = $true
}
finally {
  # A build that published an image and then failed verify (or was stopped during it) deletes
  # that image, so only verified images stay in Prism. -KeepFailed keeps it for debugging.
  if ($script:Verifying -and $script:BuiltImage) {
    $script:VerifyState = 'failed'
    if ($KeepFailed) { $script:Deleted = 'no (-KeepFailed)'; Log "kept $script:BuiltImage, which did not pass verify (-KeepFailed)" }
    else {
      try { Remove-IcImage -Conn (New-IcConnection -VarFile $VarFile) -Name $script:BuiltImage; $script:Deleted = 'yes'; Log "deleted $script:BuiltImage, which did not pass verify" }
      catch { $script:Deleted = 'failed'; Log "could not delete $($script:BuiltImage): $($_.Exception.Message). Remove it in Prism (Images) or with: ./tools/ImageChannel.ps1 delete $script:BuiltImage" }
    }
  }
  # A failed run checks again next time: something about Prism may have changed.
  $runOk = -not $script:Failed -and $script:VerifyState -ne 'failed' -and $script:Promoted -ne 'failed'
  if (-not $runOk -and $script:ReadyHash) { Remove-IcReadyMark $Out $script:ReadyHash }
  if ($script:RunDir) {
    $ok = -not $script:Failed -and $script:VerifyState -ne 'failed' -and $script:Promoted -ne 'failed'
    $prism = Get-IcVarValue $VarFile 'nutanix_endpoint'
    $rec = @("run_id=$RunId", "started=$script:Started", "finished=$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))",
      "result=$(if ($ok) { 'passed' } else { 'failed' })")
    if (-not $ok) { $rec += "failed_step=$script:Step" }
    $rec += "mode=$(if ($VerifyOnly) { 'verify-only' } else { 'build' })", "prism=$(if ($prism) { $prism } else { $env:NUTANIX_ENDPOINT })",
      "cis_level=$env:CIS_LEVEL", "image_name=$imageName", "image_stream=$imageStream", "verify=$script:VerifyState", "promoted=$script:Promoted"
    if ($script:Deleted) { $rec += "deleted=$script:Deleted" }
    Set-Content (Join-Path $script:RunDir 'run.txt') $rec
    if ($ok -and (Test-Path (Join-Path $Out 'build-info.txt'))) { Copy-Item (Join-Path $Out 'build-info.txt') $script:RunDir }
    if ($script:VerifyState -in 'passed', 'failed') {
      foreach ($c in 'clone_a', 'clone_b') {
        $src = Join-Path $Out "verify/$c"
        if (Test-Path (Join-Path $src 'checks.txt')) {
          $dst = New-Item -ItemType Directory -Force (Join-Path $script:RunDir "verify/$c")
          Copy-Item (Join-Path $src 'checks.txt'), (Join-Path $src 'result') $dst -ErrorAction SilentlyContinue
        }
      }
    }
    try { $null = Stop-Transcript } catch { }
  }
  $env:NUTANIX_USERNAME = $SavedUser; $env:NUTANIX_PASSWORD = $SavedPass
  Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $Out '.keys') -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:Failed) { exit 1 }
