#!/bin/bash
# Point the distro's stock repo files at an optional internal mirror. Edits in place, so there
# is never a second definition of a repo id, and keeps $releasever so minor releases roll.
# REPO_GLOB and REPO_BASEURL come from distros/<distro>.json (for Rocky 10: rocky*.repo and
# dl.rockylinux.org/$contentdir, the part of baseurl the mirror replaces).
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

REPO_DIR=${REPO_DIR:-/etc/yum.repos.d}

if [[ -n ${REPO_MIRROR_URL:-} ]]; then
  mirror=${REPO_MIRROR_URL%/}
  # The baseurl part as an ERE: escape what sed -E treats as special, and | (the delimiter).
  upstream=$(sed -E 's/[][\.*^$+?(){}|/]/\\&/g' <<<"${REPO_BASEURL:?}")
  # shellcheck disable=SC2206  # the glob is meant to expand (nullglob is on)
  files=("$REPO_DIR"/${REPO_GLOB:?})
  [[ ${#files[@]} -gt 0 ]] || die "no $REPO_GLOB in $REPO_DIR to point at the mirror"
  log "using mirror $mirror for ${files[*]}"
  for f in "${files[@]}"; do
    sed -i -E \
      -e 's|^mirrorlist=|#mirrorlist=|' \
      -e "s|^#?baseurl=https?://${upstream}|baseurl=${mirror}|" \
      "$f"
  done
fi

# Guards: no hardcoded minor in any repo URL, no duplicate repo ids.
if grep -RHnE '^(baseurl|mirrorlist|metalink)=.*/[0-9]+\.[0-9]+/' "$REPO_DIR"; then
  die "a repo URL hardcodes a minor release; use \$releasever"
fi
dups=$(grep -hoE '^\[[^]]+\]' "$REPO_DIR"/*.repo | sort | uniq -d)
[[ -z $dups ]] || die "duplicate repo ids: $dups"

mark_done
