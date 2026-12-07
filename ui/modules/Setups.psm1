#Requires -Version 7.4
# Image setups for the local web UI: what an image is (stream, CIS level, sizes, disk layout),
# with no site data, so one setup builds on any environment. Each is a Packer var file,
# ui/data/setups/<name>.pkrvars.hcl, passed after the environment's file. Setups can be
# exported as a zip, imported from one, and sent to (or pulled from) a git repository of the
# user's choice: only the setup files go there, never this project or any site data.
Set-StrictMode -Version Latest

$script:DataDir = $env:IMAGEUI_DATA
$script:NameRe = '^[a-z0-9][a-z0-9-]{0,39}$'
$script:BootTypes = 'legacy', 'uefi', 'secure_boot'
$script:SetupKeys = 'distro', 'repo_mirror_url', 'image_stream', 'cis_level', 'image_name', 'force_deregister', 'cpu', 'memory_mb', 'disk_size_gb',
  'boot_type', 'enable_hooks', 'lv_layout'
# Keys a setup must not carry: site data, credentials, and what the build scripts set.
$script:ForbiddenKeys = 'nutanix_endpoint', 'nutanix_port', 'nutanix_insecure', 'nutanix_username', 'nutanix_password',
  'cluster_name', 'subnet_name', 'ntp_servers', 'ssh_private_key_file', 'ssh_public_key', 'output_dir',
  'base_image_url', 'base_image_sha256', 'os_minor', 'rocky_minor', 'image_date', 'image_time'

# The distros a setup can pick (distros/*.json, README "Distros"). Unsupported ones are listed
# so the form can show them, but a setup can't use them yet.
function Get-UiDistros {
  @(Get-ChildItem (Join-Path $env:IMAGEUI_ROOT 'distros') -Filter '*.json' -File | Sort-Object Name | ForEach-Object {
      $d = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -AsHashtable
      # Indexers, not properties: placeholder files lack most fields and strict mode would throw.
      [ordered]@{ id = $d['id']; label = $d['label']; supported = [bool]$d['supported']; stream = $d['stream']; image_name = $d['image_name']
        mirror_of = if ($d['repo']) { $d['repo']['mirror_of'] } else { $null } }
    })
}

function Initialize-UiSetups([Parameter(Mandatory)][string]$DataDir) { $script:DataDir = $DataDir }
function Get-UiSetupDir {
  $d = Join-Path $script:DataDir 'setups'
  if (-not (Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Force $d }
  $d
}

function New-UiSetupDefaults {
  [ordered]@{ name = ''; description = ''; distro = 'rocky10'; repo_mirror_url = ''; image_stream = 'rocky10-cis-l{level}'; cis_level = 1
    image_name = 'rocky-{minor}-cis-l{level}-{date}-{time}'; force_deregister = $false; cpu = 2; memory_mb = 4096
    disk_size_gb = 40; boot_type = 'uefi'; enable_hooks = $false
    lv_layout = @(
      [ordered]@{ mount = '/home'; size_gb = 2; options = 'nodev,nosuid' },
      [ordered]@{ mount = '/var'; size_gb = 10; options = 'nodev,nosuid' },
      [ordered]@{ mount = '/var/tmp'; size_gb = 3; options = 'nodev,nosuid,noexec' },
      [ordered]@{ mount = '/var/log'; size_gb = 4; options = 'nodev,nosuid,noexec' },
      [ordered]@{ mount = '/var/log/audit'; size_gb = 2; options = 'nodev,nosuid,noexec' }) }
}

# The stream a setup's images get, with {level} filled in (as packer/build does).
function Get-UiSetupStream($Setup) { "$($Setup.image_stream)".Replace('{level}', "$($Setup.cis_level)") }

# Check and normalise a setup from the form (or a parsed file). Same rules as
# packer/build/variables.pkr.hcl, plus: the disk must hold root and every filesystem.
function Assert-UiSetup($In) {
  $g = { param($k) if ($In -is [System.Collections.IDictionary]) { $In[$k] } elseif ($In.PSObject.Properties[$k]) { $In.$k } else { $null } }
  $d = New-UiSetupDefaults
  # Stream and image name default to the chosen distro's, not Rocky 10's.
  $distro = "$(& $g 'distro')".Trim()
  if (-not $distro) { $distro = $d.distro }
  $def = Get-UiDistros | Where-Object { $_.id -ceq $distro }
  if (-not $def) { throw "Distro: one of $((Get-UiDistros).id -join ', ')." }
  if (-not $def.supported) { throw "$($def.label) is not built yet (README, ""Distros""). Pick another distro." }
  $d.distro = $distro; $d.image_stream = $def.stream; $d.image_name = $def.image_name
  $s = [ordered]@{}
  foreach ($k in $d.Keys) { $v = & $g $k; $s[$k] = if ($null -eq $v -or "$v" -eq '') { $d[$k] } else { $v } }
  $s.repo_mirror_url = "$($s.repo_mirror_url)".Trim()
  if ($s.repo_mirror_url -and $s.repo_mirror_url -notmatch '^https?://[^\s"\\]+$') { throw 'Mirror: an http(s) URL, or empty.' }
  if ($null -ne (& $g 'description')) { $s.description = "$(& $g 'description')" }
  $s.name = "$($s.name)".Trim().ToLowerInvariant()
  if ($s.name -notmatch $script:NameRe) { throw 'Setup name: lowercase letters, digits and dashes, up to 40 characters.' }
  $s.description = ("$($s.description)" -replace '[\r\n]+', ' ').Trim()
  if ($s.description.Length -gt 200) { throw 'Description: up to 200 characters.' }
  $s.image_stream = "$($s.image_stream)".Trim()
  $st = $s.image_stream.Replace('{level}', '1')
  if ($st -cnotmatch '^[a-z][a-z0-9]*[0-9]-[a-z0-9]+(-[a-z0-9]+)*$' -or $st.Length -gt 40 -or $s.image_stream -match '-(latest|revoked)$') {
    throw 'Stream: like rocky10-cis-l1 (lowercase OS and major version, then the profile; {level} allowed), at most 40 characters, not ending in -latest or -revoked.'
  }
  if ("$($s.cis_level)" -notin '1', '2') { throw 'CIS level: 1 or 2.' }
  $s.cis_level = [int]$s.cis_level
  $s.image_name = "$($s.image_name)".Trim()
  if ($s.image_name -notmatch '^([A-Za-z0-9._-]|\{(minor|level|date|time)\})+$' -or $s.image_name.Length -gt 80) {
    throw 'Image name: letters, digits, dot, dash, underscore and {minor} {level} {date} {time}, up to 80 characters.'
  }
  $fixed = $s.image_name -notmatch '\{date\}' -or $s.image_name -notmatch '\{time\}'
  foreach ($k in 'force_deregister', 'enable_hooks') { $s[$k] = "$($s[$k])" -in 'true', 'True', '1', 'on' }
  if ($fixed -and -not $s.force_deregister) { throw 'An image name without {date} and {time} repeats every build: add them, or tick "Replace an image with the same name".' }
  $ranges = @{ cpu = 1, 64; memory_mb = 1024, 262144; disk_size_gb = 20, 2048 }
  foreach ($k in $ranges.Keys) {
    if ("$($s[$k])" -notmatch '^\d+$' -or [int]$s[$k] -lt $ranges[$k][0] -or [int]$s[$k] -gt $ranges[$k][1]) {
      throw "$($k -replace '_', ' '): a whole number from $($ranges[$k][0]) to $($ranges[$k][1])."
    }
    $s[$k] = [int]$s[$k]
  }
  if ($s.boot_type -notin $script:BootTypes) { throw "Boot type: $($script:BootTypes -join ', ')." }
  $lv = @(@($s.lv_layout) | Where-Object { $_ } | ForEach-Object {
      $r = $_
      $rg = { param($k) if ($r -is [System.Collections.IDictionary]) { $r[$k] } else { $r.$k } }
      [ordered]@{ mount = "$(& $rg 'mount')".Trim(); size_gb = "$(& $rg 'size_gb')".Trim(); options = "$(& $rg 'options')".Trim() }
    } | Where-Object { $_.mount -or $_.size_gb -or $_.options })
  $seen = @()
  foreach ($r in $lv) {
    if ($r.mount -notmatch '^/[a-z0-9/_.-]*[a-z0-9_.-]$' -or $r.mount -match '//') { throw "Filesystem '$($r.mount)': an absolute path like /var/log." }
    if ($r.mount -in '/', '/boot', '/boot/efi') { throw "Filesystem $($r.mount) is part of the base image; leave it out." }
    if ($r.mount -in $seen) { throw "Filesystem $($r.mount) is listed twice." }
    $parent = @($lv.mount | Where-Object { $r.mount.StartsWith("$_/") })
    foreach ($p in $parent) { if ($p -notin $seen) { throw "Put $p before $($r.mount): parents come first." } }
    if ("$($r.size_gb)" -notmatch '^\d+$' -or [int]$r.size_gb -lt 1) { throw "Size of $($r.mount): a whole number of GB, at least 1." }
    $r.size_gb = [int]$r.size_gb
    if ($r.options -notmatch '^[a-z0-9,=_]*$') { throw "Mount options of $($r.mount): like nodev,nosuid,noexec." }
    $seen += $r.mount
  }
  $s.lv_layout = $lv
  $need = 10; foreach ($r in $lv) { $need += $r.size_gb }
  if ($s.disk_size_gb -lt $need) { throw "Disk size $($s.disk_size_gb) GB is too small: root needs about 10 GB plus $($need - 10) GB of filesystems ($need GB)." }
  $s
}

# --- files -------------------------------------------------------------------------
function ConvertTo-UiSetupHcl($S) {
  $q = { param($v) '"' + "$v" + '"' }   # values are validated: no quotes or backslashes
  $b = { param($v) if ($v) { 'true' } else { 'false' } }
  $lines = @("# Image setup ""$($S.name)"", written by the rocky-packer local UI. No site data.")
  if ($S.description) { $lines += "# description: $($S.description)" }
  $lines += "distro           = $(& $q $S.distro)"
  # Left out when empty, so a mirror in an older environment file still applies.
  if ($S.repo_mirror_url) { $lines += "repo_mirror_url  = $(& $q $S.repo_mirror_url)" }
  $lines += "image_stream     = $(& $q $S.image_stream)", "cis_level        = $($S.cis_level)",
    "image_name       = $(& $q $S.image_name)", "force_deregister = $(& $b $S.force_deregister)",
    "cpu              = $($S.cpu)", "memory_mb        = $($S.memory_mb)", "disk_size_gb     = $($S.disk_size_gb)",
    "boot_type        = $(& $q $S.boot_type)", "enable_hooks     = $(& $b $S.enable_hooks)", 'lv_layout = ['
  foreach ($r in $S.lv_layout) { $lines += "  { mount = $(& $q $r.mount), size_gb = $($r.size_gb), options = $(& $q $r.options) }," }
  $lines += ']'
  ($lines -join "`n") + "`n"
}

# Read a setup file (ours, or one written by hand in the same shape). Refuses site keys.
function ConvertFrom-UiSetupHcl([string]$Text, [string]$Name) {
  $s = [ordered]@{ name = $Name }
  $m = [regex]::Match($Text, '(?m)^#\s*description:\s*(.*)$')
  if ($m.Success) { $s.description = $m.Groups[1].Value.Trim() }
  $lvm = [regex]::Match($Text, '(?ms)^\s*lv_layout\s*=\s*\[(.*?)^\s*\]')
  if ($lvm.Success) {
    $s.lv_layout = @([regex]::Matches($lvm.Groups[1].Value, '\{\s*mount\s*=\s*"([^"]*)"\s*,\s*size_gb\s*=\s*(\d+)\s*,\s*options\s*=\s*"([^"]*)"\s*\}') |
        ForEach-Object { [ordered]@{ mount = $_.Groups[1].Value; size_gb = [int]$_.Groups[2].Value; options = $_.Groups[3].Value } })
    $Text = $Text.Remove($lvm.Index, $lvm.Length)
  }
  foreach ($line in $Text -split "`r?`n") {
    if ($line -match '^\s*(#|//|$)') { continue }
    if ($line -notmatch '^\s*([a-z_][a-z0-9_]*)\s*=\s*(.*?)\s*$') { throw "Setup $Name has a line this app can't read: $line" }
    $k = $Matches[1]; $v = $Matches[2]
    if ($k -in $script:ForbiddenKeys) { throw "Setup $Name sets $k. Setups hold no site data or build values; $k belongs to the environment or is set by the build." }
    if ($k -notin $script:SetupKeys) { throw "Setup $Name sets $k, which isn't an image setting this app knows." }
    $s[$k] = if ($v -match '^"(.*)"$') { $Matches[1] } else { $v }
  }
  Assert-UiSetup $s
}

function Get-UiSetupFile([string]$Name) {
  if ($Name -notmatch $script:NameRe) { throw 'Bad setup name.' }
  Join-Path (Get-UiSetupDir) "$Name.pkrvars.hcl"
}

function Get-UiSetup([string]$Name) {
  if (-not $Name) { throw 'Pick an image setup. Create one on the Setups tab.' }
  $f = Get-UiSetupFile $Name
  if (-not (Test-Path -LiteralPath $f)) { throw "No image setup '$Name'." }
  ConvertFrom-UiSetupHcl (Get-Content -LiteralPath $f -Raw) $Name
}

function Get-UiSetups {
  @(Get-ChildItem -LiteralPath (Get-UiSetupDir) -Filter '*.pkrvars.hcl' -File | Sort-Object Name | ForEach-Object {
      $n = $_.Name -replace '\.pkrvars\.hcl$', ''
      try { $s = Get-UiSetup $n; $s.stream = Get-UiSetupStream $s; $s.error = $null; $s }
      catch { [ordered]@{ name = $n; error = $_.Exception.Message } }
    })
}
function Get-UiSetupStreams { @(Get-UiSetups | Where-Object { -not $_.error } | ForEach-Object { $_.stream } | Sort-Object -Unique) }

# Create (no OldName) or change a setup; renaming moves the file.
function Save-UiSetup($Data, [string]$OldName) {
  $s = Assert-UiSetup $Data
  # The build would stop on this anyway (build.sh/build.ps1), but say so where the box is ticked.
  if ($s.enable_hooks -and -not (Get-ChildItem (Join-Path $env:IMAGEUI_ROOT 'hooks') -Filter '*.sh' -File -ErrorAction SilentlyContinue)) {
    throw 'Run hooks is ticked, but hooks/ has no *.sh files, only examples. Copy one to a .sh name (hooks/README.md), or untick it.'
  }
  $f = Get-UiSetupFile $s.name
  if ((-not $OldName -or $OldName -ne $s.name) -and (Test-Path -LiteralPath $f)) { throw "A setup called $($s.name) already exists." }
  if ($OldName) { $null = Get-UiSetup $OldName }
  Set-Content -LiteralPath $f -Value (ConvertTo-UiSetupHcl $s) -NoNewline -Encoding utf8
  if ($OldName -and $OldName -ne $s.name) { Remove-Item -LiteralPath (Get-UiSetupFile $OldName) -Force }
  Write-UiAudit 'setup' "Saved image setup $($s.name) (stream $(Get-UiSetupStream $s))$(if ($OldName -and $OldName -ne $s.name) { ", renamed from $OldName" })" $null
  @{ name = $s.name }
}

function Remove-UiSetup([string]$Name) {
  $null = Get-UiSetup $Name
  Remove-Item -LiteralPath (Get-UiSetupFile $Name) -Force
  Write-UiAudit 'setup' "Deleted image setup $Name" $null
}

# --- zip ---------------------------------------------------------------------------
function Export-UiSetups([string[]]$Names) {
  Add-Type -AssemblyName System.IO.Compression
  $Names = @($Names | Where-Object { $_ })
  if (-not $Names) { $Names = @(Get-UiSetups | Where-Object { -not $_.error } | ForEach-Object { $_.name }) }
  if (-not $Names) { throw 'No setups to export.' }
  $ms = [IO.MemoryStream]::new()
  $zip = [IO.Compression.ZipArchive]::new($ms, [IO.Compression.ZipArchiveMode]::Create, $true)
  try {
    foreach ($n in $Names) {
      $s = Get-UiSetup $n
      $e = $zip.CreateEntry("$($s.name).pkrvars.hcl")
      $w = [IO.StreamWriter]::new($e.Open(), [Text.UTF8Encoding]::new($false))
      try { $w.Write((ConvertTo-UiSetupHcl $s)) } finally { $w.Dispose() }
    }
  }
  finally { $zip.Dispose() }
  $ms.ToArray()
}

# Import setups from a zip (base64). Existing setups with the same name are replaced.
function Import-UiSetups([string]$Base64) {
  Add-Type -AssemblyName System.IO.Compression
  if (-not $Base64) { throw 'Choose a zip file.' }
  $bytes = try { [Convert]::FromBase64String($Base64) } catch { throw 'That upload is not a file.' }
  if ($bytes.Length -gt 1MB) { throw 'That zip is over 1 MB; setups are a few hundred bytes each.' }
  $zip = try { [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($bytes), [IO.Compression.ZipArchiveMode]::Read) } catch { throw 'That file is not a zip.' }
  $parsed = [System.Collections.Generic.List[object]]::new()
  try {
    foreach ($e in $zip.Entries) {
      if ($e.FullName.EndsWith('/')) { continue }
      $n = [IO.Path]::GetFileName($e.FullName)
      if ($n -notmatch '^(.+)\.pkrvars\.hcl$') { throw "The zip holds $($e.FullName), which isn't a setup (<name>.pkrvars.hcl)." }
      if ($e.Length -gt 64KB) { throw "$n is too large for a setup." }
      $r = [IO.StreamReader]::new($e.Open())
      try { $parsed.Add((ConvertFrom-UiSetupHcl $r.ReadToEnd() $Matches[1].ToLowerInvariant())) } finally { $r.Dispose() }
    }
  }
  finally { $zip.Dispose() }
  if (-not $parsed.Count) { throw 'The zip holds no setups.' }
  # All files parse before any is written, so a bad zip changes nothing.
  foreach ($s in $parsed) { Set-Content -LiteralPath (Get-UiSetupFile $s.name) -Value (ConvertTo-UiSetupHcl $s) -NoNewline -Encoding utf8 }
  $names = @($parsed | ForEach-Object { $_.name })
  Write-UiAudit 'setup' "Imported image setups from a zip: $($names -join ', ')" $null
  @{ names = $names }
}

# --- git ---------------------------------------------------------------------------
# One repository for setups, set on Settings. The UI keeps its own clone in
# ui/data/setup-repo and uses your own git sign-in (SSH agent or credential helper); it stores
# no token. Only the setup files are written there.
function Get-UiSetupRepo {
  $c = Get-UiConfig
  $r = if ($c.ContainsKey('setupRepo') -and $c.setupRepo) { $c.setupRepo } else { @{} }
  [ordered]@{ url = "$($r['url'])"; branch = if ($r['branch']) { "$($r['branch'])" } else { 'main' }; folder = "$($r['folder'])" }
}

function Set-UiSetupRepo([string]$Url, [string]$Branch, [string]$Folder) {
  $Url = "$Url".Trim(); $Branch = "$Branch".Trim(); $Folder = "$Folder".Trim().Trim('/')
  if (-not $Branch) { $Branch = 'main' }
  if ($Url -and $Url -notmatch '^(https://|ssh://|git@|file://)[^\s"''`;|&$]+$') { throw 'Repository: an https://, ssh://, git@host: or file:// address.' }
  if ($Branch -notmatch '^[A-Za-z0-9._/-]{1,100}$' -or $Branch -match '\.\.|^-|/$') { throw 'Branch: letters, digits, dot, dash, underscore and slash.' }
  if ($Folder -and ($Folder -notmatch '^[A-Za-z0-9._/-]{1,100}$' -or $Folder -match '(^|/)\.\.(/|$)')) { throw 'Folder: a path inside the repository, like images/rocky.' }
  $c = Get-UiConfig
  $old = Get-UiSetupRepo
  $c.setupRepo = [ordered]@{ url = $Url; branch = $Branch; folder = $Folder }
  Save-UiConfig $c
  # A different repository or branch starts from a fresh clone.
  if ($old.url -ne $Url -or $old.branch -ne $Branch) { Remove-Item -LiteralPath (Join-Path $script:DataDir 'setup-repo') -Recurse -Force -ErrorAction SilentlyContinue }
  Write-UiAudit 'settings' "Setup repository: $(if ($Url) { "$Url, branch $Branch$(if ($Folder) { ", folder $Folder" })" } else { 'none' })" $null
  Get-UiSetupRepo
}

function Invoke-UiGit([string[]]$GitArgs, [string]$Dir, [switch]$AllowFail) {
  $env:GIT_TERMINAL_PROMPT = '0'   # never wait for a password prompt nobody can see
  $all = if ($Dir) { @('-C', $Dir) + $GitArgs } else { $GitArgs }
  $out = (& git @all 2>&1 | ForEach-Object { "$_" }) -join "`n"
  if ($LASTEXITCODE -ne 0 -and -not $AllowFail) { throw "git $($GitArgs[0]) failed: $out" }
  [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

# Bring ui/data/setup-repo up to date with the remote branch; returns the setups folder in it.
function Sync-UiSetupRepo {
  if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git is not installed (or not on PATH).' }
  $r = Get-UiSetupRepo
  if (-not $r.url) { throw 'Set the setup repository on Settings first.' }
  $dir = Join-Path $script:DataDir 'setup-repo'
  if (-not (Test-Path -LiteralPath (Join-Path $dir '.git'))) {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    $null = Invoke-UiGit @('clone', '--quiet', '--', $r.url, $dir)
  }
  $null = Invoke-UiGit @('fetch', '--quiet', 'origin') $dir
  $remote = (Invoke-UiGit @('rev-parse', '--verify', '--quiet', "refs/remotes/origin/$($r.branch)") $dir -AllowFail).Code -eq 0
  # This clone is the UI's own; nothing is ever edited in it by hand, so matching the remote
  # exactly is safe.
  if ($remote) { $null = Invoke-UiGit @('checkout', '--quiet', '-B', $r.branch, "origin/$($r.branch)") $dir }
  else { $null = Invoke-UiGit @('checkout', '--quiet', '--orphan', $r.branch) $dir -AllowFail; $null = Invoke-UiGit @('rm', '-rfq', '--ignore-unmatch', '.') $dir -AllowFail }
  $sub = if ($r.folder) { Join-Path $dir $r.folder } else { $dir }
  [pscustomobject]@{ Dir = $dir; Folder = $sub; Branch = $r.branch; Repo = $r }
}

function Send-UiSetupToGit([string]$Name) {
  $s = Get-UiSetup $Name
  $g = Sync-UiSetupRepo
  $null = New-Item -ItemType Directory -Force $g.Folder
  $rel = if ($g.Repo.folder) { "$($g.Repo.folder)/$($s.name).pkrvars.hcl" } else { "$($s.name).pkrvars.hcl" }
  Set-Content -LiteralPath (Join-Path $g.Dir $rel) -Value (ConvertTo-UiSetupHcl $s) -NoNewline -Encoding utf8
  $null = Invoke-UiGit @('add', '--', $rel) $g.Dir
  if ((Invoke-UiGit @('diff', '--cached', '--quiet') $g.Dir -AllowFail).Code -eq 0) {
    return @{ ok = $true; message = "$($s.name) is already up to date in the repository." }
  }
  # Your own git identity if you have one; otherwise a plain one for this app.
  $id = @()
  if (-not (Invoke-UiGit @('config', 'user.email') $g.Dir -AllowFail).Out) { $id = @('-c', 'user.name=rocky-packer image UI', '-c', 'user.email=image-ui@localhost') }
  $null = Invoke-UiGit ($id + @('commit', '--quiet', '-m', "Update image setup $($s.name)")) $g.Dir
  $push = Invoke-UiGit @('push', '--quiet', 'origin', "HEAD:refs/heads/$($g.Branch)") $g.Dir -AllowFail
  if ($push.Code -ne 0) {
    # Drop the local commit so the next try starts from the remote again.
    Remove-Item -LiteralPath $g.Dir -Recurse -Force -ErrorAction SilentlyContinue
    throw "git push failed (check your git sign-in for this repository): $($push.Out)"
  }
  Write-UiAudit 'setup' "Sent image setup $($s.name) to $($g.Repo.url) ($($g.Branch):$rel)" $null
  @{ ok = $true; message = "Sent $($s.name) to $($g.Branch):$rel." }
}

# Import every setup file in the repository folder. Same names here are replaced.
function Import-UiSetupsFromGit {
  $g = Sync-UiSetupRepo
  if (-not (Test-Path -LiteralPath $g.Folder)) { throw "The repository has no folder $($g.Repo.folder)." }
  $files = @(Get-ChildItem -LiteralPath $g.Folder -Filter '*.pkrvars.hcl' -File)
  if (-not $files) { throw 'No setup files (*.pkrvars.hcl) in the repository folder.' }
  $parsed = @(foreach ($f in $files) { ConvertFrom-UiSetupHcl (Get-Content -LiteralPath $f.FullName -Raw) (($f.Name -replace '\.pkrvars\.hcl$', '').ToLowerInvariant()) })
  foreach ($s in $parsed) { Set-Content -LiteralPath (Get-UiSetupFile $s.name) -Value (ConvertTo-UiSetupHcl $s) -NoNewline -Encoding utf8 }
  $names = @($parsed | ForEach-Object { $_.name })
  Write-UiAudit 'setup' "Pulled image setups from $($g.Repo.url): $($names -join ', ')" $null
  @{ names = $names }
}

Export-ModuleMember -Function Initialize-UiSetups, Get-UiDistros, New-UiSetupDefaults, Get-UiSetupStream, Assert-UiSetup, Get-UiSetups,
  Get-UiSetup, Get-UiSetupFile, Get-UiSetupStreams, Save-UiSetup, Remove-UiSetup, Export-UiSetups, Import-UiSetups,
  Get-UiSetupRepo, Set-UiSetupRepo, Send-UiSetupToGit, Import-UiSetupsFromGit
