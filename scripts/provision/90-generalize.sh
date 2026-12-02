#!/bin/bash
# Make every clone unique and leave nothing from the build behind. The last part (removing
# the build user) runs from image-finalize, which Packer calls as its shutdown command.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

dnf -q clean all
rm -rf /var/cache/dnf/* /var/tmp/image-build /mnt/image-stage /mnt/image-rootfs

cat > /usr/local/sbin/image-finalize <<'FIN'
#!/bin/bash
# Runs once as Packer's shutdown command, then deletes itself.
set -u
user=packer
rm -f /etc/sudoers.d/90-cloud-init-users
userdel -f -r "$user" 2>/dev/null || true
rm -rf "/home/$user"
# --machine-id writes 'uninitialized', so systemd creates a fresh id on first boot.
cloud-init clean --logs --seed --machine-id
rm -f /var/lib/dbus/machine-id /var/lib/systemd/random-seed
rm -f /etc/ssh/ssh_host_*
rm -f /var/lib/NetworkManager/*.lease /var/lib/NetworkManager/internal-*
rm -f /etc/NetworkManager/system-connections/cloud-init-*.nmconnection
rm -rf /tmp/* /var/tmp/* /root/.bash_history /root/.ssh /root/.cache
find /var/log -type f \( -name '*.gz' -o -name '*-[0-9]*' -o -name '*.old' \) -delete
find /var/log -type f -exec truncate -s 0 {} +
journalctl --rotate >/dev/null 2>&1; journalctl --vacuum-time=1s >/dev/null 2>&1
rm -rf /var/log/journal/*/*
rm -f "$0"
sync
systemctl poweroff --no-block
FIN
chmod 0700 /usr/local/sbin/image-finalize

for d in /home/*/; do rm -f "$d.bash_history"; done
history -c || true
log "generalize staged; image-finalize runs at shutdown"
