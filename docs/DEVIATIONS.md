# Deviations from the CIS profiles

Every rule switched off in `scap/tailoring-l1.xml` or `scap/tailoring-l2.xml` is listed
here. Rule IDs are ComplianceAsCode (SSG) IDs; look them up in the HTML report or with
`oscap info` for their full description. CIS benchmark text is not reproduced.

If you add a rule to a tailoring file, add it here in the same commit.

## Level 1 and Level 2

| SSG rule | Why it is off |
|---|---|
| `grub2_password` | Needs a bootloader password baked into the image. That is a shared secret in every clone, which the image must not contain. Set one per VM after deploy if you need it; console access on AHV is already gated by Prism RBAC. |
| `ensure_root_password_configured` | Root has no password and stays locked. Accounts come from user-data with SSH keys, and sudo is the way to root. |
| `ensure_redhat_gpgkey_installed` | Checks for Red Hat's own release key, which a Rocky system never has. Rocky's key is installed and dnf verifies every package against it. |
| `service_systemd-journal-upload_enabled` | Needs the address of a central log server, which differs per site and per VM. Configure `systemd-journal-upload` or rsyslog forwarding in user-data or config management after deploy. |
| `sshd_limit_user_access` | Requires `AllowUsers`/`AllowGroups` in sshd. The image cannot know which accounts user-data will create, so any value would lock out the first user. Add it in user-data if you have a fixed admin group. |

## Level 2 only

| SSG rule | Why it is off |
|---|---|
| `sudo_remove_nopasswd` | Accounts have no password (key-only), so sudo without NOPASSWD would be unusable. cloud-init writes the sudo rule from user-data; the example uses NOPASSWD. If you set passwords in user-data, you can remove NOPASSWD there. |
| `kernel_module_overlayfs_disabled` | Podman and Buildah use the overlay storage driver, including rootless. Blocking overlayfs breaks the container host requirement. |

## Kept on purpose, with side effects worth knowing

These rules stay enabled. They are listed because they change behavior people notice.

| SSG rule | Effect |
|---|---|
| `sysctl_net_ipv6_conf_all_forwarding`, `sysctl_net_ipv4_ip_forward` (L2) | Forwarding is off at boot. Rootless Podman does not need it. Rootful bridge networks need it; netavark turns it on when it creates one, or add a sysctl drop-in in user-data. |
| `mount_option_tmp_noexec`, `mount_option_var_tmp_noexec`, `mount_option_dev_shm_noexec` | Scripts cannot be executed directly from these paths. Run them with `bash script.sh` or put them elsewhere. Rootless container storage lives in the user's home and is not affected. |
| `aide_build_database` | The AIDE baseline is built during the image build, so the first check on a clone reports the per-instance files (host keys, machine-id). Run `aide --init` from first-boot user-data if you want a per-VM baseline. |
| `ensure_journald_and_rsyslog_not_active_together` | Logging is journald only. rsyslog is installed but masked, so `/var/log/messages` and `/var/log/secure` are not written. Use `journalctl`, or unmask rsyslog in user-data if a tool needs those files. |
| `accounts_tmout` | Interactive shells time out when idle. |
| `auditd_data_disk_full_action` and friends (L2) | auditd can halt or single-user the system when `/var/log/audit` fills up. Size the LV accordingly (`lv_layout`). |
| `kernel_module_usb-storage_disabled`, `kernel_module_squashfs_disabled` (L2) and other module blocks | Those filesystems and devices cannot be used without an override in `/etc/modprobe.d`. |

## Not a CIS rule, but required by this image

- User namespaces stay enabled (`user.max_user_namespaces` > 0) for rootless Podman. No
  CIS Level 1 or 2 rule in the Rocky 10 SSG content disables them.
- `firewalld` allows only `ssh` inbound. The stock `dhcpv6-client` and `cockpit` services
  are removed. If you rely on DHCPv6, add `dhcpv6-client` back in user-data.
