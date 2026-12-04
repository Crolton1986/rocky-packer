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
cp "$ROOT/tests/fake-packer" "$WORK/bin/packer"
chmod +x "$WORK/bin/packer"
export PATH="$WORK/bin:$PATH" FAKE_PACKER_VERSION=$latest FAKE_LAST=$WORK/last OUTPUT_DIR=$WORK/output FAKE_ARGS=$WORK/packer-args
cat > "$WORK/site.pkrvars.hcl" <<'EOF'
nutanix_endpoint = "pc.example.invalid"
cluster_name     = "cluster-01"
subnet_name      = "build-subnet"
EOF
sed 's/cluster-01/cluster-99/' "$WORK/site.pkrvars.hcl" > "$WORK/badcluster.pkrvars.hcl"
# The same site split in two: an environment file and an image setup file.
grep -v cluster_name "$WORK/site.pkrvars.hcl" > "$WORK/env.pkrvars.hcl"
printf 'cluster_name = "cluster-01"\ncis_level = 1\nimage_stream = "rocky10-cis-l{level}"\n' > "$WORK/setup.pkrvars.hcl"
printf 'enable_hooks = true\n' > "$WORK/hooks.pkrvars.hcl"
# The same two files in a folder with a space, as on a Windows profile path.
mkdir -p "$WORK/my files" && cp "$WORK/env.pkrvars.hcl" "$WORK/setup.pkrvars.hcl" "$WORK/my files/"
printf 'distro = "ubuntu2404"\n' > "$WORK/notyet.pkrvars.hcl"
printf 'distro = "plan9"\n' > "$WORK/nodistro.pkrvars.hcl"
last() { cat "$FAKE_LAST"; }
said() { cat "$WORK/out" "$WORK/err" | grep -c -- "$1" || true; }
marks() { find "$OUTPUT_DIR/.ready" -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }

run_suite() {
  local kind=$1; shift
  local -a w=("$@") vf nopromote keepfailed rollback runid check badvf twovf hooksvf notyetvf nodistrovf skipverify spacevf
  if [[ $kind == bash ]]; then
    skipverify=(--skip-verify); spacevf=(-var-file "$WORK/my files/env.pkrvars.hcl" -var-file "$WORK/my files/setup.pkrvars.hcl")
    vf=(-var-file "$WORK/site.pkrvars.hcl"); nopromote=(--no-promote); keepfailed=(--keep-failed); rollback=(--rollback); runid=(--run-id)
    check=(--check); badvf=(-var-file "$WORK/badcluster.pkrvars.hcl"); twovf=(-var-file "$WORK/env.pkrvars.hcl" -var-file "$WORK/setup.pkrvars.hcl")
    hooksvf=(-var-file "$WORK/site.pkrvars.hcl" -var-file "$WORK/hooks.pkrvars.hcl")
    notyetvf=(-var-file "$WORK/site.pkrvars.hcl" -var-file "$WORK/notyet.pkrvars.hcl")
    nodistrovf=(-var-file "$WORK/site.pkrvars.hcl" -var-file "$WORK/nodistro.pkrvars.hcl")
  else
    skipverify=(-SkipVerify); spacevf=(-VarFile "$WORK/my files/env.pkrvars.hcl,$WORK/my files/setup.pkrvars.hcl")
    vf=(-VarFile "$WORK/site.pkrvars.hcl"); nopromote=(-NoPromote); keepfailed=(-KeepFailed); rollback=(-Rollback); runid=(-RunId)
    check=(-Check); badvf=(-VarFile "$WORK/badcluster.pkrvars.hcl"); twovf=(-VarFile "$WORK/env.pkrvars.hcl,$WORK/setup.pkrvars.hcl")
    hooksvf=(-VarFile "$WORK/site.pkrvars.hcl,$WORK/hooks.pkrvars.hcl")
    notyetvf=(-VarFile "$WORK/site.pkrvars.hcl,$WORK/notyet.pkrvars.hcl")
    nodistrovf=(-VarFile "$WORK/site.pkrvars.hcl,$WORK/nodistro.pkrvars.hcl")
  fi
  rm -rf "$OUTPUT_DIR"
  rec() { sed -n "s/^$2=//p" "$OUTPUT_DIR/runs/$1/run.txt" 2>/dev/null | paste -sd' ' -; }
  start_mock '{"categories": [], "images": []}'

  t "build, verify, promote" 0 "${w[@]}" "${vf[@]}" "${runid[@]}" run-ok
  local first; first=$(last)
  is "first image latest" latest "$(state "$first")"
  is "readiness checked before the build, mark written" "1 1" "$(said 'checking Prism Central is ready') $(marks)"
  is "build-info says promoted" "promoted=yes" "$(grep '^promoted=' "$OUTPUT_DIR/build-info.txt")"
  is "build-info names the stream" "image_stream=$S" "$(grep '^image_stream=' "$OUTPUT_DIR/build-info.txt")"
  is "run record" "passed passed yes pc.example.invalid $first" \
    "$(rec run-ok result) $(rec run-ok verify) $(rec run-ok promoted) $(rec run-ok prism) $(rec run-ok image_name)"
  is "run keeps verify results and log" "yes yes" \
    "$([[ -f $OUTPUT_DIR/runs/run-ok/verify/clone_a/checks.txt ]] && echo yes) $([[ -s $OUTPUT_DIR/runs/run-ok/build.log ]] && echo yes)"

  t "second build replaces latest" 0 "${w[@]}" "${vf[@]}"
  local second; second=$(last)
  is "second image latest, first verified" "latest verified 1" "$(state "$second") $(state "$first") $(latest_count)"
  is "second build uses the mark, no new check" "1 0" "$(said 'Prism Central ready (checked') $(said 'checking Prism Central is ready')"

  FAKE_VERIFY=FAIL t "verify failure fails the build" 1 "${w[@]}" "${vf[@]}" "${runid[@]}" run-bad
  is "failed image deleted" "" "$(state "$(last)")"
  is "run record of the failure" "failed failed yes" "$(rec run-bad result) $(rec run-bad verify) $(rec run-bad deleted)"
  is "second image still sole latest" "latest 1" "$(state "$second") $(latest_count)"
  is "failed run clears the mark" 0 "$(marks)"

  FAKE_VERIFY=FAIL t "verify failure with keep-failed" 1 "${w[@]}" "${vf[@]}" "${keepfailed[@]}"
  is "next run checks again" 1 "$(said 'checking Prism Central is ready')"
  is "failed image kept, untagged" none "$(state "$(last)")"

  t "no-promote" 0 "${w[@]}" "${vf[@]}" "${nopromote[@]}"
  is "image untagged" none "$(state "$(last)")"
  is "build-info says not promoted" "promoted=no" "$(grep -o '^promoted=no' "$OUTPUT_DIR/build-info.txt")"

  # The mock fails every PUT on the next image name the fake packer makes; it can't know the
  # name in advance, so fail the old latest's PUT instead: step 2 fails and step 1 is undone.
  fault "{\"fail_put\": \"$second\"}"
  t "promotion failure fails the build" 1 "${w[@]}" "${spacevf[@]}"
  fault '{}'
  local third; third=$(last)
  is "image kept, tags undone" none "$(state "$third")"
  is "second image still sole latest" "latest 1" "$(state "$second") $(latest_count)"
  is "retry command printed" 1 "$(cat "$WORK/err" "$WORK/out" | grep -c "promote $S $third")"
  # The printed command must run as printed: both var files, paths with a space.
  local retry; retry=$(cat "$WORK/err" "$WORK/out" | grep -o 'Retry with: .*' | head -1 | sed 's/^Retry with: //')
  if [[ $kind == bash ]]; then t "retry command runs as printed" 0 bash -c "cd '$ROOT' && $retry"
  else t "retry command runs as printed" 0 pwsh -NoProfile -c "Set-Location '$ROOT'; $retry; exit \$LASTEXITCODE"; fi
  is "third image latest after the retry" "latest verified 1" "$(state "$third") $(state "$second") $(latest_count)"

  t "rollback" 0 "${w[@]}" "${vf[@]}" "${rollback[@]}" "$S"
  is "third revoked, second latest again" "revoked latest 1" "$(state "$third") $(state "$second") $(latest_count)"

  t "check alone" 0 "${w[@]}" "${vf[@]}" "${check[@]}"
  is "check lists cluster and subnet, writes the mark" "1 1 1" "$(said 'cluster-01 found') $(said 'build-subnet found') $(marks)"
  local before; before=$(last)
  t "changed var file (unknown cluster) checks again and stops" 1 "${w[@]}" "${badvf[@]}"
  is "says which cluster, before packer ran" "1 $before" "$(said "no cluster named 'cluster-99'") $(last)"
  rm -rf "$OUTPUT_DIR/.ready"
  fault '{"auth": 401}'
  t "bad key: build refused" 1 "${w[@]}" "${vf[@]}"
  is "says not ready, no image built" "1 1 $before" "$(said 'not ready to build on') $(said 'rejected the API key') $(last)"
  fault '{}'
  t "environment file plus image setup file" 0 "${w[@]}" "${twovf[@]}"
  is "both files reach Packer" "latest 1" "$(state "$(last)") $(grep -c 'setup.pkrvars.hcl' "$WORK/packer-args" || true)"
  t "split files share the site file's ready mark" 0 "${w[@]}" "${vf[@]}" "${nopromote[@]}"
  is "no new check" "1 0" "$(said 'Prism Central ready (checked') $(said 'checking Prism Central is ready')"
  before=$(last)
  t "enable_hooks with no hooks/*.sh stops at once" 1 "${w[@]}" "${hooksvf[@]}"
  is "says so, before the check and packer" "1 0 $before" "$(said 'hooks/ has no \*.sh files') $(said 'Prism Central ready') $(last)"
  t "a distro without a build path yet stops at once" 1 "${w[@]}" "${notyetvf[@]}"
  is "names it, no packer" "1 $before" "$(said 'Ubuntu 24.04 LTS (distro = "ubuntu2404") is not built yet') $(last)"
  t "an unknown distro stops at once" 1 "${w[@]}" "${nodistrovf[@]}"
  is "lists the ones there are" 1 "$(said 'no distros/plan9.json (have: alma10 alma9 rocky10 rocky9 ubuntu2404)')"
  t "build without verify" 0 "${w[@]}" "${vf[@]}" "${skipverify[@]}"
  is "build passed the distro and its release to Packer" "1 1" "$(grep -c 'distro=rocky10' "$WORK/packer-args" || true) $(grep -cE 'os_minor=10\.[0-9]+' "$WORK/packer-args" || true)"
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
