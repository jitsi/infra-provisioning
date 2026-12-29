variable "tenancy_ocid" {}
variable "oracle_region" {}

provider "oci" {
  region = var.oracle_region
  tenancy_ocid = var.tenancy_ocid
}

variable "dns_region" {
  description = "Region whose endpoint serves DNS requests. Empty: the region of the stack."
  default = ""
}

provider "oci" {
  alias = "dns"
  region = var.dns_region != "" ? var.dns_region : var.oracle_region
  tenancy_ocid = var.tenancy_ocid
}

terraform {
  backend "s3" {
    skip_region_validation = true
    skip_credentials_validation = true
    skip_metadata_api_check = true
    force_path_style = true
  }
  required_providers {
      oci = {
          source  = "oracle/oci"
      }
  }
}
