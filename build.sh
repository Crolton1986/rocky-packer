#!/usr/bin/env bash
# Build, publish and verify a CIS image on Nutanix AHV (Rocky Linux 10 by default; distros/).
#
#   ./build.sh [-var-file FILE]... [--skip-verify] [--verify-only IMAGE_NAME] [--no-promote] [--keep-failed]
#   ./build.sh -var-file FILE --check   # is this Prism Central ready? (also runs before a build)
#   CIS_LEVEL=2 ./build.sh ...   # overrides cis_level from the var file
#   ./build.sh --lint      # fmt, validate, shellcheck and tests only; no Nutanix access needed
#   ./build.sh -var-file FILE --rollback STREAM   # move STREAM-latest back one image
#   --run-id ID: name of this run's history folder, output/runs/ID (default: UTC timestamp)
#   -var-file may be given twice, an environment file and an image setup file; the later wins.
#
# After verify passes the image is promoted: tagged STREAM-latest (README, "Image channels").
# Needs: bash, curl, gpg, jq, ssh-keygen, unzip, sha256sum. Credentials come from the
# environment: NUTANIX_API_KEY (service account) or NUTANIX_USERNAME and NUTANIX_PASSWORD.
# The Prism Central address goes in the var file (nutanix_endpoint) or NUTANIX_ENDPOINT.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OUT=${OUTPUT_DIR:-$ROOT/output}
TOOLS=$ROOT/.tools
HASHICORP_FPR=C874011F0AB405110D02105534365D9472D7468F  # HashiCorp security key

STEP="starting up"
log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n       while: %s\n' "$*" "$STEP" >&2; exit 1; }
# step TEXT: record what the script is doing, so a failure can say where it stopped.
step() { STEP=$*; printf -- '--> %s\n' "$*" >&2; }
# Any command that fails outside run_packer reports its line, command and the current step.
trap 'printf "ERROR: line %s: %s (exit %s)\n       while: %s\n" "$LINENO" "$BASH_COMMAND" "$?" "$STEP" >&2' ERR
need() { command -v "$1" >/dev/null || die "$1 is required"; }

var_files=(); check_only=false; skip_verify=false; verify_only=""; lint=false; promote=true; keep_failed=false
stream_arg=""; rollback=""; run_id=""
while [[ $# -gt 0 ]]; do
  case $1 in
    -var-file|--var-file) [[ -f ${2:-} ]] || die "var file not found: ${2:-}"
                          var_files+=("$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"); shift 2 ;;
    --skip-verify) skip_verify=true; shift ;;
    --verify-only) verify_only=$2; shift 2 ;;
    --lint) lint=true; shift ;;
    --no-promote) promote=false; shift ;;
    --keep-failed) keep_failed=true; shift ;;
    --stream) stream_arg=$2; shift 2 ;;
    --rollback) rollback=$2; shift 2 ;;
    --run-id) run_id=$2; shift 2 ;;
    --check) check_only=true; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done
for t in curl gpg jq ssh-keygen unzip sha256sum; do need "$t"; done
CHANNEL=$ROOT/tools/image-channel.sh

# Service accounts authenticate with an API key. The Nutanix plugin takes it as the
# password with the fixed username X-ntnx-api-key.
if [[ -n ${NUTANIX_API_KEY:-} ]]; then
  [[ -z ${NUTANIX_PASSWORD:-} ]] || die "set NUTANIX_API_KEY or NUTANIX_PASSWORD, not both"
  export NUTANIX_USERNAME=X-ntnx-api-key NUTANIX_PASSWORD=$NUTANIX_API_KEY
fi

WORK=$(mktemp -d)
# Packer gets each var file; the scripts and tools read one merged copy (last value wins).
var_file=""; VAR_ARGS=()
if [[ ${#var_files[@]} -gt 0 ]]; then
  var_file=$WORK/vars.pkrvars.hcl
  for f in "${var_files[@]}"; do VAR_ARGS+=(-var-file="$f"); cat "$f"; echo; done > "$var_file"
fi
# var NAME: the last value of NAME in the var file(s), quotes stripped; empty if unset.
var() { [[ -z $var_file ]] || sed -nE "s/^[[:space:]]*${1}[[:space:]]*=[[:space:]]*\"?([^\"#[:space:]]+)\"?.*/\1/p" "$var_file" | tail -1; }
# The distro to build (README, "Distros"): distros/<distro>.json says where its base image comes
# from, which key signs it, its repo files and its SCAP content.
DISTRO=$(var distro); DISTRO=${DISTRO:-rocky10}
[[ $DISTRO =~ ^[a-z][a-z0-9]*$ && -f $ROOT/distros/$DISTRO.json ]] \
  || { rm -rf "$WORK"; die "distro = \"$DISTRO\" in the var file, but there is no distros/$DISTRO.json (have: $(cd "$ROOT/distros" && ls ./*.json | sed 's|^\./||; s|\.json$||' | LC_ALL=C sort | paste -sd' ' -))"; }
# def FILTER: a value from the distro definition.
def() { jq -r "$1 // empty" "$ROOT/distros/$DISTRO.json"; }
# For messages a person copies: the var file option(s) as they were given.
VAR_HINT=$(for f in ${var_files[@]+"${var_files[@]}"}; do printf -- '--var-file %q ' "$f"; done)
READY_MARK=""
BUILT_IMAGE=""; VERIFYING=false; PROMOTED=""; VERIFY_STATE="not run"; DELETED=""
RUN_DIR=""; STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ); IMAGE_STREAM=""; IMAGE_NAME=""
# channel ARGS...: run tools/image-channel.sh against the same Prism Central as Packer.
channel() { "$CHANNEL" ${var_file:+--var-file "$var_file"} "$@"; }

# Readiness of this Prism Central (README, "Ready to build"): checked once, then remembered in
# $OUT/.ready/<hash>.json. The hash covers the endpoint, cluster, subnet and credentials, so
# changing any of them checks again; so does --check, and any failed run after the check.
ready_hash() {
  local k
  { for k in nutanix_endpoint nutanix_port nutanix_insecure cluster_name subnet_name; do
      printf '%s=%s\n' "$k" "$([[ -z $var_file ]] || sed -nE "s/^[[:space:]]*${k}[[:space:]]*=[[:space:]]*\"?([^\"#[:space:]]+)\"?.*/\1/p" "$var_file" | tail -1)"
    done
    printf 'endpoint=%s\nbase=%s\ncred=%s:%s\n' "${NUTANIX_ENDPOINT:-}" "${NUTANIX_API_BASE:-}" "${NUTANIX_USERNAME:-}" "${NUTANIX_PASSWORD:-}"
  } | sha256sum | cut -c1-32
}
# ensure_ready STREAM [force]: use the ready mark, or run the check and write one.
ensure_ready() {
  local stream=$1 force=${2:-} mark
  mark=$OUT/.ready/$(ready_hash).json
  if [[ -z $force && -f $mark ]]; then
    if jq -e --arg s "$stream" '.streams | index($s)' "$mark" >/dev/null; then
      log "Prism Central ready (checked $(jq -r .checked "$mark"); ./build.sh --check to check again)"
    else
      step "creating the categories for stream $stream"
      channel ensure "$stream" || die "could not create the categories for $stream (the account needs Create Category)"
      jq --arg s "$stream" '.streams += [$s]' "$mark" > "$mark.tmp" && mv "$mark.tmp" "$mark"
    fi
    READY_MARK=$mark
    return 0
  fi
  step "checking Prism Central is ready to build on"
  mkdir -p "$OUT/.ready"
  rm -f "$mark"
  local rc=0
  channel check --json "$stream" > "$WORK/check.json" || rc=$?
  jq -e 'type == "array"' "$WORK/check.json" >/dev/null 2>&1 || die "the readiness check did not run (see above)"
  jq -r '.[] | "  \(.status | . + (" " * (5 - length)))  \(.name | . + (" " * (12 - length)))  \(.detail)"' "$WORK/check.json" >&2
  [[ $rc -eq 0 ]] || die "Prism Central is not ready to build on: fix the fail lines above, then run again (./build.sh ${VAR_HINT}--check checks without building)"
  jq --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$stream" \
    --arg p "$( [[ -z $var_file ]] || sed -nE 's/^[[:space:]]*nutanix_endpoint[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$var_file" | tail -1)" \
    '{checked: $t, prism: $p, streams: [$s], results: .}' "$WORK/check.json" > "$mark"
  READY_MARK=$mark
  log "Prism Central ready; remembered in $mark"
}
# A build that published an image and then failed verify (or was stopped during it) deletes
# that image, so only verified images stay in Prism. --keep-failed keeps it for debugging.
on_exit() {
  local rc=$?
  if [[ $rc -ne 0 && $VERIFYING == true && -n $BUILT_IMAGE ]]; then
    VERIFY_STATE=failed
    if [[ $keep_failed == true ]]; then
      DELETED="no (--keep-failed)"; log "kept $BUILT_IMAGE, which did not pass verify (--keep-failed)"
    elif channel delete "$BUILT_IMAGE"; then
      DELETED=yes; log "deleted $BUILT_IMAGE, which did not pass verify"
    else
      DELETED=failed; log "could not delete $BUILT_IMAGE; remove it in Prism (Images) or with: tools/image-channel.sh delete $BUILT_IMAGE"
    fi
  fi
  # A failed run checks again next time: something about Prism may have changed.
  [[ $rc -eq 0 || -z $READY_MARK ]] || rm -f "$READY_MARK"
  [[ -z $RUN_DIR ]] || write_run_record "$rc"
  rm -rf "$WORK" "$OUT/.keys"
  exit "$rc"
}

# History for people and the local UI: output/runs/<id>/ keeps build.log (everything this
# run printed), run.txt (one key=value per line) and copies of build-info and verify results.
start_run() {
  RUN_ID=${run_id:-$(date -u +%Y%m%d-%H%M%S)}
  [[ $RUN_ID =~ ^[A-Za-z0-9._-]+$ ]] || die "--run-id may only use letters, digits, '.', '_' and '-'"
  RUN_DIR=$OUT/runs/$RUN_ID
  mkdir -p "$RUN_DIR"
  exec > >(tee -a "$RUN_DIR/build.log") 2>&1
  log "run $RUN_ID, history in $RUN_DIR"
}
write_run_record() {
  local rc=$1 prism=""
  [[ -z $var_file ]] || prism=$(sed -nE 's/^[[:space:]]*nutanix_endpoint[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$var_file" | tail -1)
  {
    echo "run_id=$RUN_ID"
    echo "started=$STARTED"
    echo "finished=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "result=$([[ $rc -eq 0 ]] && echo passed || echo failed)"
    [[ $rc -eq 0 ]] || echo "failed_step=$STEP"
    echo "mode=$(if [[ -n $verify_only ]]; then echo verify-only; else echo build; fi)"
    echo "prism=${prism:-${NUTANIX_ENDPOINT:-}}"
    echo "cis_level=${CIS_LEVEL:-}"
    echo "image_name=${IMAGE_NAME:-}"
    echo "image_stream=$IMAGE_STREAM"
    echo "verify=$VERIFY_STATE"
    echo "promoted=$PROMOTED"
    [[ -z $DELETED ]] || echo "deleted=$DELETED"
  } > "$RUN_DIR/run.txt"
  [[ ! -f $OUT/build-info.txt || $rc -ne 0 ]] || cp "$OUT/build-info.txt" "$RUN_DIR/"
  [[ $VERIFY_STATE == passed || $VERIFY_STATE == failed ]] || return 0
  for c in clone_a clone_b; do
    [[ ! -f $OUT/verify/$c/checks.txt ]] || { mkdir -p "$RUN_DIR/verify/$c"; cp "$OUT/verify/$c/checks.txt" "$OUT/verify/$c/result" "$RUN_DIR/verify/$c/" 2>/dev/null || true; }
  done
}
trap on_exit EXIT

# explain_failure WHAT RC LOGFILE: say what failed, the last Packer step reached, the
# error lines, and the Nutanix permission or setting that usually causes them.
explain_failure() {
  local what=$1 rc=$2 file=$3 last errs hint=""
  last=$(grep -E '==> [A-Za-z0-9_.-]+: ' "$file" | grep -Eiv 'unable|error|denied|fail' | tail -1 | sed -E 's/^[^=]*==> //') || true
  errs=$(grep -Ei 'error|denied|fail|unable|timeout|refused|x509|unauthor|forbidden|not found|rate limit' "$file" | tail -8) || true
  {
    printf '\nERROR: %s failed (exit %s)\n' "$what" "$rc"
    [[ -z $last ]] || printf '  last Packer step: %s\n' "$last"
    [[ -z $errs ]] || printf '  error output:\n%s\n' "$(sed 's/^/    /' <<<"$errs")"
    if grep -qE 'ACCESS_DENIED|No permission' "$file"; then
      case $last in
        *'Creating Packer Builder virtual machine'*) hint="needs Create Virtual Machine, plus View on the cluster, subnet and the base image." ;;
        *[Ii]mage*|*[Uu]pload*|*[Dd]ownload*) hint="needs Create/Update Image (and View Image) on Prism Central." ;;
        *'Power'*|*'power'*) hint="needs Update Virtual Machine Power State." ;;
        *[Dd]elete*|*'Destroy'*|*'Clean'*) hint="needs Delete Virtual Machine / Delete Image." ;;
        *) hint="needs a role granting the permission for that operation." ;;
      esac
      printf '  hint: Prism denied access. "%s" %s\n' "${last:-$what}" "$hint"
      printf '        Check the user/service account role and that it covers this cluster and project.\n'
    fi
    grep -qE 'api\.github\.com|github\.com/.*plugin' "$file" && printf '  hint: Packer could not download its Nutanix plugin from GitHub. Check proxy/firewall access to github.com and api.github.com (rate limits or a 403 also show up here). If it says "rate limit", wait for the reset it names or set PACKER_GITHUB_API_TOKEN to a GitHub token (no scopes needed).\n'
    grep -qEi '\b401\b|unauthorized|authentication failed|invalid credentials' "$file" && printf '  hint: Prism rejected the credentials. Check NUTANIX_API_KEY, or NUTANIX_USERNAME and NUTANIX_PASSWORD.\n'
    grep -qE 'x509|certificate' "$file" && printf '  hint: TLS certificate problem talking to Prism Central. For a self-signed cert set nutanix_insecure = true in the var file.\n'
    grep -qE 'no such host|connection refused|i/o timeout|dial tcp' "$file" && printf '  hint: cannot reach Prism Central. Check nutanix_endpoint/NUTANIX_ENDPOINT, DNS, VPN and port 9440.\n'
    grep -qE 'Timeout waiting for SSH' "$file" && printf '  hint: the VM booted but SSH never answered. Check the subnet has DHCP and this host can route to it.\n'
    printf '  while: %s\n' "$STEP"
  } >&2
}

# run_packer DESCRIPTION ARGS...: run Packer, keep a copy of its output, explain failures.
run_packer() {
  local what=$1 out; shift
  step "$what"
  out=$(mktemp "$WORK/packer-XXXXXX.log")
  local rc=0
  "$PACKER" "$@" 2>&1 | tee "$out" && return 0 || rc=${PIPESTATUS[0]}
  explain_failure "packer $1 ($what)" "$rc" "$out"
  mkdir -p "$OUT" && cp "$out" "$OUT/last-packer-failure.log" 2>/dev/null \
    && printf '  saved copy: %s\n' "$OUT/last-packer-failure.log" >&2
  exit 1
}

# gpg_verify KEYFILE FINGERPRINT SIG DATA: good signature from that exact primary key.
gpg_verify() {
  local home=$WORK/gnupg-$RANDOM
  mkdir -m 700 "$home"
  gpg --homedir "$home" --batch -q --import "$1" 2>/dev/null
  local status
  status=$(gpg --homedir "$home" --batch --status-fd 1 --verify "$3" "$4" 2>/dev/null) || return 1
  [[ $(awk '$2 == "VALIDSIG" {print $NF}' <<<"$status") == "$2" ]]
}

# The templates ask for the newest Nutanix plugin ('>= floor'). An exact pin or upper bound in the
# working tree (for example a leftover local edit) silently builds with an old plugin, and
# plugin 1.2.0 failed VM creation where the current one works. Refuse unless told otherwise.
check_plugin_constraint() {
  [[ -z ${ALLOW_PLUGIN_PIN:-} ]] || return 0
  local t v
  for t in build verify; do
    v=$(sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$ROOT/packer/$t/plugins.pkr.hcl" | head -1)
    [[ -z $v || $v =~ ^\>=[[:space:]]*[0-9] ]] \
      || die "packer/$t/plugins.pkr.hcl pins the Nutanix plugin to '$v', so builds will not use the newest release. Restore it with: git diff packer/ ; git checkout -- packer/   (set ALLOW_PLUGIN_PIN=1 to build with a pin on purpose)"
  done
}

# Files that run on the builder VM must use LF. A CRLF checkout breaks bash mid-build with
# ": invalid option name", so stop early and say how to fix it.
check_line_endings() {
  local bad
  bad=$(cd "$ROOT" && grep -rlI $'\r' scripts hooks scap cloud-init packer 2>/dev/null | head -10 || true)
  [[ -z $bad ]] || die "CRLF line endings in files that run on Linux:
$bad
Fix: git pull (needs .gitattributes), then: git checkout -- scripts hooks scap cloud-init packer"
}

# enable_hooks with no hooks/*.sh fails inside the builder VM minutes in (50-hooks.sh), so
# stop before anything starts. hooks/ ships only *.example files.
check_hooks() {
  local on hooks
  [[ -n $var_file ]] || return 0
  on=$(sed -nE 's/^[[:space:]]*enable_hooks[[:space:]]*=[[:space:]]*"?([a-z]+)"?.*/\1/p' "$var_file" | tail -1)
  [[ $on == true ]] || return 0
  hooks=$(find "$ROOT/hooks" -maxdepth 1 -name '*.sh' -type f 2>/dev/null | head -1)
  [[ -n $hooks ]] || die "enable_hooks = true but hooks/ has no *.sh files (only examples). Copy one, e.g. cp hooks/10-site-ca.sh.example hooks/10-site-ca.sh, or set enable_hooks = false"
}

log_plugin_version() {
  log "Nutanix plugin: $("$PACKER" plugins installed 2>/dev/null | grep -i nutanix | xargs -n1 basename 2>/dev/null | paste -sd, - || true)"
}

ensure_packer() {
  local latest current="" os arch zip base
  step "checking the latest Packer version (checkpoint-api.hashicorp.com)"
  latest=$(curl -fsS https://checkpoint-api.hashicorp.com/v1/check/packer \
    | grep -oE '"current_version":"[^"]+"' | cut -d'"' -f4)
  [[ -n $latest ]] || die "could not read the current Packer version"
  for p in packer "$TOOLS/packer"; do
    if command -v "$p" >/dev/null && [[ $("$p" version | head -1) == "Packer v$latest" ]]; then
      PACKER=$(command -v "$p"); log "Packer $latest ($PACKER)"; return
    fi
  done
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  case $(uname -m) in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) die "unsupported arch" ;; esac
  base=https://releases.hashicorp.com/packer/$latest
  zip=packer_${latest}_${os}_${arch}.zip
  step "downloading Packer $latest from releases.hashicorp.com"
  curl -fsSL -o "$WORK/$zip" "$base/$zip"
  curl -fsSL -o "$WORK/SHA256SUMS" "$base/packer_${latest}_SHA256SUMS"
  curl -fsSL -o "$WORK/SHA256SUMS.sig" "$base/packer_${latest}_SHA256SUMS.sig"
  step "verifying the Packer download signature and checksum"
  gpg_verify "$ROOT/keys/hashicorp.asc" "$HASHICORP_FPR" "$WORK/SHA256SUMS.sig" "$WORK/SHA256SUMS" \
    || die "Packer SHA256SUMS signature check failed"
  (cd "$WORK" && grep " $zip\$" SHA256SUMS | sha256sum -c --quiet -) || die "Packer checksum mismatch"
  mkdir -p "$TOOLS" && unzip -oq "$WORK/$zip" packer -d "$TOOLS"
  PACKER=$TOOLS/packer
  current=$("$PACKER" version | head -1); log "$current ($PACKER)"
}

# A distro that has a definition but no build path yet stops here, before anything starts.
check_distro() {
  [[ $(def .supported) == true ]] \
    || die "$(def .label) (distro = \"$DISTRO\") is not built yet; see README, \"Distros\". Pick another distro in the image setup."
}

# Newest base image of the distro, its checksum signed by the distro's key (distros/<distro>.json).
resolve_base() {
  local dir env name sum minor sumfile sigfile label
  label=$(def .label); env=$(def .base.dir_url_env)
  dir=$(def .base.dir_url); [[ -z $env || -z ${!env:-} ]] || dir=${!env}
  step "finding the newest $label base image at $dir"
  name=$(curl -fsS "$dir/" | grep -oE "$(def .base.file_regex)\"" | tr -d '"' | sort -uV | tail -1)
  [[ -n $name ]] || die "no image matching $(def .base.file_regex) at $dir"
  sumfile=$(def .base.checksum_file); sumfile=${sumfile//\{file\}/$name}
  sigfile=$(def .base.signature_file); sigfile=${sigfile//\{file\}/$name}
  step "downloading and verifying the signed checksum for $name"
  curl -fsS -o "$WORK/CHECKSUM" "$dir/$sumfile"
  curl -fsS -o "$WORK/CHECKSUM.asc" "$dir/$sigfile"
  gpg_verify "$ROOT/$(def .base.key)" "$(def .base.fingerprint)" "$WORK/CHECKSUM.asc" "$WORK/CHECKSUM" \
    || die "$sumfile did not verify against the $label key ($(def .base.key))"
  case $(def .base.checksum_format) in
    bsd) sum=$(awk -v n="($name)" '$1 == "SHA256" && $2 == n {print $4}' "$WORK/CHECKSUM") ;;
    gnu) sum=$(awk -v n="$name" '$2 == n || $2 == "*" n {print $1}' "$WORK/CHECKSUM") ;;
    *) die "distros/$DISTRO.json: checksum_format must be bsd or gnu" ;;
  esac
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "no SHA256 for $name in $sumfile"
  minor=$(grep -oE "$(def .base.minor_regex)" <<<"$name" | head -1)
  [[ -n $minor ]] || die "no release matching $(def .base.minor_regex) in $name"
  BASE_NAME=$name
  BASE_URL=$dir/$name
  BASE_SHA=$sum
  OS_MINOR=$minor
  log "base $name (sha256 $sum, signature OK)"
}

# CIS_LEVEL in the environment (set by the Jenkins parameter) beats the var file.
LEVEL_ARGS=()
if [[ -n ${CIS_LEVEL:-} ]]; then
  [[ $CIS_LEVEL == 1 || $CIS_LEVEL == 2 ]] || die "CIS_LEVEL must be 1 or 2"
  LEVEL_ARGS=(-var "cis_level=$CIS_LEVEL")
fi

make_key() {
  step "generating a throwaway SSH build key in $OUT/.keys"
  mkdir -p "$OUT/.keys"
  rm -f "$OUT/.keys/build_ed25519"*
  ssh-keygen -q -t ed25519 -N '' -C rocky-packer-build -f "$OUT/.keys/build_ed25519"
  KEY_ARGS=(-var "ssh_private_key_file=$OUT/.keys/build_ed25519"
            -var "ssh_public_key=$(cat "$OUT/.keys/build_ed25519.pub")")
}

run_build() {
  local now date time; now=$(date -u +%Y%m%d-%H%M); date=${now%-*}; time=${now#*-}
  run_packer "installing Packer plugins for the build template" init -upgrade "$ROOT/packer/build"
  log_plugin_version
  rm -rf "$OUT/build"
  run_packer "building the image (create builder VM, provision, CIS hardening, publish to Prism image service)" build -timestamp-ui ${VAR_ARGS[@]+"${VAR_ARGS[@]}"} "${KEY_ARGS[@]}" ${LEVEL_ARGS[@]+"${LEVEL_ARGS[@]}"} \
    -var "output_dir=$OUT" -var "base_image_url=$BASE_URL" -var "base_image_sha256=$BASE_SHA" \
    -var "distro=$DISTRO" -var "os_minor=$OS_MINOR" -var "image_date=$date" -var "image_time=$time" "$ROOT/packer/build"
  IMAGE_NAME=$(grep -oE '"image_name": *"[^"]+"' "$OUT/packer-manifest.json" | tail -1 | cut -d'"' -f4)
  [[ -n $IMAGE_NAME ]] || die "image name not found in packer-manifest.json"
  BUILT_IMAGE=$IMAGE_NAME
  IMAGE_STREAM=$(jq -r '.builds[-1].custom_data.image_stream // empty' "$OUT/packer-manifest.json")
  [[ -n $IMAGE_STREAM ]] || die "image_stream not found in packer-manifest.json"
  log "published $IMAGE_NAME (stream $IMAGE_STREAM)"
}

# Stream for --verify-only, where there is no fresh manifest: --stream, else image_stream from
# the var file, else the distro's default (distros/<distro>.json), as packer/build does.
default_stream() {
  local s level
  [[ -z $stream_arg ]] || { printf '%s' "$stream_arg"; return; }
  level=${CIS_LEVEL:-}
  [[ -n $level || -z $var_file ]] || level=$(sed -nE 's/^[[:space:]]*cis_level[[:space:]]*=[[:space:]]*([12]).*/\1/p' "$var_file" | tail -1)
  [[ -z $var_file ]] || s=$(sed -nE 's/^[[:space:]]*image_stream[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$var_file" | tail -1)
  s=${s:-$(def .stream)}
  printf '%s' "${s//\{level\}/${level:-1}}"
}

run_promote() {
  if [[ $promote != true ]]; then PROMOTED="no (--no-promote)"; log "not promoting $IMAGE_NAME (--no-promote)"; return; fi
  step "promoting $IMAGE_NAME to $IMAGE_STREAM-latest (Prism categories)"
  if ! channel promote "$IMAGE_STREAM" "$IMAGE_NAME"; then
    PROMOTED=failed
    write_info
    die "verify passed but promotion failed (see above). $IMAGE_NAME stays in Prism. Retry with: tools/image-channel.sh ${VAR_HINT}promote $IMAGE_STREAM $IMAGE_NAME"
  fi
  PROMOTED=yes
}

run_verify() {
  local a b
  VERIFYING=true
  rm -rf "$OUT/verify"
  run_packer "installing Packer plugins for the verify template" init -upgrade "$ROOT/packer/verify"
  log_plugin_version
  run_packer "verifying the image (boot two clones from the published image and run checks)" build -timestamp-ui ${VAR_ARGS[@]+"${VAR_ARGS[@]}"} "${KEY_ARGS[@]}" ${LEVEL_ARGS[@]+"${LEVEL_ARGS[@]}"} \
    -var "output_dir=$OUT" -var "image_name=$IMAGE_NAME" "$ROOT/packer/verify"
  step "reading verify results from $OUT/verify"
  for c in clone_a clone_b; do
    [[ -f $OUT/verify/$c/result ]] || die "no verify result for $c at $OUT/verify/$c/result (download missing or in another folder)"
    [[ $(cat "$OUT/verify/$c/result") == PASS ]] || die "verify failed on $c, see $OUT/verify/$c/checks.txt"
  done
  a=$(cat "$OUT/verify/clone_a/machine-id"); b=$(cat "$OUT/verify/clone_b/machine-id")
  [[ -n $a && $a != "$b" ]] || die "clones share machine-id '$a'; generalize did not work"
  [[ $(cat "$OUT/verify/clone_a/hostkey") != $(cat "$OUT/verify/clone_b/hostkey") ]] \
    || die "clones share an SSH host key"
  VERIFYING=false; VERIFY_STATE=passed
  log "verify passed: both clones PASS, machine-ids and host keys differ"
}

write_info() {
  step "writing build-info.txt and SHA256SUMS"
  {
    echo "image_name=$IMAGE_NAME"
    echo "packer=$("$PACKER" version | head -1)"
    "$PACKER" plugins installed 2>/dev/null | sed 's/^/plugin=/'
    echo "base_image=${BASE_NAME:-}"
    echo "base_image_sha256=${BASE_SHA:-}"
    echo "verify=$([[ $skip_verify == true ]] && echo skipped || echo passed)"
    echo "image_stream=$IMAGE_STREAM"
    echo "promoted=$PROMOTED"
  } > "$OUT/build-info.txt"
  (cd "$OUT" && find . -type f ! -name 'SHA256SUMS*' ! -path './.keys/*' ! -path './runs/*' -print0 | sort -z \
    | xargs -0 sha256sum > "$WORK/sums" && mv "$WORK/sums" SHA256SUMS)
  log "artifacts in $OUT (build-info.txt, build/, verify/, SHA256SUMS)"
}

# Every distros/*.json parses and names itself; one marked supported has everything the
# scripts and templates read, and its key file holds the fingerprint it names.
check_distro_files() {
  local f id fpr home
  for f in "$ROOT"/distros/*.json; do
    id=$(basename "$f" .json)
    jq -e --arg id "$id" '.id == $id and (.label | type == "string") and (.family | IN("el", "ubuntu"))
      and (.method | IN("cloud", "iso")) and (.supported | type == "boolean")' "$f" >/dev/null \
      || die "distros/$id.json: needs id ($id), label, family (el or ubuntu), method (cloud or iso) and supported"
    jq -e '.supported | not' "$f" >/dev/null && continue
    jq -e '([.stream, .image_name, .base.dir_url, .base.file_regex, .base.minor_regex, .base.checksum_file,
            .base.signature_file, .base.key, .base.fingerprint, .repo.glob, .repo.baseurl, .scap.tailoring,
            .scap.profiles["1"], .scap.profiles["2"], .scap.datastreams[0]] | all(type == "string" and length > 0))
          and (.base.checksum_format | IN("bsd", "gnu"))' "$f" >/dev/null \
      || die "distros/$id.json is marked supported but is missing a field (see docs/DESIGN.md, \"Distros\")"
    home=$WORK/gnupg-lint-$id; mkdir -m 700 "$home"
    gpg --homedir "$home" --batch -q --import "$ROOT/$(jq -r .base.key "$f")" 2>/dev/null
    fpr=$(gpg --homedir "$home" --batch --with-colons --fingerprint 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')
    [[ $fpr == "$(jq -r .base.fingerprint "$f")" ]] || die "distros/$id.json: $(jq -r .base.key "$f") has fingerprint ${fpr:-none}, not the one named"
  done
  log "distro definitions OK"
}

# Static checks with placeholder values. Plugin download still needs github.com.
run_lint() {
  step "lint: preparing placeholder values"
  local k=$WORK/lint_ed25519 sha
  ssh-keygen -q -t ed25519 -N '' -f "$k"
  sha=$(printf '%064d' 0)
  local common=(-var cluster_name=lint -var subnet_name=lint -var "ssh_private_key_file=$k"
                -var "ssh_public_key=$(cat "$k.pub")")
  export NUTANIX_ENDPOINT=${NUTANIX_ENDPOINT:-pc.example.invalid}
  export NUTANIX_USERNAME=${NUTANIX_USERNAME:-lint} NUTANIX_PASSWORD=${NUTANIX_PASSWORD:-lint}
  step "lint: distro definitions (distros/*.json)"
  check_distro_files
  run_packer "lint: packer fmt" fmt -check -recursive -diff "$ROOT/packer"
  run_packer "lint: packer init" init "$ROOT/packer/build" >/dev/null
  run_packer "lint: validate build template (CIS level 1)" validate "${common[@]}" -var base_image_url=https://example.invalid/base.qcow2 \
    -var "base_image_sha256=$sha" -var os_minor=10.0 "$ROOT/packer/build"
  run_packer "lint: validate build template (CIS level 2)" validate "${common[@]}" -var cis_level=2 -var base_image_url=https://example.invalid/base.qcow2 \
    -var "base_image_sha256=$sha" -var os_minor=10.0 "$ROOT/packer/build"
  run_packer "lint: validate verify template" validate "${common[@]}" -var image_name=lint "$ROOT/packer/verify"
  cmp -s "$ROOT/packer/build/connection.pkr.hcl" "$ROOT/packer/verify/connection.pkr.hcl" \
    || die "packer/build/connection.pkr.hcl and packer/verify/connection.pkr.hcl differ"
  if command -v shellcheck >/dev/null; then
    # Warnings and errors fail lint. Before, `( ... ) && log` hid the exit code from set -e, so
    # findings were printed and lint passed anyway.
    step "lint: shellcheck"
    (cd "$ROOT" && shellcheck -x --severity=warning build.sh scripts/*/*.sh tools/*.sh tests/*.sh) \
      || die "shellcheck found problems (above)"
    log "shellcheck OK"
  else
    log "shellcheck not installed, skipped"
  fi
  if command -v python3 >/dev/null; then
    step "lint: image channel tests against the mock Prism Central (tests/image-channel.test.sh)"
    "$ROOT/tests/image-channel.test.sh" || die "image channel tests failed"
    step "lint: build.sh and build.ps1 end to end with a fake packer (tests/wrapper.test.sh)"
    "$ROOT/tests/wrapper.test.sh" || die "wrapper tests failed"
    step "lint: local web UI against the mock Prism Central (tests/ui.test.sh, needs pwsh and Pode)"
    "$ROOT/tests/ui.test.sh" || die "UI tests failed"
  else
    log "python3 not installed, image channel and wrapper tests skipped"
  fi
  log "lint passed"
}

if [[ -n $rollback ]]; then
  step "rolling back $rollback"
  channel rollback "$rollback"
  exit 0
fi
mkdir -p "$OUT"
if [[ $check_only == true ]]; then ensure_ready "$(default_stream)" force; exit 0; fi
[[ $lint == true ]] || start_run
[[ $lint == true || -n $verify_only ]] || { check_distro; check_hooks; }
[[ $lint == true ]] || ensure_ready "$(default_stream)"
ensure_packer
check_plugin_constraint
check_line_endings
if [[ $lint == true ]]; then run_lint; exit 0; fi
make_key
if [[ -n $verify_only ]]; then
  IMAGE_NAME=$verify_only
  IMAGE_STREAM=$(default_stream)
else
  resolve_base
  run_build
fi
if [[ $skip_verify == true ]]; then
  PROMOTED="no (verify skipped)"; VERIFY_STATE=skipped
else
  run_verify
  run_promote
fi
write_info
