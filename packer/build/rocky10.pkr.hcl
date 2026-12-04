locals {
  # The distro definition (distros/<distro>.json): defaults, repo layout, SCAP content.
  d          = jsondecode(file("${local.repo_root}/distros/${var.distro}.json"))
  image_date = var.image_date != "" ? var.image_date : formatdate("YYYYMMDD", timestamp())
  image_time = var.image_time != "" ? var.image_time : formatdate("hhmm", timestamp())
  # Fill the {minor}, {level}, {date} and {time} placeholders in var.image_name.
  name_tpl   = var.image_name != "" ? var.image_name : local.d.image_name
  name_minor = replace(local.name_tpl, "{minor}", var.os_minor)
  name_level = replace(local.name_minor, "{level}", "${var.cis_level}")
  name_date  = replace(local.name_level, "{date}", local.image_date)
  image_name = replace(local.name_date, "{time}", local.image_time)
  # Stream for the image-channel tags; tools/image-channel.sh reads it from the manifest.
  image_stream = replace(var.image_stream != "" ? var.image_stream : local.d.stream, "{level}", "${var.cis_level}")
  build_dir    = "/home/packer/build"
  repo_root    = abspath("${path.root}/../..")

  # Every provisioning script gets the same environment.
  build_env = [
    "BUILD_DIR=${local.build_dir}",
    "OS_MINOR=${var.os_minor}",
    "CIS_LEVEL=${var.cis_level}",
    "REPO_MIRROR_URL=${var.repo_mirror_url}",
    "REPO_GLOB=${local.d.repo.glob}",
    "REPO_BASEURL=${local.d.repo.baseurl}",
    "SSG_DATASTREAMS=${join(" ", local.d.scap.datastreams)}",
    "CIS_PROFILE=${local.d.scap.profiles["${var.cis_level}"]}",
    "SCAP_TAILORING=${replace(local.d.scap.tailoring, "{level}", "${var.cis_level}")}",
    "NTP_SERVERS=${join(" ", var.ntp_servers)}",
    "LV_LAYOUT=${join(" ", [for l in var.lv_layout : "${l.mount}:${l.size_gb}:${l.options}"])}",
    "ENABLE_HOOKS=${var.enable_hooks}",
    "IMAGE_NAME=${local.image_name}",
    "BASE_IMAGE_URL=${var.base_image_url}",
    "BASE_IMAGE_SHA256=${var.base_image_sha256}",
  ]
  sudo_exec = "chmod +x {{ .Path }}; sudo env {{ .Vars }} bash '{{ .Path }}'"
  # /tmp is noexec after the first reboot, and Packer uploads every script there, so run each
  # one through bash instead of executing it.
  user_exec = "{{ .Vars }} bash '{{ .Path }}'"
}

source "nutanix" "rocky10" {
  nutanix_endpoint = var.nutanix_endpoint
  nutanix_port     = var.nutanix_port
  nutanix_username = var.nutanix_username
  nutanix_password = var.nutanix_password
  nutanix_insecure = var.nutanix_insecure

  cluster_name  = var.cluster_name
  os_type       = "Linux"
  vm_name       = "packer-${local.image_name}"
  cpu           = var.cpu
  memory_mb     = var.memory_mb
  boot_type     = var.boot_type
  boot_priority = "disk"

  vm_disks {
    image_type                 = "DISK_IMAGE"
    source_image_uri           = var.base_image_url
    source_image_checksum      = var.base_image_sha256
    source_image_checksum_type = "sha256"
    source_image_delete        = true
    disk_size_gb               = var.disk_size_gb
  }

  vm_nics {
    subnet_name = var.subnet_name
  }

  # Temporary build user, removed by the finalize step. Key only, no passwords.
  user_data = base64encode(templatefile("${local.repo_root}/cloud-init/build-user-data.yaml.tftpl", {
    ssh_public_key = var.ssh_public_key
  }))

  communicator         = "ssh"
  ssh_username         = "packer"
  ssh_private_key_file = var.ssh_private_key_file
  ssh_timeout          = "20m"

  image_name           = local.image_name
  image_description    = "${local.d.label} (${var.os_minor}), CIS Server L${var.cis_level} (OpenSCAP SSG), cloud-init ConfigDrive/NoCloud. Built ${local.image_date}-${local.image_time} UTC."
  force_deregister     = var.force_deregister
  fail_if_image_exists = !var.force_deregister

  shutdown_command = "sudo /usr/local/sbin/image-finalize"
  shutdown_timeout = "10m"
}

build {
  sources = ["source.nutanix.rocky10"]

  provisioner "shell" {
    inline          = ["mkdir -p ${local.build_dir}", "cloud-init status --wait >/dev/null || true"]
    execute_command = local.user_exec
  }

  provisioner "file" {
    sources     = ["${local.repo_root}/scripts", "${local.repo_root}/scap", "${local.repo_root}/hooks"]
    destination = "${local.build_dir}/"
  }

  provisioner "shell" {
    environment_vars = local.build_env
    execute_command  = local.sudo_exec
    scripts = [
      "${local.repo_root}/scripts/provision/00-repos.sh",
      "${local.repo_root}/scripts/provision/10-update.sh",
      "${local.repo_root}/scripts/provision/20-lvm-layout.sh",
    ]
  }

  # Reboot onto the new kernel and the new /var, /home and friends.
  provisioner "shell" {
    inline            = ["sudo systemctl reboot"]
    execute_command   = local.user_exec
    expect_disconnect = true
    skip_clean        = true
  }

  provisioner "shell" {
    pause_before     = "30s"
    environment_vars = local.build_env
    execute_command  = local.sudo_exec
    scripts = [
      "${local.repo_root}/scripts/provision/21-lvm-cleanup.sh",
      "${local.repo_root}/scripts/provision/30-base.sh",
      "${local.repo_root}/scripts/provision/50-hooks.sh",
      "${local.repo_root}/scripts/provision/40-harden.sh",
    ]
  }

  # Some CIS settings (kernel args, mount options, audit) only apply after a reboot.
  provisioner "shell" {
    inline            = ["sudo systemctl reboot"]
    execute_command   = local.user_exec
    expect_disconnect = true
    skip_clean        = true
  }

  provisioner "shell" {
    pause_before     = "30s"
    environment_vars = concat(local.build_env, ["HARDEN_MODE=report"])
    execute_command  = local.sudo_exec
    scripts = [
      "${local.repo_root}/scripts/provision/40-harden.sh",
      "${local.repo_root}/scripts/provision/60-manifest.sh",
    ]
  }

  # Packer downloads a directory as <destination>/<its own name>, whatever the slashes say, so
  # /var/tmp/build lands in output/build.
  provisioner "file" {
    direction   = "download"
    source      = "/var/tmp/build/"
    destination = "${var.output_dir}/"
  }

  provisioner "shell" {
    environment_vars = local.build_env
    execute_command  = local.sudo_exec
    script           = "${local.repo_root}/scripts/provision/90-generalize.sh"
  }

  post-processor "manifest" {
    output     = "${var.output_dir}/packer-manifest.json"
    strip_path = true
    custom_data = {
      image_name        = local.image_name
      image_stream      = local.image_stream
      distro            = var.distro
      os_minor          = var.os_minor
      cis_level         = "${var.cis_level}"
      base_image_url    = var.base_image_url
      base_image_sha256 = var.base_image_sha256
    }
  }
}
