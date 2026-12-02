#!/usr/bin/env bash
# Build, publish and verify the Rocky Linux 10 CIS image on Nutanix AHV.
#
#   ./build.sh [-var-file FILE] [--skip-verify] [--verify-only IMAGE_NAME]
#   CIS_LEVEL=2 ./build.sh ...   # overrides cis_level from the var file
#   ./build.sh --lint      # fmt, validate and shellcheck only; no Nutanix access needed
#
# Needs: bash, curl, gpg, ssh-keygen, unzip, sha256sum. Credentials come from the
# environment: NUTANIX_API_KEY (service account) or NUTANIX_USERNAME and NUTANIX_PASSWORD.
# The Prism Central address goes in the var file (nutanix_endpoint) or NUTANIX_ENDPOINT.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OUT=${OUTPUT_DIR:-$ROOT/output}
TOOLS=$ROOT/.tools
IMAGE_DIR_URL=${ROCKY_IMAGE_DIR_URL:-https://dl.rockylinux.org/pub/rocky/10/images/x86_64}
ROCKY_FPR=FC226859C0860BF0DDB95B085B106C736FEDFC85      # Rocky Linux 10 release key
HASHICORP_FPR=C874011F0AB405110D02105534365D9472D7468F  # HashiCorp security key

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "$1 is required"; }

var_file=""; skip_verify=false; verify_only=""; lint=false
while [[ $# -gt 0 ]]; do
  case $1 in
    -var-file|--var-file) var_file=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
    --skip-verify) skip_verify=true; shift ;;
    --verify-only) verify_only=$2; shift 2 ;;
    --lint) lint=true; shift ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done
for t in curl gpg ssh-keygen unzip sha256sum; do need "$t"; done

# Service accounts authenticate with an API key. The Nutanix plugin takes it as the
# password with the fixed username X-ntnx-api-key.
if [[ -n ${NUTANIX_API_KEY:-} ]]; then
  [[ -z ${NUTANIX_PASSWORD:-} ]] || die "set NUTANIX_API_KEY or NUTANIX_PASSWORD, not both"
  export NUTANIX_USERNAME=X-ntnx-api-key NUTANIX_PASSWORD=$NUTANIX_API_KEY
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK" "$OUT/.keys"' EXIT

# gpg_verify KEYFILE FINGERPRINT SIG DATA: good signature from that exact primary key.
gpg_verify() {
  local home=$WORK/gnupg-$RANDOM
  mkdir -m 700 "$home"
  gpg --homedir "$home" --batch -q --import "$1" 2>/dev/null
  local status
  status=$(gpg --homedir "$home" --batch --status-fd 1 --verify "$3" "$4" 2>/dev/null) || return 1
  [[ $(awk '$2 == "VALIDSIG" {print $NF}' <<<"$status") == "$2" ]]
}

ensure_packer() {
  local latest current="" os arch zip base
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
  log "downloading Packer $latest"
  curl -fsSL -o "$WORK/$zip" "$base/$zip"
  curl -fsSL -o "$WORK/SHA256SUMS" "$base/packer_${latest}_SHA256SUMS"
  curl -fsSL -o "$WORK/SHA256SUMS.sig" "$base/packer_${latest}_SHA256SUMS.sig"
  gpg_verify "$ROOT/keys/hashicorp.asc" "$HASHICORP_FPR" "$WORK/SHA256SUMS.sig" "$WORK/SHA256SUMS" \
    || die "Packer SHA256SUMS signature check failed"
  (cd "$WORK" && grep " $zip\$" SHA256SUMS | sha256sum -c --quiet -) || die "Packer checksum mismatch"
  mkdir -p "$TOOLS" && unzip -oq "$WORK/$zip" packer -d "$TOOLS"
  PACKER=$TOOLS/packer
  current=$("$PACKER" version | head -1); log "$current ($PACKER)"
}

# Newest dated GenericCloud-LVM image, checksum signed by the Rocky key.
resolve_base() {
  local name sum
  name=$(curl -fsS "$IMAGE_DIR_URL/" \
    | grep -oE 'Rocky-10-GenericCloud-LVM-10\.[0-9]+-[0-9]{8}\.[0-9]+\.x86_64\.qcow2"' \
    | tr -d '"' | sort -uV | tail -1)
  [[ -n $name ]] || die "no GenericCloud-LVM image found at $IMAGE_DIR_URL"
  curl -fsS -o "$WORK/CHECKSUM" "$IMAGE_DIR_URL/$name.CHECKSUM"
  curl -fsS -o "$WORK/CHECKSUM.asc" "$IMAGE_DIR_URL/$name.CHECKSUM.asc"
  gpg_verify "$ROOT/keys/RPM-GPG-KEY-Rocky-10" "$ROCKY_FPR" "$WORK/CHECKSUM.asc" "$WORK/CHECKSUM" \
    || die "CHECKSUM signature for $name did not verify against the Rocky 10 key"
  sum=$(awk -v n="($name)" '$1 == "SHA256" && $2 == n {print $4}' "$WORK/CHECKSUM")
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "no SHA256 for $name in CHECKSUM"
  BASE_NAME=$name
  BASE_URL=$IMAGE_DIR_URL/$name
  BASE_SHA=$sum
  ROCKY_MINOR=$(sed -E 's/.*-(10\.[0-9]+)-.*/\1/' <<<"$name")
  log "base $name (sha256 $sum, signature OK)"
}

# CIS_LEVEL in the environment (set by the Jenkins parameter) beats the var file.
LEVEL_ARGS=()
if [[ -n ${CIS_LEVEL:-} ]]; then
  [[ $CIS_LEVEL == 1 || $CIS_LEVEL == 2 ]] || die "CIS_LEVEL must be 1 or 2"
  LEVEL_ARGS=(-var "cis_level=$CIS_LEVEL")
fi

make_key() {
  mkdir -p "$OUT/.keys"
  rm -f "$OUT/.keys/build_ed25519"*
  ssh-keygen -q -t ed25519 -N '' -C rocky-packer-build -f "$OUT/.keys/build_ed25519"
  KEY_ARGS=(-var "ssh_private_key_file=$OUT/.keys/build_ed25519"
            -var "ssh_public_key=$(cat "$OUT/.keys/build_ed25519.pub")")
}

run_build() {
  local now date time; now=$(date -u +%Y%m%d-%H%M); date=${now%-*}; time=${now#*-}
  "$PACKER" init -upgrade "$ROOT/packer/build"
  "$PACKER" build -timestamp-ui ${var_file:+-var-file="$var_file"} "${KEY_ARGS[@]}" ${LEVEL_ARGS[@]+"${LEVEL_ARGS[@]}"} \
    -var "output_dir=$OUT" -var "base_image_url=$BASE_URL" -var "base_image_sha256=$BASE_SHA" \
    -var "rocky_minor=$ROCKY_MINOR" -var "image_date=$date" -var "image_time=$time" "$ROOT/packer/build"
  IMAGE_NAME=$(grep -oE '"image_name": *"[^"]+"' "$OUT/packer-manifest.json" | tail -1 | cut -d'"' -f4)
  [[ -n $IMAGE_NAME ]] || die "image name not found in packer-manifest.json"
  log "published $IMAGE_NAME"
}

run_verify() {
  local a b
  rm -rf "$OUT/verify"
  "$PACKER" init -upgrade "$ROOT/packer/verify"
  "$PACKER" build -timestamp-ui ${var_file:+-var-file="$var_file"} "${KEY_ARGS[@]}" ${LEVEL_ARGS[@]+"${LEVEL_ARGS[@]}"} \
    -var "output_dir=$OUT" -var "image_name=$IMAGE_NAME" "$ROOT/packer/verify"
  for c in clone_a clone_b; do
    [[ $(cat "$OUT/verify/$c/result" 2>/dev/null) == PASS ]] \
      || die "verify failed on $c, see $OUT/verify/$c/checks.txt"
  done
  a=$(cat "$OUT/verify/clone_a/machine-id"); b=$(cat "$OUT/verify/clone_b/machine-id")
  [[ -n $a && $a != "$b" ]] || die "clones share machine-id '$a'; generalize did not work"
  [[ $(cat "$OUT/verify/clone_a/hostkey") != $(cat "$OUT/verify/clone_b/hostkey") ]] \
    || die "clones share an SSH host key"
  log "verify passed: both clones PASS, machine-ids and host keys differ"
}

write_info() {
  {
    echo "image_name=$IMAGE_NAME"
    echo "packer=$("$PACKER" version | head -1)"
    "$PACKER" plugins installed 2>/dev/null | sed 's/^/plugin=/'
    echo "base_image=${BASE_NAME:-}"
    echo "base_image_sha256=${BASE_SHA:-}"
    echo "verify=$([[ $skip_verify == true ]] && echo skipped || echo passed)"
  } > "$OUT/build-info.txt"
  (cd "$OUT" && find . -type f ! -name 'SHA256SUMS*' ! -path './.keys/*' -print0 | sort -z \
    | xargs -0 sha256sum > "$WORK/sums" && mv "$WORK/sums" SHA256SUMS)
  log "artifacts in $OUT (build-info.txt, build/, verify/, SHA256SUMS)"
}

# Static checks with placeholder values. Plugin download still needs github.com.
run_lint() {
  local k=$WORK/lint_ed25519 sha
  ssh-keygen -q -t ed25519 -N '' -f "$k"
  sha=$(printf '%064d' 0)
  local common=(-var cluster_name=lint -var subnet_name=lint -var "ssh_private_key_file=$k"
                -var "ssh_public_key=$(cat "$k.pub")")
  export NUTANIX_ENDPOINT=${NUTANIX_ENDPOINT:-pc.example.invalid}
  export NUTANIX_USERNAME=${NUTANIX_USERNAME:-lint} NUTANIX_PASSWORD=${NUTANIX_PASSWORD:-lint}
  "$PACKER" fmt -check -recursive -diff "$ROOT/packer"
  "$PACKER" init "$ROOT/packer/build" >/dev/null
  "$PACKER" validate "${common[@]}" -var base_image_url=https://example.invalid/base.qcow2 \
    -var "base_image_sha256=$sha" -var rocky_minor=10.0 "$ROOT/packer/build"
  "$PACKER" validate "${common[@]}" -var cis_level=2 -var base_image_url=https://example.invalid/base.qcow2 \
    -var "base_image_sha256=$sha" -var rocky_minor=10.0 "$ROOT/packer/build"
  "$PACKER" validate "${common[@]}" -var image_name=lint "$ROOT/packer/verify"
  cmp -s "$ROOT/packer/build/connection.pkr.hcl" "$ROOT/packer/verify/connection.pkr.hcl" \
    || die "packer/build/connection.pkr.hcl and packer/verify/connection.pkr.hcl differ"
  if command -v shellcheck >/dev/null; then
    (cd "$ROOT" && shellcheck -x build.sh scripts/*/*.sh) && log "shellcheck OK"
  else
    log "shellcheck not installed, skipped"
  fi
  log "lint passed"
}

mkdir -p "$OUT"
ensure_packer
if [[ $lint == true ]]; then run_lint; exit 0; fi
make_key
if [[ -n $verify_only ]]; then
  IMAGE_NAME=$verify_only
else
  resolve_base
  run_build
fi
[[ $skip_verify == true ]] || run_verify
write_info
