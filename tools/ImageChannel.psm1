#Requires -Version 7.3
# Image channel tags on Prism Central (v4 API). PowerShell twin of tools/image-channel.sh:
# same tags, same order of operations, same exit codes. build.ps1 calls it through
# tools/ImageChannel.ps1; the local web UI (ui/) imports it directly.
#
#   image-stream  = STREAM           the image passed verify for STREAM
#   image-channel = STREAM-latest    the one image to deploy
#   image-channel = STREAM-revoked   rolled back, never picked again unless forced
Set-StrictMode -Version Latest

$script:KeyStream = 'image-stream'
$script:KeyChannel = 'image-channel'

class ImageChannelError : System.Exception {
  [int]$ExitCode
  ImageChannelError([string]$Message, [int]$Code) : base($Message) { $this.ExitCode = $Code }
}
function Stop-Ic([string]$Message, [int]$Code = 1) { throw [ImageChannelError]::new($Message, $Code) }

function Test-IcStream([string]$Stream) {
  if ($Stream -cnotmatch '^[a-z][a-z0-9]*[0-9]-[a-z0-9]+(-[a-z0-9]+)*$' -or $Stream.Length -gt 40 -or
      $Stream.EndsWith('-latest') -or $Stream.EndsWith('-revoked')) {
    Stop-Ic "stream '$Stream' is not valid: lowercase os+major, then profile, hyphen separated (rocky10-cis-l1), at most 40 characters, not ending in -latest or -revoked"
  }
}

# Read NAME = "x" or NAME = x from Packer var file(s); with several, the last one setting it wins.
function Get-IcVarValue([string[]]$VarFile, [string]$Name) {
  $VarFile = @($VarFile | Where-Object { $_ })
  if (-not $VarFile) { return $null }
  $hit = Select-String -LiteralPath $VarFile -Pattern "^\s*$Name\s*=\s*`"?([^`"#\s]+)`"?" | Select-Object -Last 1
  if ($hit) { $hit.Matches[0].Groups[1].Value } else { $null }
}

<#
.SYNOPSIS
  Connection to one Prism Central. Values not given come from the var file, then the
  environment (NUTANIX_ENDPOINT, NUTANIX_API_KEY, NUTANIX_USERNAME/NUTANIX_PASSWORD,
  NUTANIX_API_BASE for tests).
#>
function New-IcConnection {
  [CmdletBinding()]
  param([string[]]$VarFile, [string]$Endpoint, [int]$Port, [string]$ApiKey, [string]$Username,
        [string]$Password, [string]$ApiBase, [scriptblock]$Log)
  foreach ($f in @($VarFile | Where-Object { $_ })) { if (-not (Test-Path -LiteralPath $f)) { Stop-Ic "cannot read var file $f" } }
  if (-not $ApiBase) { $ApiBase = $env:NUTANIX_API_BASE }
  $insecure = (Get-IcVarValue $VarFile 'nutanix_insecure') -eq 'true'
  if ($ApiBase) { $base = $ApiBase.TrimEnd('/') }
  else {
    if (-not $Endpoint) { $Endpoint = Get-IcVarValue $VarFile 'nutanix_endpoint' }
    if (-not $Endpoint) { $Endpoint = $env:NUTANIX_ENDPOINT }
    if (-not $Endpoint) { Stop-Ic 'no Prism Central address: set nutanix_endpoint in the var file or NUTANIX_ENDPOINT' }
    if (-not $Port) { $p = Get-IcVarValue $VarFile 'nutanix_port'; $Port = if ($p) { [int]$p } else { 9440 } }
    $base = "https://${Endpoint}:$Port"
  }
  if (-not $PSBoundParameters.ContainsKey('ApiKey') -and -not $Username) {
    $ApiKey = $env:NUTANIX_API_KEY; $Username = $env:NUTANIX_USERNAME; $Password = $env:NUTANIX_PASSWORD
  }
  $headers = @{ Accept = 'application/json' }
  if ($ApiKey) { $headers['X-ntnx-api-key'] = $ApiKey }
  elseif ($Username -eq 'X-ntnx-api-key' -and $Password) { $headers['X-ntnx-api-key'] = $Password }
  elseif ($Username -and $Password) {
    $headers['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:$Password"))
  }
  else { Stop-Ic 'no credentials: set NUTANIX_API_KEY, or NUTANIX_USERNAME and NUTANIX_PASSWORD' }
  if (-not $Log) { $Log = { param($m) [Console]::Error.WriteLine("image-channel: $m") } }
  [pscustomobject]@{
    Base = $base; Headers = $headers; Insecure = $insecure; Log = $Log
    PrismApi = if ($env:NTNX_PRISM_API) { $env:NTNX_PRISM_API } else { 'v4.0' }
    VmmApi = if ($env:NTNX_VMM_API) { $env:NTNX_VMM_API } else { 'v4.0' }
    TaskTimeout = if ($env:IMAGE_CHANNEL_TASK_TIMEOUT) { [int]$env:IMAGE_CHANNEL_TASK_TIMEOUT } else { 600 }
    ClusterApi = if ($env:NTNX_CLUSTER_API) { $env:NTNX_CLUSTER_API } else { 'v4.0' }
    NetworkApi = if ($env:NTNX_NETWORK_API) { $env:NTNX_NETWORK_API } else { 'v4.0' }
    Tries = 4; TimeoutSec = 120
  }
}

function Write-IcLog($Conn, [string]$Message) { & $Conn.Log $Message }

# One request with retries on connection errors, 429 and 5xx. Returns Code, Json, Text, ETag.
function Invoke-IcApi($Conn, [string]$Method, [string]$Path, [string]$Body, [string]$IfMatch) {
  $h = @{} + $Conn.Headers
  if ($Method -ne 'GET') { $h['Ntnx-Request-Id'] = [guid]::NewGuid().ToString() }
  if ($IfMatch) { $h['If-Match'] = $IfMatch }
  $p = @{ Uri = $Conn.Base + $Path; Method = $Method; Headers = $h; SkipHttpErrorCheck = $true
          SkipHeaderValidation = $true; TimeoutSec = $Conn.TimeoutSec; SkipCertificateCheck = $Conn.Insecure }
  if ($Body) { $p.Body = $Body; $p.ContentType = 'application/json' }
  $r = $null
  for ($try = 1; $try -le $Conn.Tries; $try++) {
    $code = 0; $text = ''; $etag = $null
    try {
      $resp = Invoke-WebRequest @p
      $code = [int]$resp.StatusCode
      $text = if ($resp.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($resp.Content) } else { "$($resp.Content)" }
      if ($resp.Headers.ContainsKey('ETag')) { $etag = @($resp.Headers['ETag'])[0] }
    }
    catch { $text = $_.Exception.Message }
    $r = [pscustomobject]@{ Code = $code; Text = $text; ETag = $etag; Json = $null }
    if ($text -and $code -ne 0) { try { $r.Json = $text | ConvertFrom-Json -Depth 64 } catch { $r.Json = $null } }
    if ($code -ne 0 -and $code -ne 429 -and $code -lt 500) { break }
    if ($try -lt $Conn.Tries) { Start-Sleep -Seconds ($try * 2) }
  }
  $r
}
function Test-IcOk($r) { $r.Code -ge 200 -and $r.Code -lt 300 }
function Format-IcError($r) {
  $msgs = @()
  if ($r.Json) {
    $walk = { param($o)
      if ($o -is [System.Collections.IEnumerable] -and $o -isnot [string]) { foreach ($x in $o) { & $walk $x } }
      elseif ($o -is [pscustomobject]) {
        foreach ($pr in $o.PSObject.Properties) { if ($pr.Name -eq 'message' -and $pr.Value -is [string]) { $script:icMsgs += $pr.Value } else { & $walk $pr.Value } }
      } }
    $script:icMsgs = @(); & $walk $r.Json; $msgs = $script:icMsgs
  }
  $msg = if ($r.Code -eq 0) { $r.Text } else { $msgs -join '; ' }
  switch ($r.Code) {
    401 { $msg += ' (Prism rejected the credentials)' }
    403 { $msg += ' (the account needs View/Create Category and View/Update/Delete Image)' }
  }
  "HTTP $($r.Code) $msg"
}

function Get-IcList($Conn, [string]$Path, [string]$Filter) {
  $all = [System.Collections.Generic.List[object]]::new()
  for ($pg = 0; ; $pg++) {
    $q = "`$limit=100&`$page=$pg"
    if ($Filter) { $q += '&$filter=' + [uri]::EscapeDataString($Filter) }
    $r = Invoke-IcApi $Conn GET "${Path}?$q"
    if (-not (Test-IcOk $r)) { Stop-Ic "GET ${Path}: $(Format-IcError $r)" }
    $data = @(if ($r.Json -and $r.Json.PSObject.Properties['data'] -and $r.Json.data) { $r.Json.data })
    foreach ($d in $data) { $all.Add($d) }
    if ($data.Count -lt 100) { break }
  }
  $all.ToArray()
}

function Wait-IcTask($Conn, [string]$Id) {
  $waited = 0
  while ($true) {
    $r = Invoke-IcApi $Conn GET "/api/prism/$($Conn.PrismApi)/config/tasks/$Id"
    if (-not (Test-IcOk $r)) { Write-IcLog $Conn "task ${Id}: $(Format-IcError $r)"; return $false }
    $status = $r.Json.data.status
    if ($status -eq 'SUCCEEDED') { return $true }
    if ($status -in 'FAILED', 'CANCELED', 'ABORTED') {
      $em = if ($r.Json.data.PSObject.Properties['errorMessages']) { ($r.Json.data.errorMessages | ForEach-Object { $_.message }) -join '; ' } else { '' }
      Write-IcLog $Conn "task $Id ${status}: $em"; return $false
    }
    if ($waited -ge $Conn.TaskTimeout) { Write-IcLog $Conn "task $Id still $status after $($Conn.TaskTimeout)s"; return $false }
    Start-Sleep -Seconds 2; $waited += 2
  }
}

function Get-IcCategoryId($Conn, [string]$Key, [string]$Value, [switch]$Create) {
  $path = "/api/prism/$($Conn.PrismApi)/config/categories"
  $find = { @(Get-IcList $Conn $path "key eq '$Key'" | Where-Object { $_.value -ceq $Value } | ForEach-Object { $_.extId }) }
  $ids = @(& $find)
  if ($ids.Count -eq 0 -and $Create) {
    $body = @{ key = $Key; value = $Value; description = 'Managed by rocky-packer tools/image-channel' } | ConvertTo-Json -Compress
    $r = Invoke-IcApi $Conn POST $path $body
    # A create that lost a race with another run fails; the re-list finds its result.
    if (-not (Test-IcOk $r)) { Write-IcLog $Conn "create $Key=${Value}: $(Format-IcError $r), checking whether it exists now" }
    $ids = @(& $find)
    if ($ids.Count -eq 0) { Stop-Ic "could not create category $Key=$Value" }
    Write-IcLog $Conn "category $Key=$Value ready"
  }
  if ($ids.Count -gt 1) { Stop-Ic "Prism has several categories $Key=$Value; delete the duplicates" }
  if ($ids.Count -eq 1) { $ids[0] } else { $null }
}

function Get-IcStreamIds($Conn, [string]$Stream, [switch]$Create) {
  Test-IcStream $Stream
  [pscustomobject]@{
    Stream  = Get-IcCategoryId $Conn $script:KeyStream $Stream -Create:$Create
    Latest  = Get-IcCategoryId $Conn $script:KeyChannel "$Stream-latest" -Create:$Create
    Revoked = Get-IcCategoryId $Conn $script:KeyChannel "$Stream-revoked" -Create:$Create
  }
}

function Get-IcImages($Conn) {
  @(Get-IcList $Conn "/api/vmm/$($Conn.VmmApi)/content/images" | ForEach-Object {
      $cats = if ($_.PSObject.Properties['categoryExtIds'] -and $_.categoryExtIds) { @($_.categoryExtIds) } else { @() }
      $ct = if ($_.PSObject.Properties['createTime'] -and $_.createTime) { [datetimeoffset]$_.createTime } else { [datetimeoffset]::MinValue }
      [pscustomobject]@{ ExtId = $_.extId; Name = $_.name; Created = $ct; Cats = $cats }
    })
}
function Test-IcHas($Image, [string]$Cat) { $Cat -and ($Image.Cats -contains $Cat) }
function Get-IcHolders($Images, [string]$Cat) {
  @($Images | Where-Object { Test-IcHas $_ $Cat } | Sort-Object Created -Descending)
}
function Get-IcImageByName($Conn, $Images, [string]$Name) {
  $m = @($Images | Where-Object { $_.Name -ceq $Name })
  if ($m.Count -eq 0) { Stop-Ic "no image named '$Name' on $($Conn.Base)" }
  if ($m.Count -gt 1) { Stop-Ic "several images are named '$Name'; names must be unique" }
  $m[0]
}

# One GET + PUT (If-Match) changing an image's categories, then wait for the task. The body
# goes back through System.Text.Json so fields we don't touch round-trip unchanged.
function Set-IcImageCategories($Conn, [string]$Id, [string[]]$Add = @(), [string[]]$Remove = @()) {
  $path = "/api/vmm/$($Conn.VmmApi)/content/images/$Id"
  for ($try = 1; $try -le 3; $try++) {
    $r = Invoke-IcApi $Conn GET $path
    if (-not (Test-IcOk $r)) { Write-IcLog $Conn "read image ${Id}: $(Format-IcError $r)"; return $false }
    if (-not $r.ETag) { Write-IcLog $Conn "image ${Id}: Prism sent no ETag"; return $false }
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($r.Text)['data']
    $old = @(if ($node['categoryExtIds']) { $node['categoryExtIds'].AsArray() | ForEach-Object { $_.GetValue[string]() } })
    $new = @(@($old | Where-Object { $_ -notin $Remove }) + @($Add | Where-Object { $_ }) | Sort-Object -Unique)
    if (-not (Compare-Object @($old | Sort-Object -Unique) $new)) { return $true }
    $arr = [System.Text.Json.Nodes.JsonArray]::new()
    foreach ($c in $new) { $arr.Add([System.Text.Json.Nodes.JsonValue]::Create([string]$c)) }
    $node['categoryExtIds'] = $arr
    # An image published from a VM disk (every Packer build) reads back with source.vmExtId,
    # which the update schema refuses ("not allowed by the schema"). It is output only.
    if ($node['source'] -is [System.Text.Json.Nodes.JsonObject]) { $null = $node['source'].AsObject().Remove('vmExtId') }
    $put = Invoke-IcApi $Conn PUT $path $node.ToJsonString() $r.ETag
    if ($put.Code -eq 412) { Write-IcLog $Conn "image $Id changed underneath us, retrying"; continue }
    if (-not (Test-IcOk $put)) { Write-IcLog $Conn "update image ${Id}: $(Format-IcError $put)"; return $false }
    $task = if ($put.Json -and $put.Json.data -and $put.Json.data.PSObject.Properties['extId']) { $put.Json.data.extId } else { $null }
    if (-not $task) { return $true }
    if (Wait-IcTask $Conn $task) { return $true }
    if ($try -lt 3) { Write-IcLog $Conn "retrying image $Id" }
  }
  $false
}

function Initialize-IcStream {
  param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Stream)
  $null = Get-IcStreamIds $Conn $Stream -Create
  Write-IcLog $Conn "categories for $Stream exist on $($Conn.Base)"
}

# The image carrying STREAM-latest. Exit code 2 if none, 3 if several.
function Get-IcLatest {
  param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Stream)
  $ids = Get-IcStreamIds $Conn $Stream
  if (-not $ids.Latest) { Stop-Ic "no image carries $($script:KeyChannel)=$Stream-latest on $($Conn.Base) (category not created yet)" 2 }
  $h = @(Get-IcHolders (Get-IcImages $Conn) $ids.Latest)
  if ($h.Count -eq 0) { Stop-Ic "no image carries $($script:KeyChannel)=$Stream-latest on $($Conn.Base)" 2 }
  if ($h.Count -gt 1) {
    Stop-Ic ("$($h.Count) images carry $($script:KeyChannel)=$Stream-latest on $($Conn.Base) (promotion in flight or interrupted; re-run it):`n" + (($h | ForEach-Object { "  $($_.Name)" }) -join "`n")) 3
  }
  [pscustomobject]@{ Name = $h[0].Name; ExtId = $h[0].ExtId }
}

# Every image in STREAM, newest first, with State latest | revoked | verified.
function Get-IcStreamImages {
  param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Stream, $Images)
  $ids = Get-IcStreamIds $Conn $Stream
  if ($null -eq $Images) { $Images = Get-IcImages $Conn }
  @($Images | Where-Object { (Test-IcHas $_ $ids.Stream) -or (Test-IcHas $_ $ids.Latest) -or (Test-IcHas $_ $ids.Revoked) } |
      Sort-Object Created -Descending | ForEach-Object {
        $state = if (Test-IcHas $_ $ids.Latest) { 'latest' } elseif (Test-IcHas $_ $ids.Revoked) { 'revoked' } else { 'verified' }
        [pscustomobject]@{ State = $state; Created = $_.Created; Name = $_.Name; ExtId = $_.ExtId }
      })
}

# Stream names that exist on this Prism Central (image-stream category values).
function Get-IcStreams {
  param([Parameter(Mandatory)]$Conn)
  @(Get-IcList $Conn "/api/prism/$($Conn.PrismApi)/config/categories" "key eq '$($script:KeyStream)'" | ForEach-Object { $_.value } | Sort-Object -Unique)
}

function Invoke-IcPromote {
  param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Stream,
        [Parameter(Mandatory)][string]$Name, [switch]$Force)
  $ids = Get-IcStreamIds $Conn $Stream -Create
  $images = Get-IcImages $Conn
  $n = Get-IcImageByName $Conn $images $Name
  $foreign = @(Get-IcList $Conn "/api/prism/$($Conn.PrismApi)/config/categories" "key eq '$($script:KeyStream)'" |
      Where-Object { $_.value -cne $Stream -and ($n.Cats -contains $_.extId) } | ForEach-Object { $_.value })
  if ($foreign) { Stop-Ic "$Name belongs to stream $($foreign -join ','), not $Stream" }
  if ((Test-IcHas $n $ids.Revoked) -and -not $Force) { Stop-Ic "$Name was revoked by a rollback; pass --force to promote it again" }
  $newer = @($images | Where-Object { $_.ExtId -ne $n.ExtId -and (Test-IcHas $_ $ids.Stream) -and -not (Test-IcHas $_ $ids.Revoked) -and $_.Created -gt $n.Created })
  if ($newer) { Stop-Ic "a newer verified image exists for ${Stream}: $(($newer.Name) -join ','). Promote that one, or roll it back first" }
  $others = @(Get-IcHolders $images $ids.Latest | Where-Object { $_.ExtId -ne $n.ExtId })
  if (-not $others -and (Test-IcHas $n $ids.Latest) -and (Test-IcHas $n $ids.Stream) -and -not (Test-IcHas $n $ids.Revoked)) {
    Write-IcLog $Conn "$Name is already $Stream-latest on $($Conn.Base), nothing to do"; return
  }
  # What step 1 adds, so a failed step 2 can take exactly that back off.
  $undo = @($ids.Latest) + @(if (-not (Test-IcHas $n $ids.Stream)) { $ids.Stream })
  # 1. Tag the new image first. If this fails nothing has changed.
  if (-not (Set-IcImageCategories $Conn $n.ExtId -Add $ids.Stream, $ids.Latest -Remove $ids.Revoked)) {
    $still = if ($others) { ", $(($others.Name) -join ',') is still latest" } else { '' }
    Stop-Ic "could not tag $Name as $Stream-latest; nothing changed$still"
  }
  # 2. Untag the old one(s).
  $failed = @($others | Where-Object { -not (Set-IcImageCategories $Conn $_.ExtId -Remove $ids.Latest) } | ForEach-Object { $_.Name })
  if ($failed) {
    Write-IcLog $Conn "could not remove $Stream-latest from: $($failed -join ','); undoing the tag on $Name"
    if (-not (Set-IcImageCategories $Conn $n.ExtId -Remove $undo)) {
      Stop-Ic "two images carry $Stream-latest ($Name and $($failed -join ',')). Re-run the promotion of $Name"
    }
    Stop-Ic "promotion of $Name failed; $($failed -join ',') is still $Stream-latest"
  }
  Write-IcLog $Conn "$Name is now $Stream-latest on $($Conn.Base)"
}

function Invoke-IcRollback {
  param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Stream)
  $ids = Get-IcStreamIds $Conn $Stream -Create
  $images = Get-IcImages $Conn
  $h = @(Get-IcHolders $images $ids.Latest)
  if ($h.Count -eq 0) { Stop-Ic "no image carries $Stream-latest, nothing to roll back" 2 }
  if ($h.Count -gt 1) { Stop-Ic ("$($h.Count) images carry $Stream-latest; finish or re-run the promotion first:`n" + (($h | ForEach-Object { "  $($_.Name)" }) -join "`n")) 3 }
  $b = $h[0]
  $a = $images | Where-Object { $_.ExtId -ne $b.ExtId -and (Test-IcHas $_ $ids.Stream) -and -not (Test-IcHas $_ $ids.Revoked) } |
    Sort-Object Created -Descending | Select-Object -First 1
  if (-not $a) { Stop-Ic "no earlier verified, unrevoked image for $Stream to fall back to; $($b.Name) stays latest" }
  if (-not (Set-IcImageCategories $Conn $a.ExtId -Add $ids.Stream, $ids.Latest)) { Stop-Ic "could not tag $($a.Name); nothing changed, $($b.Name) is still latest" }
  if (-not (Set-IcImageCategories $Conn $b.ExtId -Add $ids.Revoked -Remove $ids.Latest)) {
    Write-IcLog $Conn "could not revoke $($b.Name); undoing the tag on $($a.Name)"
    if (-not (Set-IcImageCategories $Conn $a.ExtId -Remove $ids.Latest)) {
      Stop-Ic "two images carry $Stream-latest ($($a.Name) and $($b.Name)). Re-run the rollback of $Stream"
    }
    Stop-Ic "rollback failed; $($b.Name) is still latest"
  }
  Write-IcLog $Conn "rolled back $Stream on $($Conn.Base): $($a.Name) is latest, $($b.Name) is revoked"
  [pscustomobject]@{ Latest = $a.Name; Revoked = $b.Name }
}

# Delete an image that never passed verify (no image-stream tag).
function Remove-IcImage {
  param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Name)
  $n = Get-IcImageByName $Conn (Get-IcImages $Conn) $Name
  if ($n.Cats) {
    $streamCats = @(Get-IcList $Conn "/api/prism/$($Conn.PrismApi)/config/categories" "key eq '$($script:KeyStream)'" | ForEach-Object { $_.extId })
    if (@($n.Cats | Where-Object { $_ -in $streamCats })) { Stop-Ic "$Name carries an image-stream tag (it passed verify); not deleting it" }
  }
  $path = "/api/vmm/$($Conn.VmmApi)/content/images/$($n.ExtId)"
  $r = Invoke-IcApi $Conn GET $path
  if (-not (Test-IcOk $r)) { Stop-Ic "read ${Name}: $(Format-IcError $r)" }
  $d = Invoke-IcApi $Conn DELETE $path $null $r.ETag
  if (-not (Test-IcOk $d)) { Stop-Ic "delete ${Name}: $(Format-IcError $d)" }
  $task = if ($d.Json -and $d.Json.data -and $d.Json.data.PSObject.Properties['extId']) { $d.Json.data.extId } else { $null }
  if ($task -and -not (Wait-IcTask $Conn $task)) { Stop-Ic "delete task for $Name failed" }
  Write-IcLog $Conn "deleted $Name from $($Conn.Base)"
}

# Why a request got no HTTP answer, from the exception text (it differs by platform).
function Get-IcNoAnswer([string]$Text) {
  if ($Text -match 'No such host|Name or service not known|nodename nor servname|resolve') { return 'cannot resolve the host name (DNS)' }
  if ($Text -match 'refused') { return 'connection refused (wrong host or port, or Prism Central is down)' }
  if ($Text -match 'SSL|TLS|certificate') { return "TLS or certificate error: $Text (self-signed? set nutanix_insecure = true)" }
  if ($Text -match 'timed out|Timeout|canceled') { return 'timed out (firewall, proxy or wrong address)' }
  "no answer: $Text"
}

<#
.SYNOPSIS
  Is this Prism Central ready to build on? Twin of `image-channel.sh check`. Returns
  Ready (no fail) and Results (Status ok|warn|fail|skip, Name, Detail). Read-only apart from
  creating missing categories for each stream given. Connection parameters as New-IcConnection.
#>
function Test-IcReady {
  [CmdletBinding()]
  param([string[]]$VarFile, [string[]]$Streams = @(), [string]$ApiKey, [string]$Username, [string]$Password, [string]$ApiBase)
  $res = [System.Collections.Generic.List[object]]::new()
  $add = { param($st, $n, $d) $res.Add([pscustomobject]@{ status = $st; name = $n; detail = $d }) }
  $done = { [pscustomobject]@{ Ready = -not @($res | Where-Object status -eq 'fail'); Results = $res.ToArray() } }
  foreach ($s in $Streams) { Test-IcStream $s }
  foreach ($f in @($VarFile | Where-Object { $_ })) { if (-not (Test-Path -LiteralPath $f)) { & $add fail settings "cannot read var file $f"; return (& $done) } }
  $cluster = Get-IcVarValue $VarFile 'cluster_name'; $subnet = Get-IcVarValue $VarFile 'subnet_name'
  $connArgs = @{ VarFile = $VarFile }
  foreach ($k in 'ApiKey', 'Username', 'Password', 'ApiBase') { if ($PSBoundParameters.ContainsKey($k)) { $connArgs[$k] = $PSBoundParameters[$k] } }
  $missing = @()
  if (-not ($ApiBase -or $env:NUTANIX_API_BASE -or (Get-IcVarValue $VarFile 'nutanix_endpoint') -or $env:NUTANIX_ENDPOINT)) { $missing += 'nutanix_endpoint' }
  if (-not $cluster) { $missing += 'cluster_name' }
  if (-not $subnet) { $missing += 'subnet_name' }
  $hasCred = if ($PSBoundParameters.ContainsKey('ApiKey') -or $Username) { $ApiKey -or ($Username -and $Password) }
             else { $env:NUTANIX_API_KEY -or ($env:NUTANIX_USERNAME -and $env:NUTANIX_PASSWORD) }
  if (-not $hasCred) { $missing += 'NUTANIX_API_KEY (or NUTANIX_USERNAME/NUTANIX_PASSWORD)' }
  if ($missing) { & $add fail settings "not set: $($missing -join ', ')"; return (& $done) }
  & $add ok settings "endpoint, cluster ($cluster), subnet ($subnet) and credentials set"
  $created = [System.Collections.Generic.List[string]]::new()
  $conn = New-IcConnection @connArgs -Log { param($m) if ($m -match '^category .* ready$') { $created.Add($m) } }.GetNewClosure()
  $conn.Tries = 2; $conn.TimeoutSec = 20

  $r = Invoke-IcApi $conn GET "/api/prism/$($conn.PrismApi)/config/categories?`$limit=1"
  if ($r.Code -eq 0) { & $add fail reach "$($conn.Base): $(Get-IcNoAnswer $r.Text)"; return (& $done) }
  & $add ok reach "$($conn.Base) answers"
  if ($r.Code -eq 401) { & $add fail credentials 'Prism rejected the API key or password (HTTP 401)'; return (& $done) }

  $apiOk = $true; $denied = @()
  foreach ($a in @(@('categories', "/api/prism/$($conn.PrismApi)/config/categories"), @('images', "/api/vmm/$($conn.VmmApi)/content/images"),
                   @('clusters', "/api/clustermgmt/$($conn.ClusterApi)/config/clusters"), @('subnets', "/api/networking/$($conn.NetworkApi)/config/subnets"))) {
    $r = Invoke-IcApi $conn GET "$($a[1])?`$limit=1"
    if (Test-IcOk $r) { continue }
    $apiOk = $false
    switch ($r.Code) {
      403 { $denied += $a[0] }
      404 { & $add fail api "the v4 $($a[0]) API ($($a[1])) is not on this Prism Central" }
      default { & $add fail api "$($a[0]): $(Format-IcError $r)" }
    }
  }
  if ($denied) { & $add fail credentials "the account may not view $($denied -join ', ') (HTTP 403); it needs View on categories, images, clusters and subnets" }
  if (-not $apiOk) { return (& $done) }
  & $add ok credentials 'the account can view categories, images, clusters and subnets'
  & $add ok api 'v4 categories, images, clusters and subnets APIs answer'

  $cl = @(Get-IcList $conn "/api/clustermgmt/$($conn.ClusterApi)/config/clusters" | Where-Object { $_.name -ceq $cluster })
  $cid = $null
  switch ($cl.Count) {
    1 { $cid = $cl[0].extId; & $add ok cluster "$cluster found" }
    0 { & $add fail cluster "no cluster named '$cluster' (cluster_name in the var file)" }
    default { & $add fail cluster "$($cl.Count) clusters are named '$cluster'" }
  }
  $sn = @(Get-IcList $conn "/api/networking/$($conn.NetworkApi)/config/subnets" | Where-Object { $_.name -ceq $subnet })
  # Same subnet name on several clusters is normal; only the build cluster's counts.
  # (Kept as is when Prism doesn't say which cluster a subnet is on.)
  if ($sn.Count -gt 1 -and $cid) {
    $m = @($sn | Where-Object { $_.PSObject.Properties['clusterReference'] -and $_.clusterReference -eq $cid })
    if ($m) { $sn = $m }
  }
  $on = if ($cid) { " on $cluster" } else { '' }
  switch ($sn.Count) {
    1 { & $add ok subnet "$subnet found$on" }
    0 { & $add fail subnet "no subnet named '$subnet'$on (subnet_name in the var file)" }
    default { & $add fail subnet "$($sn.Count) subnets are named '$subnet'$on; rename one so the build picks the right network" }
  }

  $images = @(if ($Streams) { Get-IcImages $conn })
  foreach ($s in $Streams) {
    $created.Clear()
    try { $ids = Get-IcStreamIds $conn $s -Create }
    catch { & $add fail categories "${s}: $($_.Exception.Message) (the account needs Create Category)"; continue }
    if ($created.Count) { & $add ok categories "${s}: created $($created.Count) missing categories" } else { & $add ok categories "${s}: categories exist" }
    $h = @(Get-IcHolders $images $ids.Latest)
    if ($h.Count -gt 1) { & $add fail stream "${s}: $($h.Count) images carry $s-latest (an interrupted promote or rollback); re-run it" }
    elseif ($h.Count -eq 0) { & $add ok stream "${s}: no latest image yet" }
    else { & $add ok stream "${s}: latest is $($h[0].Name)" }
  }
  & $add skip download 'not checked: whether Prism Central can download base_image_url'
  & $add skip 'image update' 'not checked without changing an image: View/Update/Delete Image permission (first promote shows it)'
  & $done
}

# Ready mark (README, "Ready to build"): $OutDir/.ready/<hash>.json, written after a passing
# check. The hash covers endpoint, cluster, subnet and credentials, computed exactly as
# build.sh's ready_hash does, so build.sh, build.ps1 and the UI share one mark.
function Get-IcReadyHash {
  param([string[]]$VarFile, [string]$Username = $env:NUTANIX_USERNAME, [string]$Password = $env:NUTANIX_PASSWORD)
  $sb = [Text.StringBuilder]::new()
  foreach ($k in 'nutanix_endpoint', 'nutanix_port', 'nutanix_insecure', 'cluster_name', 'subnet_name') { [void]$sb.Append("$k=$(Get-IcVarValue $VarFile $k)`n") }
  [void]$sb.Append("endpoint=$env:NUTANIX_ENDPOINT`nbase=$env:NUTANIX_API_BASE`ncred=${Username}:$Password`n")
  $bytes = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($sb.ToString()))
  ([Convert]::ToHexString($bytes).ToLower()).Substring(0, 32)
}
function Get-IcReadyMark([string]$OutDir, [string]$Hash) {
  $f = Join-Path $OutDir ".ready/$Hash.json"
  if (Test-Path -LiteralPath $f) { try { return (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json) } catch { } }
  $null
}
function Save-IcReadyMark([string]$OutDir, [string]$Hash, [string[]]$Streams, $Results, [string]$Prism) {
  $dir = Join-Path $OutDir '.ready'
  New-Item -ItemType Directory -Force $dir | Out-Null
  [ordered]@{ checked = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); prism = "$Prism"; streams = @($Streams); results = @($Results) } |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $dir "$Hash.json")
}
function Remove-IcReadyMark([string]$OutDir, [string]$Hash) {
  Remove-Item -LiteralPath (Join-Path $OutDir ".ready/$Hash.json") -Force -ErrorAction SilentlyContinue
}

Export-ModuleMember -Function Test-IcStream, Get-IcVarValue, New-IcConnection, Initialize-IcStream, Get-IcLatest,
  Get-IcStreamImages, Get-IcStreams, Invoke-IcPromote, Invoke-IcRollback, Remove-IcImage, Test-IcReady,
  Get-IcReadyHash, Get-IcReadyMark, Save-IcReadyMark, Remove-IcReadyMark
