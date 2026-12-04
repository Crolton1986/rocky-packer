# rocky-packer

Packer build for a hardened Rocky Linux 10 image on Nutanix AHV. One command takes the
newest official GenericCloud image, patches it, applies the CIS Server benchmark through
OpenSCAP, generalizes it, publishes it to the Prism Central image service, then boots two
clones to prove it works. Every build leaves a manifest and an OpenSCAP report.

Images are named `rocky-10.<minor>-cis-l<level>-YYYYMMDD-HHMM` (UTC) by default, for example
`rocky-10.3-cis-l1-20261202-1448`. Set `image_name` in your var file to call them anything else.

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

These steps run a build from your own machine. To run it from Jenkins (including the
monthly rebuild), read [Before you start](#before-you-start) and then jump to
[Running from Jenkins](#running-from-jenkins).

### Before you start

Prism Central side:

- A Prism Central user (or service account) that can create VMs and images on the cluster.
- A cluster whose CPUs support x86-64-v3 ([PITFALLS](docs/PITFALLS.md) has a quick check).
- A subnet with DHCP (or IPAM) where the temporary build VM gets an address your machine
  can reach over SSH (port 22).
- Prism Central needs internet access to download the Rocky base image, or a mirror
  (see `ROCKY_IMAGE_DIR_URL` below).

Your machine (or the Jenkins agent):

- Windows: Git for Windows and PowerShell 7.3 or newer. Both install with winget:

  ```powershell
  winget install --id Git.Git -e
  winget install --id Microsoft.PowerShell -e
  ```

  The script uses the `gpg.exe` that ships with Git and the OpenSSH client built into
  Windows 10/11. Run everything below from **PowerShell 7** (`pwsh`), not the older
  "Windows PowerShell" 5.1.
- Linux or macOS: `git`, `bash`, `curl`, `gpg`, `jq`, `ssh-keygen`, `unzip`, `sha256sum`.

You don't need to install Packer. The scripts download the newest release, check
HashiCorp's signature on it and keep it in `.tools/` inside the repo.

### 1. Get the repo

```bash
git clone https://github.com/crolton1986/rocky-packer.git
cd rocky-packer
```

The same two commands work in PowerShell. To update later, run `git pull` in that folder.

### 2. Create your settings file

Copy the example and fill in your Prism Central address and your cluster and subnet names
(as they appear in Prism):

```bash
cp example.pkrvars.hcl.example site.pkrvars.hcl
```

```powershell
Copy-Item example.pkrvars.hcl.example site.pkrvars.hcl
notepad site.pkrvars.hcl
```

Required: `nutanix_endpoint` (FQDN or IP, no `https://`), `cluster_name` and `subnet_name`.
Everything else is optional and listed under [Variables](#variables). `site.pkrvars.hcl` is
gitignored, so it never gets committed. Never put the API key or password in it.

### 3. Set your Prism Central credentials

Credentials live in environment variables for the current terminal window only, never in
a file. Close the window and they are gone; open a new one and you set them again.

The Prism Central address is already in `site.pkrvars.hcl` from step 2, so only the secret
goes here. The last line of each block asks for it: run it, paste or type the API key (or password) at the
prompt and press Enter. Nothing shows on screen while you type. That keeps the secret out
of your shell history.

Use **one** of the two options.

#### Option A: service account with an API key (recommended)

Create the service account and its API key in Prism Central (Admin Center, IAM, Service
Accounts) and give it a role that can create and delete VMs and images on the cluster.

Windows (PowerShell 7):

```powershell
$env:NUTANIX_API_KEY = Read-Host 'API key' -MaskInput
```

```text
API key: ****************        <- paste the key here, then Enter
```

Linux / macOS:

```bash
read -rsp 'API key: ' NUTANIX_API_KEY && export NUTANIX_API_KEY && echo
```

#### Option B: user name and password

Replace `svc-packer` with your Prism Central user name.

Windows (PowerShell 7):

```powershell
$env:NUTANIX_USERNAME = 'svc-packer'
$env:NUTANIX_PASSWORD = Read-Host 'Prism password' -MaskInput
```

```text
Prism password: ********        <- type the password here, then Enter
```

Linux / macOS:

```bash
export NUTANIX_USERNAME=svc-packer
read -rsp 'Prism password: ' NUTANIX_PASSWORD && export NUTANIX_PASSWORD && echo
```

To check what is set without printing the secret:

```powershell
Get-ChildItem env:NUTANIX_* | Select-Object Name
```

```bash
env | grep -o '^NUTANIX_[A-Z_]*'
```

If both `NUTANIX_API_KEY` and `NUTANIX_PASSWORD` are set the build stops and tells you;
clear one with `Remove-Item env:NUTANIX_PASSWORD` or `unset NUTANIX_PASSWORD`.

If Prism Central uses a self-signed certificate, add `nutanix_insecure = true` to your
settings file while testing, or better, trust its CA on your machine.

### 4. Check your setup (optional, about a minute)

```bash
./build.sh --lint
```

```powershell
./build.ps1 -Lint
```

This downloads Packer and the Nutanix plugin and validates the templates without touching
Prism. If it passes, your tools are in order.

### Ready to build

```bash
./build.sh -var-file site.pkrvars.hcl --check
```

```powershell
./build.ps1 -VarFile .\site.pkrvars.hcl -Check
```

A few seconds against Prism Central: it is reachable, the credentials work, the v4 APIs answer,
the cluster and subnet in your settings file each exist exactly once, and the image's tag
categories exist (created if missing). Every `fail` line says what to fix.

You don't have to run it: the first build on a Prism Central runs it, and stops before Packer
starts if anything fails. A passing check is remembered in `output/.ready/`, so later builds
skip it and print `Prism Central ready (checked <date>)`. It runs again when you change the
endpoint, cluster, subnet or credentials, after any failed run, and whenever you pass
`--check`.

### 5. Build

```bash
./build.sh -var-file site.pkrvars.hcl
```

```powershell
./build.ps1 -VarFile .\site.pkrvars.hcl
```

What happens: Prism Central imports the base image, a temporary VM named
`packer-rocky-10.x-cis-l1-YYYYMMDD-HHMM` boots, gets patched and hardened, and is captured as the
image `rocky-10.x-cis-l1-YYYYMMDD-HHMM` (or your `image_name`). Then two test VMs (`packer-verify-a-...`,
`packer-verify-b-...`) boot from the new image, get checked and are deleted. Plan for 30 to
60 minutes. The run ends with `verify passed`, the image is tagged as the latest of its stream
(see [Image channels](#image-channels)) and is ready in Prism under Images. If anything fails,
the script stops with an error and Packer deletes its VMs. An image that fails verify is
deleted too, so every image left in Prism passed it.

Other modes:

| Linux | Windows | What it does |
|---|---|---|
| `--skip-verify` | `-SkipVerify` | Build only, no test VMs |
| `--verify-only <image>` | `-VerifyOnly <image>` | Test an existing image, then promote it |
| `--no-promote` | `-NoPromote` | Build and verify, but don't tag the image latest |
| `--keep-failed` | `-KeepFailed` | Keep an image that fails verify, for troubleshooting |
| `--rollback <stream>` | `-Rollback <stream>` | Move the latest tag back one image (needs the var file) |
| `--check` | `-Check` | Is this Prism Central ready? ([Ready to build](#ready-to-build)) |
| `--lint` | `-Lint` | Format and validation checks only |

You can split the settings file in two, the Prism Central part (endpoint, cluster, subnet,
NTP) and the image part (distro, package mirror, stream, CIS level, sizes, disk layout), and
pass both:
`-var-file env.pkrvars.hcl -var-file setup.pkrvars.hcl` (Windows:
`-VarFile ".\env.pkrvars.hcl,.\setup.pkrvars.hcl"`, one `-VarFile`, since PowerShell refuses
it twice). A value in the later file wins. The
[local web UI](#local-web-ui) keeps them this way.

### Output

```
output/
  packer-manifest.json        Packer manifest (image name, base image, CIS level)
  build-info.txt              Packer and plugin versions actually used, base image, verify result,
                              stream and whether the image was promoted
  build/manifest.txt          OS, kernel, SSG/OpenSCAP versions, scan totals
  build/packages.tsv          every installed package and version
  build/oscap-report.html     CIS scan of the image (ARF XML next to it)
  build/oscap-failed-rules.txt
  verify/clone_a/checks.txt   PASS/FAIL per check on a deployed clone, plus its OpenSCAP report
  verify/clone_b/...
  SHA256SUMS
  runs/<run-id>/              one folder per run, kept across runs: build.log (everything the
                              run printed), run.txt (result, image, stream, verify, promoted),
                              build-info.txt and the verify results
```

`--run-id <name>` (`-RunId`) names the run's folder; the default is the UTC start time.

## Running from Jenkins

The [`Jenkinsfile`](Jenkinsfile) runs the same `build.sh` on a schedule (once a month) or on
demand. The steps below are done once, in the Jenkins web UI.

### 1. Agent

You need a **Linux** agent (the pipeline uses `sh`; Windows agents are not supported by this
Jenkinsfile). Give it the label `packer-linux`, or change the label at the top of the
Jenkinsfile. The agent needs:

- `git`, `bash`, `curl`, `gpg`, `ssh-keygen`, `unzip`, `sha256sum`. On Rocky or RHEL:
  `dnf install -y git curl gnupg2 jq openssh-clients unzip`
- HTTPS to Prism Central (port 9440), `releases.hashicorp.com`, `checkpoint-api.hashicorp.com`,
  `api.github.com` and `github.com` (Packer plugin download), and `dl.rockylinux.org` (or your mirror)
- SSH (port 22) to the build subnet, because Packer connects from the agent to the build VM

Jenkins plugins used: Pipeline, Git, Credentials Binding, Timestamper and Workspace Cleanup.
Most installs have them already (Manage Jenkins, Plugins, Installed).

### 2. Credentials

Manage Jenkins, Credentials, pick a store and domain (for example System, Global), then
Add Credentials twice. The IDs must match exactly, or edit them in the Jenkinsfile.

| Kind | ID | What to enter |
|---|---|---|
| Secret text | `nutanix-api-key` | The service account's API key in the Secret field |
| Secret file | `rocky-pkrvars` | Upload your filled-in `site.pkrvars.hcl` (from quickstart step 2); it carries the Prism Central address |

Using a user name and password instead of an API key: add a **Username with password**
credential with ID `nutanix-pc`, then in the Jenkinsfile replace the
`NUTANIX_API_KEY = credentials('nutanix-api-key')` line with
`NUTANIX = credentials('nutanix-pc')` and uncomment the `export NUTANIX_USERNAME=...` line.
Both spots are marked with comments.

Jenkins masks these values in the build log. They never go into the repo.

### 3. Pipeline job

1. New Item, enter a name (for example `rocky10-cis-image`), choose **Pipeline**, OK.
2. Under Pipeline, set Definition to **Pipeline script from SCM**, SCM **Git**.
3. Repository URL: the clone URL of this repo (or your fork). Add a credential only if the
   repo is private.
4. Branch Specifier: the branch you want to build, for example `*/main`.
5. Script Path: `Jenkinsfile`. Save.

### 4. First run

Click **Build Now** once. The first run only loads the Jenkinsfile, so Jenkins learns the
`CIS_LEVEL` and `SKIP_VERIFY` parameters and the monthly schedule. Every later run shows
**Build with Parameters**:

- `CIS_LEVEL`: 1 or 2 (overrides `cis_level` in your var file)
- `SKIP_VERIFY`: build without the two test VMs

The pipeline runs `build.sh --lint`, then the build and verify. Open the run's Console Output
to follow it. When it finishes, the run page lists the files from `output/` under Build
Artifacts (manifest, package list, OpenSCAP reports, verify results, SHA256SUMS). A run is
green only if the image was built and both test VMs passed.

### 5. Schedule

The Jenkinsfile sets `cron('H H 1 * *')`: once on the 1st of every month, at a time Jenkins
picks to spread load. Change that line to adjust it. Each run produces a new image named
with that day's date; old images stay in Prism until you delete them.

The `PROMOTE` parameter (on by default) tags the image latest after verify passes. For two
Prism Centrals, make one job per Prism Central, each with its own `rocky-pkrvars` (and API
key) credential. The tagging works the same on both.

## Image channels

Every image has a unique dated name, so consumers need a fixed way to ask "which image do I
deploy?" That answer lives in Prism categories, set by the build and kept separately on each
Prism Central:

| Category | Value | On which images |
|---|---|---|
| `image-stream` | `rocky10-cis-l1` | every image of that stream that passed verify |
| `image-channel` | `rocky10-cis-l1-latest` | the one image to deploy |
| `image-channel` | `rocky10-cis-l1-revoked` | images taken back by a rollback |

The stream is `image_stream` from the var file (default `rocky10-cis-l{level}`, so
`rocky10-cis-l1` or `rocky10-cis-l2`). Another OS or profile only needs its own stream name.

**Promotion** happens on its own after verify passes: the new image gets the `-latest` tag
first, then the old one loses it. If tagging fails, the old image stays latest and the build
fails.

**Rollback** is one command when the latest image turns out bad:

```bash
./build.sh -var-file site.pkrvars.hcl --rollback rocky10-cis-l1
```

```powershell
./build.ps1 -VarFile .\site.pkrvars.hcl -Rollback rocky10-cis-l1
```

The bad image gets `-revoked` (and is kept, so you can find out what went wrong); the newest
verified image before it gets `-latest`. A revoked image is never picked again unless you
promote it with `--force`.

**Looking it up** from a script, Terraform wrapper or pipeline:

```bash
tools/image-channel.sh --var-file site.pkrvars.hcl latest rocky10-cis-l1
```

It prints the image name and its UUID, tab-separated, and exits 0. Exit 2 means no image
carries the tag, exit 3 means several do (a promotion is running or was interrupted: wait a
minute, then re-run it). `list <stream>` shows every image of a stream with its state.
`tools/ImageChannel.ps1` takes the same commands on Windows. Both read the credentials and the
Prism Central address the same way the build does.

`check [stream...]` tells you whether a Prism Central is ready to build on before you spend
an hour finding out: it reaches it, tests the credentials and the v4 APIs, finds the var
file's cluster and subnet (exactly one of each), creates the stream's categories if they are
missing, and fails if a stream has two latest images. Each line is `ok`, `fail` with the fix,
or `skip` for what can't be tested without changing anything (whether Prism can download the
base image, and image update permission). Exit 0 ready, 1 not.

The Prism account needs View and Create Category, and View, Update and Delete Image, on top of
what the build needs. If the build is interrupted halfway, re-running the same command fixes
the tags; [DESIGN](docs/DESIGN.md#image-channels) has the details.

## Local web UI

A small web page for the same jobs, run on your own machine: which image each Prism Central
has tagged latest, the history of every build with its log and verify results, and buttons
to start a build, roll back, or make a revoked image latest again. There is no central
server; each person runs their own copy with their own API keys.

```powershell
Install-Module -Name Pode -Scope CurrentUser   # once, no admin needed
./ui/Start-ImageUi.ps1
```

Then open `http://localhost:8090`. It listens on localhost only and has no sign-in, so only
your computer can reach it. Needs PowerShell 7.4+; builds it starts run `build.ps1` on
Windows and `build.sh` elsewhere, so the build requirements above still apply.

The UI keeps two things apart:

- **Prism Centrals** (Settings) are where you build: address, cluster, subnet, optional NTP
  servers, and an API key. "Fill in" copies these from an existing var file. Saving
  runs the [readiness check](#ready-to-build) and shows each line of it; the badge says Ready
  or Not ready. Builds reuse a passing check until the settings or the key change or a build
  fails, then check again on their own. "Check again" runs it now.
- **Image setups** (Setups) are what you build: [distro](#distros), optional package mirror,
  stream, CIS level, image name, build VM size, disk size, the separate filesystems, hooks.
  The mirror lives here because a mirror serves one distro. Changing the distro also changes
  the stream and image name while they still hold the old distro's defaults. Distros without
  a build path yet show in the list but can't be picked. A Prism Central saved with a mirror
  before this keeps passing it to builds (a setup's mirror wins) until it is saved again;
  Settings says to move it. They hold no Prism Central settings, so one setup
  builds on either Prism Central. The form checks what Packer would reject (and that the disk
  fits the filesystems) before you save.

A build is one setup on one Prism Central: pick the setup on Images and press Build. The UI
passes the Prism Central's var file and the setup's var file to `build.sh`/`build.ps1`.

Setups are stored in `ui/data/setups/<name>.pkrvars.hcl`. To share them, "Export zip" (and
"Import zip" on another machine), or set a setup repository on Settings and use "Send to git"
on a setup: the UI commits just that file to the repository and folder you named, with your
own git sign-in (SSH key or credential helper; the UI stores no token), and "Pull from git"
brings setups back. Prism Central settings never leave your machine.

Keys are stored encrypted in `ui/data/` (gitignored): with Windows DPAPI, or elsewhere
with AES-256-GCM and a key in `~/.config/rocky-packer-ui/master.key`
(`IMAGEUI_MASTER_KEY_FILE` points somewhere else). The key is handed only to the build it
starts, never written to its environment or a log.

Each Prism Central builds into its own folder, `output/<name>/`, with its run history under
`output/<name>/runs/`. One build runs at a time. Everything the UI does is listed on
**History** (`ui/data/audit.jsonl`).

## Distros

`distro` in the var file (or the image setup in the UI) picks what to build. Each distro is
one file in [distros/](distros): where its base image comes from, which key signs it, its
repo files (for `repo_mirror_url`), its SCAP data stream, CIS profiles and tailoring, and its
default `image_stream` and `image_name`.

| `distro` | Distro | Status |
|---|---|---|
| `rocky10` (default) | Rocky Linux 10 | Built from the GenericCloud-LVM image |
| `rocky9` | Rocky Linux 9 | Not built yet: needs an install from the ISO |
| `alma9`, `alma10` | AlmaLinux 9, 10 | Not built yet: needs an install from the ISO |
| `ubuntu2404` | Ubuntu 24.04 LTS | Not built yet: needs an install from the ISO |

Only Rocky 10 publishes a cloud image with LVM, which the separate CIS filesystems are carved
from. The others ship cloud images without LVM, so they will install from the ISO with the
filesystems made at install time ([DESIGN](docs/DESIGN.md#distros)). Until then the wrappers
stop at once on them, before anything is created in Prism.

## Variables

Credentials come from the environment only: `NUTANIX_API_KEY` (service account) or
`NUTANIX_USERNAME` and `NUTANIX_PASSWORD`. The Prism Central address goes in your var file
(`nutanix_endpoint`); a `NUTANIX_ENDPOINT` environment variable also works and is used when the
var file doesn't set it. With an API key the wrappers pass the fixed
username `X-ntnx-api-key` and the key as the password, which is how the Nutanix plugin
(v1.1.4 and later) authenticates service accounts. If you call Packer directly, do the same.

| Variable | Default | Purpose |
|---|---|---|
| `nutanix_endpoint` | required | Prism Central FQDN or IP (or env `NUTANIX_ENDPOINT`) |
| `cluster_name` | required | AHV cluster for the temporary build and verify VMs |
| `subnet_name` | required | Subnet for those VMs (DHCP or IPAM, reachable over SSH) |
| `distro` | `rocky10` | Which distro to build, see [Distros](#distros) |
| `cis_level` | `1` | CIS Server level, `1` or `2` |
| `ntp_servers` | `[]` | chrony servers; empty keeps the Rocky pool |
| `repo_mirror_url` | `""` | Mirror of the distro's repos (Rocky 10: of `https://dl.rockylinux.org/pub/rocky`); belongs with the image setup |
| `disk_size_gb` | `40` | Image disk size; must hold root (10 GiB) plus `lv_layout` |
| `lv_layout` | see `packer/build/variables.pkr.hcl` | Separate filesystems: mount, size, options |
| `cpu`, `memory_mb` | `2`, `4096` | Build VM size (not baked into the image) |
| `boot_type` | `uefi` | `legacy`, `uefi` or `secure_boot` |
| `image_name` | the distro's, for Rocky 10 `rocky-{minor}-cis-l{level}-{date}-{time}` | Image name; placeholders `{minor}`, `{level}`, `{date}`, `{time}` (UTC). A fixed name (no `{date}`/`{time}`) needs `force_deregister = true` to replace last month's image |
| `force_deregister` | `false` | Replace an image with the same name instead of failing |
| `image_stream` | the distro's, for Rocky 10 `rocky10-cis-l{level}` | Stream for the [image channel](#image-channels) tags; `{level}` becomes the CIS level |
| `enable_hooks` | `false` | Run `hooks/*.sh` before hardening, see [hooks/README.md](hooks/README.md) |
| `nutanix_port` | `9440` | Prism Central port |
| `nutanix_insecure` | `false` | Skip TLS verification of Prism Central |

The wrappers set `base_image_url`, `base_image_sha256`, `os_minor` (the base image's release,
for example `10.3`; called `rocky_minor` before distros were added), `image_date`,
`ssh_private_key_file`, `ssh_public_key` and `output_dir`. To build from a mirror of the
Rocky 10 image directory, set `ROCKY_IMAGE_DIR_URL` (each distro file names its variable in
`base.dir_url_env`). Prism Central downloads the base image
itself, so that URL must be reachable from Prism Central.

## Deploying from Prism Central

1. VMs, Create VM. Pick the cluster, at least 1 vCPU and 2 GiB RAM.
2. Disks: Attach Disk, type Disk, operation Clone from Image, choose `rocky-10.x-cis-l1-YYYYMMDD-HHMM`.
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
# The image tagged rocky10-cis-l1-latest: tools/image-channel.sh latest rocky10-cis-l1 | cut -f1
data "nutanix_image" "rocky" { image_name = "rocky-10.3-cis-l1-20261202-1448" }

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
build.sh, build.ps1       wrappers: Packer download, base image check, build, verify, promote
Jenkinsfile               monthly rebuild example
packer/build/             image build template
packer/verify/            two-clone verify template (creates no image)
scripts/provision/        numbered build steps, run in order
scripts/verify/checks.sh  checks run on each clone
scap/                     OpenSCAP tailoring, one file per CIS level
cloud-init/               build-time and example user-data
hooks/                    optional vendor hooks (off by default)
distros/                  one definition per distro: base image, signing key, repos, SCAP content
keys/                     distro and HashiCorp public signing keys
ui/                       local web UI (Pode): Prism Centrals, image setups, builds, rollback
tools/                    image channel tags (image-channel.sh, ImageChannel.ps1/.psm1)
tests/                    image channel tests against a mock Prism Central
docs/                     DESIGN, DEVIATIONS, PITFALLS
```

## License

Apache License 2.0, see [LICENSE](LICENSE). CIS Benchmark text is not included; the
hardening content comes from the open-source [ComplianceAsCode](https://github.com/ComplianceAsCode/content)
project as packaged by Rocky Linux.
