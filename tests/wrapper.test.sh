#!/usr/bin/env bash
# Runs build.sh (and build.ps1 when pwsh is installed) end to end with a fake `packer` and
# the mock Prism Central: build, verify, promote, failed-verify cleanup, rollback.
#
#   tests/wrapper.test.sh [bash|pwsh|all]     (default all)
#
# The wrappers still do their real first steps, so this needs internet access to
# checkpoint-api.hashicorp.com and dl.rockylinux.org (Packer version, signed Rocky CHECKSUM),
# plus python3, curl, jq, gpg and ssh-keygen. No Prism Central, no real Packer.
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
which_tools=${1:-all}
S=rocky10-cis-l1
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

latest=$(curl -fsS https://checkpoint-api.hashicorp.com/v1/check/packer | jq -r .current_version)
mkdir -p "$WORK/bin"
# Fake packer: `build` of packer/build publishes an untagged image to the mock and writes the
# manifest; `build` of packer/verify writes clone results (FAKE_VERIFY=PASS|FAIL).
cat > "$WORK/bin/packer" <<'EOF'
#!/usr/bin/env bash
case $1 in
  version) echo "Packer v$FAKE_PACKER_VERSION"; exit 0 ;;
  plugins) echo "/fake/github.com/nutanix-cloud-native/nutanix/packer-plugin-nutanix_v9.9.9_x5.0_linux_amd64"; exit 0 ;;
  build) ;;
  *) exit 0 ;;
esac
out=""
for a in "$@"; do case $a in output_dir=*) out=${a#output_dir=} ;; esac; done
tmpl=${!#}
if [[ $tmpl == */build ]]; then
  name="rocky-10.9-cis-l1-fake-$(date +%s%N)"
  curl -fs -X POST -d "{\"name\":\"$name\"}" "$NUTANIX_API_BASE/mock/images" >/dev/null || exit 1
  echo "$name" > "$FAKE_LAST"
  mkdir -p "$out/build"
  printf '{"builds":[{"custom_data":{"image_name":"%s","image_stream":"rocky10-cis-l1"}}]}\n' "$name" > "$out/packer-manifest.json"
  echo "==> nutanix.rocky10: published $name"
else
  for c in clone_a clone_b; do
    mkdir -p "$out/verify/$c"
    echo "${FAKE_VERIFY:-PASS}" > "$out/verify/$c/result"
    echo "fake checks: ${FAKE_VERIFY:-PASS}" > "$out/verify/$c/checks.txt"
    echo "id-$c" > "$out/verify/$c/machine-id"; echo "key-$c" > "$out/verify/$c/hostkey"
  done
fi
EOF
chmod +x "$WORK/bin/packer"
export PATH="$WORK/bin:$PATH" FAKE_PACKER_VERSION=$latest FAKE_LAST=$WORK/last OUTPUT_DIR=$WORK/output
cat > "$WORK/site.pkrvars.hcl" <<'EOF'
nutanix_endpoint = "pc.example.invalid"
cluster_name     = "cluster-01"
subnet_name      = "build-subnet"
EOF
last() { cat "$FAKE_LAST"; }

run_suite() {
  local kind=$1; shift
  local -a w=("$@") vf nopromote keepfailed rollback runid
  if [[ $kind == bash ]]; then
    vf=(-var-file "$WORK/site.pkrvars.hcl"); nopromote=(--no-promote); keepfailed=(--keep-failed); rollback=(--rollback); runid=(--run-id)
  else
    vf=(-VarFile "$WORK/site.pkrvars.hcl"); nopromote=(-NoPromote); keepfailed=(-KeepFailed); rollback=(-Rollback); runid=(-RunId)
  fi
  rm -rf "$OUTPUT_DIR"
  rec() { sed -n "s/^$2=//p" "$OUTPUT_DIR/runs/$1/run.txt" 2>/dev/null | paste -sd' ' -; }
  start_mock '{"categories": [], "images": []}'

  t "build, verify, promote" 0 "${w[@]}" "${vf[@]}" "${runid[@]}" run-ok
  local first; first=$(last)
  is "first image latest" latest "$(state "$first")"
  is "build-info says promoted" "promoted=yes" "$(grep '^promoted=' "$OUTPUT_DIR/build-info.txt")"
  is "build-info names the stream" "image_stream=$S" "$(grep '^image_stream=' "$OUTPUT_DIR/build-info.txt")"
  is "run record" "passed passed yes pc.example.invalid $first" \
    "$(rec run-ok result) $(rec run-ok verify) $(rec run-ok promoted) $(rec run-ok prism) $(rec run-ok image_name)"
  is "run keeps verify results and log" "yes yes" \
    "$([[ -f $OUTPUT_DIR/runs/run-ok/verify/clone_a/checks.txt ]] && echo yes) $([[ -s $OUTPUT_DIR/runs/run-ok/build.log ]] && echo yes)"

  t "second build replaces latest" 0 "${w[@]}" "${vf[@]}"
  local second; second=$(last)
  is "second image latest, first verified" "latest verified 1" "$(state "$second") $(state "$first") $(latest_count)"

  FAKE_VERIFY=FAIL t "verify failure fails the build" 1 "${w[@]}" "${vf[@]}" "${runid[@]}" run-bad
  is "failed image deleted" "" "$(state "$(last)")"
  is "run record of the failure" "failed failed yes" "$(rec run-bad result) $(rec run-bad verify) $(rec run-bad deleted)"
  is "second image still sole latest" "latest 1" "$(state "$second") $(latest_count)"

  FAKE_VERIFY=FAIL t "verify failure with keep-failed" 1 "${w[@]}" "${vf[@]}" "${keepfailed[@]}"
  is "failed image kept, untagged" none "$(state "$(last)")"

  t "no-promote" 0 "${w[@]}" "${vf[@]}" "${nopromote[@]}"
  is "image untagged" none "$(state "$(last)")"
  is "build-info says not promoted" "promoted=no" "$(grep -o '^promoted=no' "$OUTPUT_DIR/build-info.txt")"

  # The mock fails every PUT on the next image name the fake packer makes; it can't know the
  # name in advance, so fail the old latest's PUT instead: step 2 fails and step 1 is undone.
  fault "{\"fail_put\": \"$second\"}"
  t "promotion failure fails the build" 1 "${w[@]}" "${vf[@]}"
  fault '{}'
  local third; third=$(last)
  is "image kept, tags undone" none "$(state "$third")"
  is "second image still sole latest" "latest 1" "$(state "$second") $(latest_count)"
  is "retry command printed" 1 "$(cat "$WORK/err" "$WORK/out" | grep -c "promote $S $third")"

  t "rollback" 0 "${w[@]}" "${vf[@]}" "${rollback[@]}" "$S"
  is "second revoked, first latest again" "revoked latest 1" "$(state "$second") $(state "$first") $(latest_count)"
  stop_mock
}

for tool in bash pwsh; do
  [[ $which_tools == all || $which_tools == "$tool" ]] || continue
  case $tool in
    bash) echo "build.sh"; run_suite bash "$ROOT/build.sh" ;;
    pwsh)
      if ! command -v pwsh >/dev/null; then echo "pwsh not installed, build.ps1 not tested"; continue; fi
      echo "build.ps1"; run_suite pwsh pwsh -NoProfile -File "$ROOT/build.ps1" ;;
  esac
done
summary
