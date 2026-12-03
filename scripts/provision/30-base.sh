#!/bin/bash
# Time, cloud-init datasources, firewall and sshd defaults. Works offline (no running
# systemd needed) so it can also be tested in a container.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

have_systemd() { [[ -d /run/systemd/system ]]; }

# --- Time: UTC, chrony, configurable sources, no network listener -------------------
ln -sf ../usr/share/zoneinfo/UTC /etc/localtime
if [[ -n ${NTP_SERVERS:-} ]]; then
  sed -i -E 's/^(pool|server) /#&/' /etc/chrony.conf
  grep -q '^sourcedir /etc/chrony.d' /etc/chrony.conf || echo 'sourcedir /etc/chrony.d' >> /etc/chrony.conf
  mkdir -p /etc/chrony.d
  : > /etc/chrony.d/image.sources
  for s in $NTP_SERVERS; do echo "server $s iburst" >> /etc/chrony.d/image.sources; done
  log "chrony sources: $NTP_SERVERS"
fi
# chronyc keeps working as root over the unix socket; this only drops UDP 323.
grep -q '^cmdport ' /etc/chrony.conf || echo 'cmdport 0' >> /etc/chrony.conf
systemctl enable chronyd

# --- cloud-init ---------------------------------------------------------------------
cat > /etc/cloud/cloud.cfg.d/90-image-datasource.cfg <<'CFG'
# Nutanix AHV presents user-data as a ConfigDrive; NoCloud covers local testing.
datasource_list: [ ConfigDrive, NoCloud, None ]
CFG
cat > /etc/cloud/cloud.cfg.d/91-image-defaults.cfg <<'CFG'
# Accounts come from user-data only. Host keys are regenerated per instance.
disable_root: true
ssh_pwauth: false
ssh_deletekeys: true
preserve_hostname: false
CFG

# --- firewalld: default zone allows ssh only -------------------------------------------
zone=$(firewall-offline-cmd --get-default-zone)
for svc in $(firewall-offline-cmd --zone="$zone" --list-services); do
  [[ $svc == ssh ]] || firewall-offline-cmd -q --zone="$zone" --remove-service-from-zone="$svc"
done
for p in $(firewall-offline-cmd --zone="$zone" --list-ports); do
  firewall-offline-cmd -q --zone="$zone" --remove-port="$p"
done
firewall-offline-cmd -q --zone="$zone" --add-service=ssh
systemctl enable firewalld
log "firewalld zone $zone services: $(firewall-offline-cmd --zone="$zone" --list-services)"

# --- sshd: first match wins in sshd_config.d, so 10- beats cloud-init's 50- ------------
cat > /etc/ssh/sshd_config.d/10-image.conf <<'CFG'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
CFG
chmod 0600 /etc/ssh/sshd_config.d/10-image.conf
sshd -t

# --- no default passwords, root locked ----------------------------------------------------
passwd -l root >/dev/null
# An empty hash is worse than a weak one, so it counts as usable too.
bad=$(awk -F: '$2 !~ /^[!*]/ {print $1}' /etc/shadow | xargs)
[[ -z $bad ]] || die "accounts with a usable or empty password: $bad"

# --- files for users created later -------------------------------------------------------
# cloud-init creates accounts after the build from /etc/skel. CIS wants dotfiles at 0740 or
# tighter; SSG only fixes users that exist when it runs, so tighten the templates.
find /etc/skel -maxdepth 1 -type f -exec chmod u-s,g-wxs,o= {} +

# --- journal: never accept logs from other hosts ------------------------------------------
# CIS checks that systemd-journal-remote.socket is masked, even though the package is not
# installed. Masking a unit that does not exist is allowed and keeps it off if it arrives later.
systemctl mask systemd-journal-remote.socket >/dev/null

# --- logging: journald only ------------------------------------------------------------------
# CIS wants exactly one active logger, and journald cannot be stopped. The rsyslog package stays
# (CIS still checks its config file permissions) but the service is masked.
systemctl mask rsyslog.service >/dev/null
if have_systemd; then systemctl stop rsyslog.service >/dev/null 2>&1 || true; fi

# --- container host prerequisites (rootless Podman) ---------------------------------------
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/90-image-userns.conf <<'CFG'
# Keep user namespaces for rootless containers. CIS L1/L2 do not require disabling them.
user.max_user_namespaces = 63413
CFG
[[ -x /usr/bin/newuidmap && -x /usr/bin/newgidmap ]] || die "shadow-utils newuidmap/newgidmap missing"

# --- nothing else listening ---------------------------------------------------------------
if have_systemd; then
  for unit in cockpit.socket rpcbind.socket rpcbind.service avahi-daemon.socket; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
  done
fi

mark_done
