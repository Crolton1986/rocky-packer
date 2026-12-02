<#
.SYNOPSIS
  Build, publish and verify the Rocky Linux 10 CIS image on Nutanix AHV (Windows wrapper).

.DESCRIPTION
  Same steps as build.sh: get the latest Packer (signature checked), resolve the newest
  Rocky 10 GenericCloud-LVM image and verify its signed CHECKSUM, build, then boot two
  clones and check them.

  Needs PowerShell 7.3+, Git for Windows (its bundled gpg.exe checks signatures) and
  ssh-keygen.exe (Windows OpenSSH client).
  Credentials come from the environment: NUTANIX_API_KEY (service account) or
  NUTANIX_USERNAME and NUTANIX_PASSWORD. The Prism Central address goes in the var file
  (nutanix_endpoint) or NUTANIX_ENDPOINT.

.EXAMPLE
  ./build.ps1 -VarFile .\site.pkrvars.hcl
.EXAMPLE
  ./build.ps1 -Lint    # fmt and validate only, no Nutanix access needed
#>
#Requires -Version 7.3
[CmdletBinding()]
param(
  [string]$VarFile,
  [switch]$SkipVerify,
  [switch]$Lint,
  [string]$VerifyOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Root = $PSScriptRoot
$Out = if ($env:OUTPUT_DIR) { $env:OUTPUT_DIR } else { Join-Path $Root 'output' }
$Tools = Join-Path $Root '.tools'
$ImageDirUrl = if ($env:ROCKY_IMAGE_DIR_URL) { $env:ROCKY_IMAGE_DIR_URL } else { 'https://dl.rockylinux.org/pub/rocky/10/images/x86_64' }
$RockyFpr = 'FC226859C0860BF0DDB95B085B106C736FEDFC85'
$HashicorpFpr = 'C874011F0AB405110D02105534365D9472D7468F'

function Log([string]$m) { Write-Host "==> $m" }
function Die([string]$m) { throw "ERROR: $m" }
function Need([string]$c) { if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { Die "$c is required on PATH" } }

# Run a native command and stop on a non-zero exit code.
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
  & $Exe @Arguments
  if ($LASTEXITCODE -ne 0) { Die "$Exe exited with $LASTEXITCODE" }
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
  $out = & $Gpg --homedir $home_ --batch --no-autostart --status-fd 1 --verify $Sig $Data 2>&1
  if ($LASTEXITCODE -ne 0) { Write-Warning "gpg --import said:`n$($imp -join "`n")`ngpg --verify failed ($LASTEXITCODE):`n$($out -join "`n")"; return $false }
  $valid = $out | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\[GNUPG:\] VALIDSIG ' } | ForEach-Object { ($_ -split ' ')[-1] }
  if ($valid -notcontains $Fpr) { Write-Warning "no VALIDSIG for $Fpr. gpg said:`n$($out -join "`n")" }
  return ($valid -contains $Fpr)
}

function Get-Packer {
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
  Log "downloading Packer $latest"
  Invoke-WebRequest "$base/$zip" -OutFile (Join-Path $Work $zip)
  Invoke-WebRequest "$base/packer_${latest}_SHA256SUMS" -OutFile (Join-Path $Work 'SHA256SUMS')
  Invoke-WebRequest "$base/packer_${latest}_SHA256SUMS.sig" -OutFile (Join-Path $Work 'SHA256SUMS.sig')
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

function Resolve-Base {
  $listing = (Invoke-WebRequest "$ImageDirUrl/").Content
  $name = [regex]::Matches($listing, 'Rocky-10-GenericCloud-LVM-10\.\d+-\d{8}\.\d+\.x86_64\.qcow2(?=")') |
    ForEach-Object Value | Sort-Object -Unique |
    Sort-Object { [int]([regex]::Match($_, '-10\.(\d+)-').Groups[1].Value) }, { [regex]::Match($_, '-(\d{8}\.\d+)\.').Groups[1].Value } |
    Select-Object -Last 1
  if (-not $name) { Die "no GenericCloud-LVM image found at $ImageDirUrl" }
  $sumFile = Join-Path $Work 'CHECKSUM'; $ascFile = Join-Path $Work 'CHECKSUM.asc'
  Invoke-WebRequest "$ImageDirUrl/$name.CHECKSUM" -OutFile $sumFile
  Invoke-WebRequest "$ImageDirUrl/$name.CHECKSUM.asc" -OutFile $ascFile
  if (-not (Test-GpgSignature (Join-Path $Root 'keys/RPM-GPG-KEY-Rocky-10') $RockyFpr $ascFile $sumFile)) {
    Die "CHECKSUM signature for $name did not verify against the Rocky 10 key"
  }
  $line = Get-Content $sumFile | Where-Object { $_ -match "^SHA256 \($([regex]::Escape($name))\) = ([0-9a-f]{64})$" } | Select-Object -First 1
  if (-not $line) { Die "no SHA256 for $name in CHECKSUM" }
  $sha = ($line -split ' = ')[1]
  $minor = [regex]::Match($name, '-(10\.\d+)-').Groups[1].Value
  Log "base $name (sha256 $sha, signature OK)"
  return @{ Name = $name; Url = "$ImageDirUrl/$name"; Sha = $sha; Minor = $minor }
}

function New-BuildKey {
  $dir = Join-Path $Out '.keys'
  New-Item -ItemType Directory -Force $dir | Out-Null
  $key = Join-Path $dir 'build_ed25519'
  Remove-Item "$key*" -Force -ErrorAction SilentlyContinue
  # PowerShell 7.3+ passes the empty passphrase through as a real empty argument.
  Invoke-Native 'ssh-keygen' @('-q', '-t', 'ed25519', '-N', '', '-C', 'rocky-packer-build', '-f', $key)
  return @('-var', "ssh_private_key_file=$key", '-var', "ssh_public_key=$((Get-Content "$key.pub" -Raw).Trim())")
}

function Get-VarFileArgs { if ($VarFile) { @("-var-file=$((Resolve-Path $VarFile).Path)") } else { @() } }

$SavedUser = $env:NUTANIX_USERNAME; $SavedPass = $env:NUTANIX_PASSWORD   # restored in finally
$Work = Join-Path ([IO.Path]::GetTempPath()) ("rocky-packer-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $Work | Out-Null
try {
  Need 'ssh-keygen'
  # Service accounts authenticate with an API key. The Nutanix plugin takes it as the
  # password with the fixed username X-ntnx-api-key.
  if ($env:NUTANIX_API_KEY) {
    if ($env:NUTANIX_PASSWORD) { Die 'set NUTANIX_API_KEY or NUTANIX_PASSWORD, not both' }
    $env:NUTANIX_USERNAME = 'X-ntnx-api-key'
    $env:NUTANIX_PASSWORD = $env:NUTANIX_API_KEY
  }
  $Gpg = Find-Gpg
  Log "gpg: $Gpg"
  New-Item -ItemType Directory -Force $Out | Out-Null
  $Packer = Get-Packer
  $keyArgs = New-BuildKey

  if ($Lint) {
    # Placeholder values only; nothing here talks to Prism Central.
    foreach ($n in 'NUTANIX_ENDPOINT', 'NUTANIX_USERNAME', 'NUTANIX_PASSWORD') {
      if (-not [Environment]::GetEnvironmentVariable($n)) { [Environment]::SetEnvironmentVariable($n, 'lint.example.invalid') }
    }
    $common = $keyArgs + @('-var', 'cluster_name=lint', '-var', 'subnet_name=lint')
    $baseVars = @('-var', 'base_image_url=https://example.invalid/base.qcow2', '-var', "base_image_sha256=$('0' * 64)", '-var', 'rocky_minor=10.0')
    Invoke-Native $Packer @('fmt', '-check', '-recursive', '-diff', (Join-Path $Root 'packer'))
    Invoke-Native $Packer @('init', (Join-Path $Root 'packer/build'))
    Invoke-Native $Packer (@('validate') + $common + $baseVars + @((Join-Path $Root 'packer/build')))
    Invoke-Native $Packer (@('validate') + $common + $baseVars + @('-var', 'cis_level=2', (Join-Path $Root 'packer/build')))
    Invoke-Native $Packer (@('validate') + $common + @('-var', 'image_name=lint', (Join-Path $Root 'packer/verify')))
    if ((Get-FileHash (Join-Path $Root 'packer/build/connection.pkr.hcl')).Hash -ne (Get-FileHash (Join-Path $Root 'packer/verify/connection.pkr.hcl')).Hash) {
      Die 'packer/build/connection.pkr.hcl and packer/verify/connection.pkr.hcl differ'
    }
    Log 'lint passed (shellcheck runs in build.sh --lint and CI)'
    return
  }

  if ($VerifyOnly) {
    $imageName = $VerifyOnly; $base = $null
  } else {
    $base = Resolve-Base
    $now = (Get-Date).ToUniversalTime()
    $date = $now.ToString('yyyyMMdd')
    $time = $now.ToString('HHmm')
    Invoke-Native $Packer @('init', '-upgrade', (Join-Path $Root 'packer/build'))
    Invoke-Native $Packer (@('build', '-timestamp-ui') + (Get-VarFileArgs) + $keyArgs + @(
        '-var', "output_dir=$Out", '-var', "base_image_url=$($base.Url)", '-var', "base_image_sha256=$($base.Sha)",
        '-var', "rocky_minor=$($base.Minor)", '-var', "image_date=$date", '-var', "image_time=$time", (Join-Path $Root 'packer/build')))
    $manifest = Get-Content (Join-Path $Out 'packer-manifest.json') -Raw | ConvertFrom-Json
    $imageName = $manifest.builds[-1].custom_data.image_name
    if (-not $imageName) { Die 'image name not found in packer-manifest.json' }
    Log "published $imageName"
  }

  if (-not $SkipVerify) {
    Remove-Item (Join-Path $Out 'verify') -Recurse -Force -ErrorAction SilentlyContinue
    Invoke-Native $Packer @('init', '-upgrade', (Join-Path $Root 'packer/verify'))
    Invoke-Native $Packer (@('build', '-timestamp-ui') + (Get-VarFileArgs) + $keyArgs + @(
        '-var', "output_dir=$Out", '-var', "image_name=$imageName", (Join-Path $Root 'packer/verify')))
    foreach ($c in 'clone_a', 'clone_b') {
      $r = Join-Path $Out "verify/$c/result"
      if (-not (Test-Path $r) -or (Get-Content $r -Raw).Trim() -ne 'PASS') { Die "verify failed on $c, see $Out/verify/$c/checks.txt" }
    }
    $a = (Get-Content (Join-Path $Out 'verify/clone_a/machine-id') -Raw).Trim()
    $b = (Get-Content (Join-Path $Out 'verify/clone_b/machine-id') -Raw).Trim()
    if (-not $a -or $a -eq $b) { Die "clones share machine-id '$a'; generalize did not work" }
    $ka = (Get-Content (Join-Path $Out 'verify/clone_a/hostkey') -Raw).Trim()
    $kb = (Get-Content (Join-Path $Out 'verify/clone_b/hostkey') -Raw).Trim()
    if ($ka -eq $kb) { Die 'clones share an SSH host key' }
    Log 'verify passed: both clones PASS, machine-ids and host keys differ'
  }

  $info = @("image_name=$imageName", "packer=$(& $Packer version | Select-Object -First 1)")
  $info += (& $Packer plugins installed) | ForEach-Object { "plugin=$_" }
  if ($base) { $info += "base_image=$($base.Name)", "base_image_sha256=$($base.Sha)" }
  $info += "verify=$(if ($SkipVerify) { 'skipped' } else { 'passed' })"
  Set-Content (Join-Path $Out 'build-info.txt') $info
  $sums = Get-ChildItem $Out -Recurse -File | Where-Object { $_.FullName -notmatch '[\\/]\.keys[\\/]' -and $_.Name -ne 'SHA256SUMS' } |
    Sort-Object FullName | ForEach-Object {
      "$((Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLower())  ./$([IO.Path]::GetRelativePath($Out, $_.FullName) -replace '\\', '/')"
    }
  Set-Content (Join-Path $Out 'SHA256SUMS') $sums
  Log "artifacts in $Out (build-info.txt, build/, verify/, SHA256SUMS)"
}
finally {
  $env:NUTANIX_USERNAME = $SavedUser; $env:NUTANIX_PASSWORD = $SavedPass
  Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $Out '.keys') -Recurse -Force -ErrorAction SilentlyContinue
}
