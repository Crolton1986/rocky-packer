#!/bin/bash
# Optional vendor hooks (monitoring agents, guest tools). Off unless enable_hooks = true.
# Runs hooks/*.sh in lexical order before hardening, so the CIS scan covers them.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

if [[ ${ENABLE_HOOKS:-false} != true ]]; then
  log "hooks disabled"; mark_done; exit 0
fi
hooks=("$BUILD_DIR"/hooks/*.sh)
[[ ${#hooks[@]} -gt 0 ]] || die "enable_hooks is true but hooks/ has no *.sh files"
for h in "${hooks[@]}"; do
  log "running hook $(basename "$h")"
  bash "$h"
done
mark_done
