#!/bin/bash
# Point the stock Rocky repo files at an optional internal mirror. Edits in place, so there
# is never a second definition of a repo id, and keeps $releasever so minor releases roll.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

REPO_DIR=${REPO_DIR:-/etc/yum.repos.d}

if [[ -n ${REPO_MIRROR_URL:-} ]]; then
  mirror=${REPO_MIRROR_URL%/}
  log "using mirror $mirror"
  for f in "$REPO_DIR"/rocky*.repo; do
    sed -i -E \
      -e 's|^mirrorlist=|#mirrorlist=|' \
      -e "s|^#?baseurl=https?://dl\.rockylinux\.org/\\\$contentdir|baseurl=${mirror}|" \
      "$f"
  done
fi

# Guards: no hardcoded minor in any repo URL, no duplicate repo ids.
if grep -RHnE '^(baseurl|mirrorlist|metalink)=.*/10\.[0-9]+/' "$REPO_DIR"; then
  die "a repo URL hardcodes a minor release; use \$releasever"
fi
dups=$(grep -hoE '^\[[^]]+\]' "$REPO_DIR"/*.repo | sort | uniq -d)
[[ -z $dups ]] || die "duplicate repo ids: $dups"

mark_done
