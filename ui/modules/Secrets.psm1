#Requires -Version 7.4
# Encrypted storage for the Prism Central API keys the UI saves, one per Prism Central.
# Same scheme as the author's WxOnCallChanger project:
#   1. IMAGEUI_MASTER_KEY_FILE set -> AES-256-GCM with that key
#   2. Windows -> DPAPI (only the account that saved the keys can read them)
#   3. Otherwise -> AES-256-GCM with a key generated once in ~/.config/rocky-packer-ui/,
#      outside ui/data, so copying ui/data alone doesn't give the keys away.
Set-StrictMode -Version Latest

$script:DataDir = $env:IMAGEUI_DATA
$script:Protection = $null

function Initialize-UiSecrets([Parameter(Mandatory)][string]$DataDir) { $script:DataDir = $DataDir }

function Get-UiKeyProtection {
  if ($script:Protection) { return $script:Protection }
  $file = $env:IMAGEUI_MASTER_KEY_FILE
  if ($file) {
    if (-not (Test-Path -LiteralPath $file)) { throw "IMAGEUI_MASTER_KEY_FILE is set to '$file', which doesn't exist." }
  }
  elseif ($IsWindows) {
    $script:Protection = @{ Method = 'Dpapi'; Description = "Windows DPAPI, readable only by $([Environment]::UserDomainName)\$([Environment]::UserName)" }
    return $script:Protection
  }
  else {
    $base = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME '.config' }
    $file = Join-Path $base 'rocky-packer-ui' 'master.key'
    if (-not (Test-Path -LiteralPath $file)) { New-UiMasterKeyFile $file }
  }
  $text = (Get-Content -LiteralPath $file -Raw).Trim()
  if ($text.Length -lt 32) { throw "The master key in '$file' is too short. Use at least 32 random characters." }
  $script:Protection = @{
    Method = 'AesGcm'; KeyFile = $file; Description = "AES-256-GCM with the master key at $file"
    Key = [System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))
  }
  $script:Protection
}

function New-UiMasterKeyFile([string]$Path) {
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $dir)) {
    $null = New-Item -ItemType Directory -Path $dir -Force
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($dir, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
  }
  $key = [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(48))
  Write-UiPrivateFile $Path ([Text.Encoding]::ASCII.GetBytes($key))
}

# A file only its owner can read (mode 600 on Linux/macOS from the moment it exists).
function Write-UiPrivateFile([string]$Path, [byte[]]$Bytes) {
  $opt = [IO.FileStreamOptions]::new()
  $opt.Mode = [IO.FileMode]::Create
  $opt.Access = [IO.FileAccess]::Write
  if (-not $IsWindows) { $opt.UnixCreateMode = [IO.UnixFileMode]'UserRead, UserWrite' }
  $fs = [IO.FileStream]::new($Path, $opt)
  try { $fs.Write($Bytes, 0, $Bytes.Length) } finally { $fs.Dispose() }
}

# Store: hashtable of Prism Central id -> API key (plain string in memory only).
function Read-UiKeys {
  $prot = Get-UiKeyProtection
  $dpapi = Join-Path $script:DataDir 'keys.clixml'
  $aes = Join-Path $script:DataDir 'keys.json'
  if ($prot.Method -eq 'Dpapi') {
    if (-not (Test-Path -LiteralPath $dpapi)) { return @{} }
    try {
      $s = Import-Clixml -LiteralPath $dpapi
      $out = @{}
      foreach ($k in $s.Keys) { $out[$k] = ConvertFrom-SecureString $s[$k] -AsPlainText }
      return $out
    }
    catch { throw 'The saved API keys belong to a different Windows account. Enter them again on Settings.' }
  }
  if (-not (Test-Path -LiteralPath $aes)) { return @{} }
  try {
    $f = Get-Content -LiteralPath $aes -Raw | ConvertFrom-Json
    $data = [Convert]::FromBase64String($f.data)
    $plain = [byte[]]::new($data.Length)
    $gcm = [System.Security.Cryptography.AesGcm]::new($prot.Key, 16)
    try { $gcm.Decrypt([Convert]::FromBase64String($f.nonce), $data, [Convert]::FromBase64String($f.tag), $plain, [Text.Encoding]::UTF8.GetBytes('imageui:keys')) }
    finally { $gcm.Dispose() }
    [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json -AsHashtable
  }
  catch { throw "The saved API keys can't be decrypted with the master key at $($prot.KeyFile). Use the original key, or enter the keys again on Settings." }
}

function Write-UiKeys([Parameter(Mandatory)][hashtable]$Keys) {
  $prot = Get-UiKeyProtection
  # Write a temp file and swap it in, so a crash mid-write never leaves a broken keys file.
  if ($prot.Method -eq 'Dpapi') {
    $path = Join-Path $script:DataDir 'keys.clixml'
    $s = @{}
    foreach ($k in $Keys.Keys) { $s[$k] = ConvertTo-SecureString $Keys[$k] -AsPlainText -Force }
    $s | Export-Clixml -LiteralPath "$path.tmp" -Force
  }
  else {
    $path = Join-Path $script:DataDir 'keys.json'
    $plain = [Text.Encoding]::UTF8.GetBytes(($Keys | ConvertTo-Json -Compress))
    $nonce = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
    $cipher = [byte[]]::new($plain.Length)
    $tag = [byte[]]::new(16)
    $gcm = [System.Security.Cryptography.AesGcm]::new($prot.Key, 16)
    try { $gcm.Encrypt($nonce, $plain, $cipher, $tag, [Text.Encoding]::UTF8.GetBytes('imageui:keys')) }
    finally { $gcm.Dispose() }
    $doc = [ordered]@{ v = 1; alg = 'AES-256-GCM'; nonce = [Convert]::ToBase64String($nonce)
      tag = [Convert]::ToBase64String($tag); data = [Convert]::ToBase64String($cipher) } | ConvertTo-Json -Compress
    Write-UiPrivateFile "$path.tmp" ([Text.Encoding]::UTF8.GetBytes($doc))
  }
  Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
}

Export-ModuleMember -Function Initialize-UiSecrets, Get-UiKeyProtection, Read-UiKeys, Write-UiKeys
