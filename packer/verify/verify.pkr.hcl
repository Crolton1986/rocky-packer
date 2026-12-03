# Boots two throwaway VMs from the new image with the shipped example user-data, runs
# scripts/verify/checks.sh on each and downloads the results. No image is created.
# The wrappers then compare the two machine-ids.

variable "image_name" {
  type        = string
  description = "Image to verify (the name the build just published)."
}

variable "cis_level" {
  type    = number
  default = 1
}

variable "boot_type" {
  type    = string
  default = "uefi"
}

locals {
  repo_root = abspath("${path.root}/../..")
  clones    = { a = "verify-a", b = "verify-b" }
}

source "nutanix" "clone" {
  nutanix_endpoint = var.nutanix_endpoint
  nutanix_port     = var.nutanix_port
  nutanix_username = var.nutanix_username
  nutanix_password = var.nutanix_password
  nutanix_insecure = var.nutanix_insecure

  cluster_name = var.cluster_name
  os_type      = "Linux"
  cpu          = 2
  memory_mb    = 4096
  boot_type    = var.boot_type

  vm_disks {
    image_type        = "DISK_IMAGE"
    source_image_name = var.image_name
  }

  vm_nics {
    subnet_name = var.subnet_name
  }

  communicator         = "ssh"
  ssh_username         = "verify"
  ssh_private_key_file = var.ssh_private_key_file
  ssh_timeout          = "20m"

  image_skip       = true
  shutdown_command = "sudo systemctl poweroff"
}

build {
  dynamic "source" {
    for_each = local.clones
    labels   = ["nutanix.clone"]
    content {
      name    = "clone_${source.key}"
      vm_name = "packer-${source.value}-${var.image_name}"
      # Same template a user would deploy with; only the values differ.
      user_data = base64encode(templatefile("${local.repo_root}/cloud-init/example-user-data.yaml.tftpl", {
        hostname           = source.value
        admin_user         = "verify"
        ssh_authorized_key = var.ssh_public_key
      }))
    }
  }

  provisioner "file" {
    sources     = ["${local.repo_root}/scripts", "${local.repo_root}/scap"]
    destination = "/home/verify/"
  }

  provisioner "shell" {
    environment_vars = [
      "EXPECTED_HOSTNAME=${local.clones[trimprefix(source.name, "clone_")]}",
      "CIS_LEVEL=${var.cis_level}",
      "BUILD_DIR=/home/verify",
      "OUT_DIR=/home/verify/${source.name}",
    ]
    execute_command = "sudo env {{ .Vars }} bash '{{ .Path }}'"
    script          = "${local.repo_root}/scripts/verify/checks.sh"
    # checks.sh exits non-zero after printing every result; the download below still needs to run.
    valid_exit_codes = [0, 1]
  }

  # Packer downloads a directory as <destination>/<its own name>, whatever the slashes say, so
  # /home/verify/clone_a lands in output/verify/clone_a.
  provisioner "file" {
    direction   = "download"
    source      = "/home/verify/${source.name}/"
    destination = "${var.output_dir}/verify/"
  }
}
