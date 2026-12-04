#!/usr/bin/env bash
# Image channel tags on Prism Central (v4 API). See README.md, "Image channels".
#
#   tools/image-channel.sh [--var-file FILE] latest   STREAM
#   tools/image-channel.sh [--var-file FILE] list     STREAM
#   tools/image-channel.sh [--var-file FILE] promote  STREAM IMAGE_NAME [--force]
#   tools/image-channel.sh [--var-file FILE] rollback STREAM
#   tools/image-channel.sh [--var-file FILE] ensure   STREAM
#   tools/image-channel.sh [--var-file FILE] delete   IMAGE_NAME
#
# Tags (Prism categories):
#   image-stream  = STREAM           the image passed verify for STREAM
#   image-channel = STREAM-latest    the one image to deploy
#   image-channel = STREAM-revoked   rolled back, never picked again unless forced
#
# Exit: 0 ok, 1 error (nothing half-done unless the message says so), 2 no image carries
# STREAM-latest, 3 several do (promotion in flight or interrupted: re-run it), 64 usage.
#
# Credentials from the environment, like build.sh: NUTANIX_API_KEY, or NUTANIX_USERNAME and
# NUTANIX_PASSWORD. Prism Central address from the var file (nutanix_endpoint, nutanix_port,
# nutanix_insecure) or NUTANIX_ENDPOINT. NUTANIX_API_BASE (e.g. http://127.0.0.1:9000)
# replaces scheme, host and port; the tests use it.
set -Eeuo pipefail

PRISM_API=${NTNX_PRISM_API:-v4.0}
VMM_API=${NTNX_VMM_API:-v4.0}
TASK_TIMEOUT=${IMAGE_CHANNEL_TASK_TIMEOUT:-600}
KEY_STREAM=image-stream
KEY_CHANNEL=image-channel

die() { printf 'image-channel: ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf 'image-channel: %s\n' "$*" >&2; }
usage() { sed -n '2,8p' "$0" >&2; exit 64; }
need() { command -v "$1" >/dev/null || die "$1 is required"; }
for t in curl jq; do need "$t"; done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

valid_stream() {
  [[ $1 =~ ^[a-z][a-z0-9]*[0-9]-[a-z0-9]+(-[a-z0-9]+)*$ && ${#1} -le 40 \
     && $1 != *-latest && $1 != *-revoked ]] \
    || die "stream '$1' is not valid: lowercase os+major, then profile, hyphen separated (rocky10-cis-l1), at most 40 characters, not ending in -latest or -revoked"
}

# --- connection --------------------------------------------------------------
var_file=""
if [[ ${1:-} == --var-file || ${1:-} == -var-file ]]; then var_file=$2; shift 2; fi
# var_value NAME: the value of NAME = "x" or NAME = x in the var file, if any.
var_value() {
  [[ -n $var_file ]] || return 0
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"?([^\"#[:space:]]+)\"?.*/\1/p" "$var_file" | tail -1
}
setup_connection() {
  [[ -z $var_file || -r $var_file ]] || die "cannot read var file $var_file"
  if [[ -n ${NUTANIX_API_BASE:-} ]]; then
    BASE=${NUTANIX_API_BASE%/}
  else
    local host port
    host=$(var_value nutanix_endpoint); host=${host:-${NUTANIX_ENDPOINT:-}}
    [[ -n $host ]] || die "no Prism Central address: set nutanix_endpoint in the var file or NUTANIX_ENDPOINT"
    port=$(var_value nutanix_port); port=${port:-9440}
    BASE="https://$host:$port"
  fi
  # Credentials go to curl through a private config file, not the command line.
  CURLCFG=$WORK/curl.cfg
  (umask 077; : > "$CURLCFG")
  esc() { sed 's/\\/\\\\/g; s/"/\\"/g' <<<"$1"; }
  if [[ -n ${NUTANIX_API_KEY:-} ]]; then
    printf 'header = "X-ntnx-api-key: %s"\n' "$(esc "$NUTANIX_API_KEY")" >> "$CURLCFG"
  elif [[ ${NUTANIX_USERNAME:-} == X-ntnx-api-key && -n ${NUTANIX_PASSWORD:-} ]]; then
    printf 'header = "X-ntnx-api-key: %s"\n' "$(esc "$NUTANIX_PASSWORD")" >> "$CURLCFG"
  elif [[ -n ${NUTANIX_USERNAME:-} && -n ${NUTANIX_PASSWORD:-} ]]; then
    printf 'user = "%s:%s"\n' "$(esc "$NUTANIX_USERNAME")" "$(esc "$NUTANIX_PASSWORD")" >> "$CURLCFG"
  else
    die "no credentials: set NUTANIX_API_KEY, or NUTANIX_USERNAME and NUTANIX_PASSWORD"
  fi
  [[ $(var_value nutanix_insecure) != true ]] || echo 'insecure' >> "$CURLCFG"
}

new_uuid() {
  if [[ -r /proc/sys/kernel/random/uuid ]]; then cat /proc/sys/kernel/random/uuid
  else uuidgen | tr '[:upper:]' '[:lower:]'; fi
}

# api METHOD PATH [JSON_BODY] [IF_MATCH]: sets CODE, BODY (file) and ETAG. Retries
# connection errors, 429 and 5xx three times. Never exits; callers check CODE.
api() {
  local method=$1 path=$2 data=${3:-} ifmatch=${4:-} try hdr
  BODY=$WORK/body.json; hdr=$WORK/headers.txt
  local args=(-sS -K "$CURLCFG" -X "$method" -o "$BODY" -D "$hdr" -w '%{http_code}'
              -H 'Accept: application/json' --connect-timeout 20 --max-time 120)
  [[ $method == GET ]] || args+=(-H "Ntnx-Request-Id: $(new_uuid)")
  [[ -z $data ]] || args+=(-H 'Content-Type: application/json' --data-binary "@$WORK/req.json")
  [[ -z $ifmatch ]] || args+=(-H "If-Match: $ifmatch")
  [[ -z $data ]] || printf '%s' "$data" > "$WORK/req.json"
  for try in 1 2 3 4; do
    : > "$BODY"
    CODE=$(curl "${args[@]}" "$BASE$path" 2>"$WORK/curl.err") || CODE=000
    [[ $CODE == 000 || $CODE == 429 || $CODE == 5?? ]] || break
    [[ $try == 4 ]] || sleep $((try * 2))
  done
  ETAG=$(sed -nE 's/^[Ee][Tt][Aa][Gg]:[[:space:]]*(.*)\r?$/\1/p' "$hdr" 2>/dev/null | tr -d '\r' | tail -1) || true
}
api_error() {
  local msg
  msg=$(jq -r '[.. | .message? // empty] | join("; ")' "$BODY" 2>/dev/null) || msg=""
  [[ $CODE != 000 ]] || msg=$(cat "$WORK/curl.err")
  case $CODE in
    401) msg="$msg (Prism rejected the credentials)" ;;
    403) msg="$msg (the account needs View/Create Category and View/Update/Delete Image)" ;;
  esac
  printf 'HTTP %s %s' "$CODE" "$msg"
}
ok() { [[ $CODE == 2?? ]]; }

# list_all PATH [FILTER]: every item of a v4 list, as one JSON array on stdout.
list_all() {
  local path=$1 filter=${2:-} pg=0 n out=$WORK/list.json q
  echo '[]' > "$out"
  while :; do
    q="\$limit=100&\$page=$pg"
    [[ -z $filter ]] || q+="&\$filter=$(jq -rn --arg f "$filter" '$f|@uri')"
    api GET "$path?$q"
    ok || die "GET $path: $(api_error)"
    n=$(jq '.data // [] | length' "$BODY")
    jq -s '.[0] + (.[1].data // [])' "$out" "$BODY" > "$out.tmp" && mv "$out.tmp" "$out"
    [[ $n -eq 100 ]] || break
    pg=$((pg + 1))
  done
  cat "$out"
}

wait_task() {
  local id=$1 waited=0 status
  while :; do
    api GET "/api/prism/$PRISM_API/config/tasks/$id"
    ok || { log "task $id: $(api_error)"; return 1; }
    status=$(jq -r '.data.status' "$BODY")
    case $status in
      SUCCEEDED) return 0 ;;
      FAILED|CANCELED|ABORTED)
        log "task $id $status: $(jq -r '[.data.errorMessages[]?.message] | join("; ")' "$BODY")"; return 1 ;;
    esac
    ((waited < TASK_TIMEOUT)) || { log "task $id still $status after ${TASK_TIMEOUT}s"; return 1; }
    sleep 2; waited=$((waited + 2))
  done
}

# --- categories --------------------------------------------------------------
# category_id KEY VALUE [create]: extId of KEY=VALUE, created if asked and missing.
category_id() {
  local key=$1 value=$2 create=${3:-} ids
  ids=$(list_all "/api/prism/$PRISM_API/config/categories" "key eq '$key'" \
        | jq -r --arg v "$value" '.[] | select(.value == $v) | .extId')
  if [[ -z $ids && -n $create ]]; then
    api POST "/api/prism/$PRISM_API/config/categories" \
      "$(jq -nc --arg k "$key" --arg v "$value" '{key: $k, value: $v, description: "Managed by rocky-packer tools/image-channel"}')"
    # A create that lost a race with another run fails; the re-list below finds its result.
    ok || log "create $key=$value: $(api_error), checking whether it exists now"
    ids=$(list_all "/api/prism/$PRISM_API/config/categories" "key eq '$key'" \
          | jq -r --arg v "$value" '.[] | select(.value == $v) | .extId')
    [[ -n $ids ]] || die "could not create category $key=$value"
    log "category $key=$value ready"
  fi
  [[ $(wc -l <<<"$ids") -le 1 ]] || die "Prism has several categories $key=$value; delete the duplicates"
  printf '%s' "$ids"
}

load_stream() {
  local stream=$1 create=${2:-}
  valid_stream "$stream"
  CAT_STREAM=$(category_id "$KEY_STREAM" "$stream" "$create")
  CAT_LATEST=$(category_id "$KEY_CHANNEL" "$stream-latest" "$create")
  CAT_REVOKED=$(category_id "$KEY_CHANNEL" "$stream-revoked" "$create")
}

# --- images ------------------------------------------------------------------
load_images() {
  list_all "/api/vmm/$VMM_API/content/images" \
    | jq '[.[] | {extId, name, createTime, cats: (.categoryExtIds // [])}]' > "$WORK/images.json"
}
# holders CAT_ID: name<TAB>extId<TAB>createTime of images carrying it, newest first.
holders() {
  [[ -n $1 ]] || return 0
  jq -r --arg c "$1" '[.[] | select(.cats | index($c))] | sort_by(.createTime) | reverse | .[] | [.name, .extId, .createTime] | @tsv' "$WORK/images.json"
}
image_by_name() {
  local rows
  rows=$(jq -r --arg n "$1" '.[] | select(.name == $n) | [.name, .extId, .createTime] | @tsv' "$WORK/images.json")
  [[ -n $rows ]] || die "no image named '$1' on $BASE"
  [[ $(wc -l <<<"$rows") -eq 1 ]] || die "several images are named '$1'; names must be unique"
  printf '%s' "$rows"
}
has_cat() { jq -e --arg i "$1" --arg c "$2" '.[] | select(.extId == $i) | .cats | index($c)' "$WORK/images.json" >/dev/null; }

# set_cats EXTID ADD REMOVE: one GET + PUT (If-Match) changing an image's categories, then
# wait for the task. ADD and REMOVE are space-separated extIds. Retries an ETag race.
set_cats() {
  local id=$1 add=$2 remove=$3 try body task
  for try in 1 2 3; do
    api GET "/api/vmm/$VMM_API/content/images/$id"
    ok || { log "read image $id: $(api_error)"; return 1; }
    [[ -n $ETAG ]] || { log "image $id: Prism sent no ETag"; return 1; }
    body=$(jq -c --arg add "$add" --arg rm "$remove" '
      .data | .categoryExtIds = (((.categoryExtIds // []) - ($rm | split(" ") | map(select(. != ""))))
                                 + ($add | split(" ") | map(select(. != ""))) | unique)' "$BODY")
    if jq -e --argjson b "$body" '(.data.categoryExtIds // [] | sort) == ($b.categoryExtIds | sort)' "$BODY" >/dev/null; then
      return 0
    fi
    api PUT "/api/vmm/$VMM_API/content/images/$id" "$body" "$ETAG"
    if [[ $CODE == 412 ]]; then log "image $id changed underneath us, retrying"; continue; fi
    ok || { log "update image $id: $(api_error)"; return 1; }
    task=$(jq -r '.data.extId // empty' "$BODY")
    [[ -n $task ]] || return 0
    wait_task "$task" && return 0
    [[ $try == 3 ]] || log "retrying image $id"
  done
  return 1
}

# --- commands ----------------------------------------------------------------
cmd_ensure() { load_stream "$1" create; log "categories for $1 exist on $BASE"; }

cmd_latest() {
  local stream=$1 rows n
  load_stream "$stream"
  [[ -n $CAT_LATEST ]] || { log "no image carries $KEY_CHANNEL=$stream-latest on $BASE (category not created yet)"; exit 2; }
  load_images
  rows=$(holders "$CAT_LATEST")
  n=$(grep -c . <<<"$rows" || true)
  case $n in
    0) log "no image carries $KEY_CHANNEL=$stream-latest on $BASE"; exit 2 ;;
    1) cut -f1,2 <<<"$rows" ;;
    *) log "$n images carry $KEY_CHANNEL=$stream-latest on $BASE (promotion in flight or interrupted; re-run it):"
       cut -f1 <<<"$rows" | sed 's/^/  /' >&2; exit 3 ;;
  esac
}

cmd_list() {
  local stream=$1
  load_stream "$stream"
  load_images
  printf 'STATE\tCREATED\tNAME\n'
  jq -r --arg s "$CAT_STREAM" --arg l "$CAT_LATEST" --arg r "$CAT_REVOKED" '
    [.[] | select(($s != "" and (.cats | index($s))) or ($l != "" and (.cats | index($l))) or ($r != "" and (.cats | index($r))))]
    | sort_by(.createTime) | reverse | .[]
    | [ (if ($l != "" and (.cats | index($l))) then "latest"
         elif ($r != "" and (.cats | index($r))) then "revoked" else "verified" end),
        .createTime, .name ] | @tsv' "$WORK/images.json"
}

cmd_promote() {
  local stream=$1 name=$2 force=${3:-} row id created newer others c failed=""
  load_stream "$stream" create
  load_images
  row=$(image_by_name "$name"); id=$(cut -f2 <<<"$row"); created=$(cut -f3 <<<"$row")
  local foreign
  foreign=$(list_all "/api/prism/$PRISM_API/config/categories" "key eq '$KEY_STREAM'" \
    | jq -r --arg s "$stream" --argjson cats "$(jq -c --arg i "$id" '.[] | select(.extId == $i) | .cats' "$WORK/images.json")" \
        '.[] | select(.value != $s and (.extId as $e | $cats | index($e))) | .value')
  [[ -z $foreign ]] || die "$name belongs to stream $(paste -sd, <<<"$foreign"), not $stream"
  if has_cat "$id" "$CAT_REVOKED" && [[ $force != --force ]]; then
    die "$name was revoked by a rollback; pass --force to promote it again"
  fi
  newer=$(jq -r --arg s "$CAT_STREAM" --arg r "$CAT_REVOKED" --arg id "$id" --arg t "$created" '
    .[] | select(.extId != $id and (.cats | index($s)) and ((.cats | index($r)) | not) and .createTime > $t) | .name' "$WORK/images.json")
  [[ -z $newer ]] || die "a newer verified image exists for $stream: $(paste -sd, <<<"$newer"). Promote that one, or roll it back first"
  others=$(holders "$CAT_LATEST" | awk -F'\t' -v id="$id" '$2 != id {print $2 "\t" $1}')
  # What step 1 adds, so a failed step 2 can take exactly that back off.
  local undo="$CAT_LATEST"
  has_cat "$id" "$CAT_STREAM" || undo+=" $CAT_STREAM"
  if [[ -z $others ]] && has_cat "$id" "$CAT_LATEST" && has_cat "$id" "$CAT_STREAM" && ! has_cat "$id" "$CAT_REVOKED"; then
    log "$name is already $stream-latest on $BASE, nothing to do"; return 0
  fi
  # 1. Tag the new image first. If this fails nothing has changed.
  set_cats "$id" "$CAT_STREAM $CAT_LATEST" "$CAT_REVOKED" \
    || die "could not tag $name as $stream-latest; nothing changed${others:+, $(cut -f2 <<<"$others" | paste -sd, -) is still latest}"
  # 2. Untag the old one(s).
  while IFS=$'\t' read -r c cname; do
    [[ -n $c ]] || continue
    set_cats "$c" "" "$CAT_LATEST" || failed+=" $cname"
  done <<<"$others"
  if [[ -n $failed ]]; then
    log "could not remove $stream-latest from:$failed; undoing the tag on $name"
    set_cats "$id" "" "$undo" \
      || die "two images carry $stream-latest ($name and$failed). Re-run: $0 promote $stream $name"
    die "promotion of $name failed; $failed is still $stream-latest"
  fi
  log "$name is now $stream-latest on $BASE"
}

cmd_rollback() {
  local stream=$1 rows n bname bid aname aid
  load_stream "$stream" create
  load_images
  rows=$(holders "$CAT_LATEST"); n=$(grep -c . <<<"$rows" || true)
  [[ $n -ne 0 ]] || { log "no image carries $stream-latest, nothing to roll back"; exit 2; }
  if [[ $n -gt 1 ]]; then
    log "$n images carry $stream-latest; finish or re-run the promotion first:"; cut -f1 <<<"$rows" | sed 's/^/  /' >&2; exit 3
  fi
  bname=$(cut -f1 <<<"$rows"); bid=$(cut -f2 <<<"$rows")
  read -r aname aid < <(jq -r --arg s "$CAT_STREAM" --arg r "$CAT_REVOKED" --arg b "$bid" '
    [.[] | select(.extId != $b and (.cats | index($s)) and ((.cats | index($r)) | not))]
    | sort_by(.createTime) | last // empty | [.name, .extId] | @tsv' "$WORK/images.json") || true
  [[ -n ${aid:-} ]] || die "no earlier verified, unrevoked image for $stream to fall back to; $bname stays latest"
  set_cats "$aid" "$CAT_STREAM $CAT_LATEST" "" || die "could not tag $aname; nothing changed, $bname is still latest"
  if ! set_cats "$bid" "$CAT_REVOKED" "$CAT_LATEST"; then
    log "could not revoke $bname; undoing the tag on $aname"
    set_cats "$aid" "" "$CAT_LATEST" \
      || die "two images carry $stream-latest ($aname and $bname). Re-run: $0 rollback $stream"
    die "rollback failed; $bname is still latest"
  fi
  log "rolled back $stream on $BASE: $aname is latest, $bname is revoked"
}

cmd_delete() {
  local name=$1 row id
  load_images
  row=$(image_by_name "$name"); id=$(cut -f2 <<<"$row")
  if [[ -n $(jq -r --arg i "$id" '.[] | select(.extId == $i) | .cats[]' "$WORK/images.json") ]]; then
    # Only unverified images are deleted here: anything tagged passed verify once.
    local tagged
    tagged=$(list_all "/api/prism/$PRISM_API/config/categories" "key eq '$KEY_STREAM'" | jq -r '.[].extId')
    for c in $tagged; do has_cat "$id" "$c" && die "$name carries an image-stream tag (it passed verify); not deleting it"; done
  fi
  api GET "/api/vmm/$VMM_API/content/images/$id"
  ok || die "read $name: $(api_error)"
  api DELETE "/api/vmm/$VMM_API/content/images/$id" "" "$ETAG"
  ok || die "delete $name: $(api_error)"
  local task; task=$(jq -r '.data.extId // empty' "$BODY")
  [[ -z $task ]] || wait_task "$task" || die "delete task for $name failed"
  log "deleted $name from $BASE"
}

cmd=${1:-}; shift || true
case $cmd in
  latest|list|ensure|rollback) [[ $# -eq 1 ]] || usage ;;
  promote) [[ $# -eq 2 || ( $# -eq 3 && $3 == --force ) ]] || usage ;;
  delete) [[ $# -eq 1 ]] || usage ;;
  *) usage ;;
esac
setup_connection
"cmd_$cmd" "$@"
