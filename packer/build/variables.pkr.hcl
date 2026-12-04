# Base image. build.sh / build.ps1 resolve the newest base image of the distro (distros/),
# verify its signed checksum and pass these three values in. Set them yourself only for a mirror.
variable "base_image_url" {
  type        = string
  description = "URL Prism Central downloads the base qcow2 from."
}

variable "base_image_sha256" {
  type        = string
  description = "SHA256 of the base qcow2, taken from the GPG-verified CHECKSUM file."
  validation {
    condition     = can(regex("^[0-9a-f]{64}$", var.base_image_sha256))
    error_message = "The base_image_sha256 value must be 64 lowercase hex characters."
  }
}

variable "os_minor" {
  type        = string
  description = "Release of the base image, e.g. 10.3. Used in the image name and checked after the update."
  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.os_minor))
    error_message = "The os_minor value must look like 10.3."
  }
}

variable "distro" {
  type        = string
  default     = "rocky10"
  description = "Which distro to build: the name of a file in distros/ (rocky10.json and so on)."
  validation {
    condition     = can(regex("^[a-z][a-z0-9]*$", var.distro))
    error_message = "The distro value must be the name of a file in distros/, like rocky10."
  }
}

variable "image_name" {
  type        = string
  default     = ""
  description = <<-EOT
    Name of the published image. Empty uses the distro's default (distros/<distro>.json), for
    Rocky 10 rocky-{minor}-cis-l{level}-{date}-{time}. Placeholders: {minor} (e.g. 10.3), {level} (CIS level 1 or 2),
    {date} (YYYYMMDD, UTC), {time} (HHMM, UTC). Everything else is literal. A fixed name
    without {date} and {time} collides with the previous build unless force_deregister = true.
  EOT
  validation {
    condition     = var.image_name == "" || (can(regex("^([A-Za-z0-9._-]|\\{(minor|level|date|time)\\})+$", var.image_name)) && length(var.image_name) <= 80)
    error_message = "The image_name may only use letters, digits, '.', '_', '-' and the placeholders {minor}, {level}, {date}, {time}, up to 80 characters."
  }
}

variable "image_stream" {
  type        = string
  default     = ""
  description = <<-EOT
    Empty uses the distro's default (distros/<distro>.json), for Rocky 10 rocky10-cis-l{level}.
    Stream the image belongs to, for the image-channel tags in Prism (README, "Image channels"):
    lowercase OS and major version, then the profile, hyphen separated. {level} becomes the CIS
    level. After verify passes the image is tagged image-channel=<stream>-latest.
  EOT
  validation {
    condition = var.image_stream == "" || (
      can(regex("^[a-z][a-z0-9]*[0-9]-[a-z0-9]+(-[a-z0-9]+)*$", replace(var.image_stream, "{level}", "1")))
      && length(replace(var.image_stream, "{level}", "1")) <= 40
      && !can(regex("-(latest|revoked)$", var.image_stream))
    )
    error_message = "The image_stream must look like rocky10-cis-l1 (lowercase OS and major version, then the profile; letters, digits and hyphens, {level} allowed), at most 40 characters, and must not end in -latest or -revoked."
  }
}

variable "image_date" {
  type        = string
  default     = ""
  description = "YYYYMMDD used in the image name. Empty means today (UTC)."
}

variable "image_time" {
  type        = string
  default     = ""
  description = "HHMM used in the image name. Empty means now (UTC)."
}

variable "force_deregister" {
  type        = bool
  default     = false
  description = "Replace an existing image with the same name instead of failing."
}

variable "cis_level" {
  type        = number
  default     = 1
  description = "CIS Server level: 1 (default) or 2."
  validation {
    condition     = contains([1, 2], var.cis_level)
    error_message = "The cis_level value must be 1 or 2."
  }
}

variable "repo_mirror_url" {
  type        = string
  default     = ""
  description = "Optional internal mirror of the distro's repositories (for Rocky 10, of https://dl.rockylinux.org/pub/rocky). Empty keeps the public mirrorlist. Set it in the image setup: a mirror serves one distro."
}

variable "ntp_servers" {
  type        = list(string)
  default     = []
  description = "NTP servers baked into chrony. Empty keeps the distro pool."
}

variable "cpu" {
  type    = number
  default = 2
}

variable "memory_mb" {
  type    = number
  default = 4096
}

variable "disk_size_gb" {
  type        = number
  default     = 40
  description = "Disk size of the image. Must fit the root LV (about 10 GiB) plus every LV in lv_layout."
}

variable "boot_type" {
  type        = string
  default     = "uefi"
  description = "legacy, uefi or secure_boot. The GenericCloud image boots all three."
}

variable "lv_layout" {
  type = list(object({
    mount   = string
    size_gb = number
    options = string
  }))
  description = "Separate filesystems created from free space in the root VG. Order matters: parents first."
  default = [
    { mount = "/home", size_gb = 2, options = "nodev,nosuid" },
    { mount = "/var", size_gb = 10, options = "nodev,nosuid" },
    { mount = "/var/tmp", size_gb = 3, options = "nodev,nosuid,noexec" },
    { mount = "/var/log", size_gb = 4, options = "nodev,nosuid,noexec" },
    { mount = "/var/log/audit", size_gb = 2, options = "nodev,nosuid,noexec" },
  ]
}

variable "enable_hooks" {
  type        = bool
  default     = false
  description = "Run hooks/*.sh (vendor agents and similar) before hardening."
}
