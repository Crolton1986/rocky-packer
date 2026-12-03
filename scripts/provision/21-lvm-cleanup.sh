#!/bin/bash
# After the reboot the new LVs sit on top of the old directories on the root LV.
# Free that space and fix SELinux labels on the mount points.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

root_src=$(findmnt -no SOURCE /)
bind=/mnt/image-rootfs
mkdir -p "$bind"
mount --bind / "$bind"
trap 'umount "$bind" 2>/dev/null || true' EXIT

for spec in ${LV_LAYOUT:?}; do
  mnt=${spec%%:*}
  src=$(findmnt -no SOURCE "$mnt" || true)
  [[ -n $src && $src != "$root_src" ]] || die "$mnt is not mounted from its own LV after reboot"
  # Only top-level trees hold shadowed data on the root fs.
  [[ $(findmnt -no SOURCE "$(dirname "$mnt")") == "$root_src" ]] || continue
  log "removing shadowed copy of $mnt on the root LV"
  # rpc_pipefs can be mounted on /var/lib/nfs/rpc_pipefs of the root LV before the /var LV covers
  # it. umount resolves that path through the /var LV, so the hidden mount cannot be detached
  # without unmounting /var, and rmdir on its mountpoint fails with EBUSY. Delete what can be
  # deleted, log what could not, then require that only (empty) directories remain.
  errs=$(find "$bind$mnt" -mindepth 1 -xdev -delete 2>&1) || true
  if [[ -n $errs ]]; then
    log "$mnt: find could not delete $(wc -l <<<"$errs") entries (expected for a hidden mountpoint and its parents):"$'\n'"$(sed -n '1,20p' <<<"$errs")"
  fi
  # head closes the pipe early; without || true, pipefail turns find's SIGPIPE into rc=141
  # and the ERR trap exits before die can list the files.
  left=$(find "$bind$mnt" -mindepth 1 -xdev ! -type d | head -5 || true)
  [[ -z $left ]] || die "could not remove shadowed files under $mnt: $left"
  dirs=$(find "$bind$mnt" -mindepth 1 -xdev -type d | wc -l)
  ((dirs == 0)) || log "$mnt: $dirs empty directories remain on the root LV (a hidden mountpoint and its parents)"
done

restorecon -R /home /var >/dev/null
mark_done
