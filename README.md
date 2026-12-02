# rocky-packer

Packer build for a hardened Rocky Linux 10 image on Nutanix AHV. One command takes the
newest official GenericCloud image, patches it, applies the CIS Server benchmark through
OpenSCAP, generalizes it, publishes it to the Prism Central image service, then boots two
clones to prove it works. Every build leaves a manifest and an OpenSCAP report.

Images are named `rocky-10.<minor>-cis-YYYYMMDD`, for example `rocky-10.3-cis-20261202`.

## What you get

- Rocky Linux 10 (x86-64-v3, see [PITFALLS](docs/PITFALLS.md)), fully patched at build time
- CIS Server Level 1 by default, Level 2 with `cis_level = 2`; skipped rules in [DEVIATIONS](docs/DEVIATIONS.md)
- Separate LVs for `/home`, `/var`, `/var/tmp`, `/var/log`, `/var/log/audit`; `/tmp` on tmpfs
- firewalld on, inbound limited to SSH; sshd is the only network listener
- No users, passwords or keys baked in; root login and SSH password auth off
- cloud-init with ConfigDrive and NoCloud; accounts and hostname come from user-data
- UTC, chrony on with configurable servers
- Repos follow `$releasever`, optional internal mirror
- Usable as a container host: user namespaces stay on, overlayfs stays loadable

## Quickstart

You need network access to Prism Central and to the internet (or your mirrors), and a
subnet with DHCP where the build VM can reach back to you over SSH.

Linux or macOS: `bash`, `curl`, `gpg`, `ssh-keygen`, `unzip`, `sha256sum`.
Windows: PowerShell 7.3+, Git for Windows (the script uses the `gpg.exe` it ships in
`Git\usr\bin`, no separate install) and the built-in OpenSSH client (`ssh-keygen.exe`).

Packer does not need to be installed. The wrappers download the newest release, check its
signature against HashiCorp's key in `keys/`, and keep it in `.tools/`.

1. Create your var file:

   ```bash
   cp example.pkrvars.hcl.example site.pkrvars.hcl
   ```

2. Set credentials in the environment (never in a file in this repo).

   Linux:

   ```bash
   export NUTANIX_ENDPOINT=prism-central.example.internal NUTANIX_USERNAME=svc-packer
   read -rsp 'Prism password: ' NUTANIX_PASSWORD && export NUTANIX_PASSWORD
   ```

   Windows:

   ```powershell
   $env:NUTANIX_ENDPOINT = 'prism-central.example.internal'
   $env:NUTANIX_USERNAME = 'svc-packer'
   $env:NUTANIX_PASSWORD = Read-Host 'Prism password' -MaskInput
   ```

3. Build and verify:

   ```bash
   ./build.sh -var-file site.pkrvars.hcl
   ```

   ```powershell
   ./build.ps1 -VarFile .\site.pkrvars.hcl
   ```

A build takes roughly 30 to 60 minutes, most of it `dnf upgrade`, OpenSCAP and AIDE.
Other modes: `--skip-verify` / `-SkipVerify`, `--verify-only <image>` / `-VerifyOnly <image>`,
and `./build.sh --lint` for formatting, validation and shellcheck without touching Nutanix.

### Output

```
output/
  packer-manifest.json        Packer manifest (image name, base image, CIS level)
  build-info.txt              Packer and plugin versions actually used, base image, verify result
  build/manifest.txt          OS, kernel, SSG/OpenSCAP versions, scan totals
  build/packages.tsv          every installed package and version
  build/oscap-report.html     CIS scan of the image (ARF XML next to it)
  build/oscap-failed-rules.txt
  verify/clone_a/checks.txt   PASS/FAIL per check on a deployed clone, plus its OpenSCAP report
  verify/clone_b/...
  SHA256SUMS
```

## Variables

Credentials: `NUTANIX_ENDPOINT`, `NUTANIX_USERNAME`, `NUTANIX_PASSWORD` environment variables.
For a Prism Central service account, set the username to `X-ntnx-api-key` and the password
to the API key.

| Variable | Default | Purpose |
|---|---|---|
| `cluster_name` | required | AHV cluster for the temporary build and verify VMs |
| `subnet_name` | required | Subnet for those VMs (DHCP or IPAM, reachable over SSH) |
| `cis_level` | `1` | CIS Server level, `1` or `2` |
| `ntp_servers` | `[]` | chrony servers; empty keeps the Rocky pool |
| `repo_mirror_url` | `""` | Mirror equivalent to `https://dl.rockylinux.org/pub/rocky` |
| `disk_size_gb` | `40` | Image disk size; must hold root (10 GiB) plus `lv_layout` |
| `lv_layout` | see `packer/build/variables.pkr.hcl` | Separate filesystems: mount, size, options |
| `cpu`, `memory_mb` | `2`, `4096` | Build VM size (not baked into the image) |
| `boot_type` | `uefi` | `legacy`, `uefi` or `secure_boot` |
| `image_name_prefix` | `rocky` | First part of the image name |
| `force_deregister` | `false` | Replace an image with the same name instead of failing |
| `enable_hooks` | `false` | Run `hooks/*.sh` before hardening, see [hooks/README.md](hooks/README.md) |
| `nutanix_port` | `9440` | Prism Central port |
| `nutanix_insecure` | `false` | Skip TLS verification of Prism Central |

The wrappers set `base_image_url`, `base_image_sha256`, `rocky_minor`, `image_date`,
`ssh_private_key_file`, `ssh_public_key` and `output_dir`. To build from a mirror of the
Rocky image directory, set `ROCKY_IMAGE_DIR_URL`. Prism Central downloads the base image
itself, so that URL must be reachable from Prism Central.

## Deploying from Prism Central

1. VMs, Create VM. Pick the cluster, at least 1 vCPU and 2 GiB RAM.
2. Disks: Attach Disk, type Disk, operation Clone from Image, choose `rocky-10.x-cis-YYYYMMDD`.
   A larger disk shows up as free space in the root VG; extend whichever LV needs it
   (`growpart /dev/sda <n> && pvresize ... && lvextend -r -L +10G <vg>/var`).
3. Set the VM timezone to UTC (see [PITFALLS](docs/PITFALLS.md)).
4. Guest customization: Cloud-init (Linux), paste user-data. Start from
   [`cloud-init/example-user-data.yaml.tftpl`](cloud-init/example-user-data.yaml.tftpl) and
   replace `${hostname}`, `${admin_user}` and `${ssh_authorized_key}`. Without user-data you
   get a VM nobody can log in to, by design.
5. For a static IP, add the pieces from
   [`cloud-init/example-static-ip.yaml.tftpl`](cloud-init/example-static-ip.yaml.tftpl).

After boot, `cloud-init status --long` and `/var/lib/firstboot/status` tell you whether
first boot worked.

## Terraform example

```hcl
terraform {
  required_providers {
    nutanix = { source = "nutanix/nutanix" }
  }
}

provider "nutanix" {} # reads NUTANIX_ENDPOINT, NUTANIX_USERNAME, NUTANIX_PASSWORD

data "nutanix_cluster" "this" { name = "cluster-01" }
data "nutanix_subnet" "this" { subnet_name = "app-subnet" }
data "nutanix_image" "rocky" { image_name = "rocky-10.3-cis-20261202" }

resource "nutanix_virtual_machine" "app" {
  name                 = "app-01"
  cluster_uuid         = data.nutanix_cluster.this.id
  num_sockets          = 2
  num_vcpus_per_socket = 1
  memory_size_mib      = 4096
  hardware_clock_timezone = "UTC"

  disk_list {
    data_source_reference = { kind = "image", uuid = data.nutanix_image.rocky.id }
    disk_size_mib         = 40 * 1024
  }

  nic_list { subnet_uuid = data.nutanix_subnet.this.id }

  guest_customization_cloud_init_user_data = base64encode(templatefile(
    "${path.module}/example-user-data.yaml.tftpl", {
      hostname           = "app-01"
      admin_user         = "admin"
      ssh_authorized_key = file("~/.ssh/id_ed25519.pub")
  }))
}
```

## Repository layout

```
build.sh, build.ps1       wrappers: Packer download, base image check, build, verify
Jenkinsfile               monthly rebuild example
packer/build/             image build template
packer/verify/            two-clone verify template (creates no image)
scripts/provision/        numbered build steps, run in order
scripts/verify/checks.sh  checks run on each clone
scap/                     OpenSCAP tailoring, one file per CIS level
cloud-init/               build-time and example user-data
hooks/                    optional vendor hooks (off by default)
keys/                     Rocky 10 and HashiCorp public signing keys
docs/                     DESIGN, DEVIATIONS, PITFALLS
```

## License

Apache License 2.0, see [LICENSE](LICENSE). CIS Benchmark text is not included; the
hardening content comes from the open-source [ComplianceAsCode](https://github.com/ComplianceAsCode/content)
project as packaged by Rocky Linux.
