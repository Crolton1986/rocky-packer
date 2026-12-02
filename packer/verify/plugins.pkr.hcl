packer {
  required_version = ">= 1.11.0"
  required_plugins {
    # No upper bound on purpose: wrappers run `packer init -upgrade` so every build uses
    # the newest plugin release. The exact version used lands in output/build-info.txt.
    nutanix = {
      version = ">= 1.3.1"
      source  = "github.com/nutanix-cloud-native/nutanix"
    }
  }
}
