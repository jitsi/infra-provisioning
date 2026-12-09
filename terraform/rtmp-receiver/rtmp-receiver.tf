// Network pieces of the publish-only RTMPS receiver (nomad/rtmp-receiver.hcl):
// - a reserved public IP, attached at boot to the node of the rtmp-receiver Nomad pool, which
//   picks it by its shard-role tag (terraform/nomad-instance-pool, POOL_USE_EIP),
// - an NSG for that pool that opens the RTMPS port to the given sources only,
// - an A record for the reserved IP.

variable "oracle_region" {}
variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "vcn_name" {}
variable "resource_name_root" {}
variable "environment" {}
variable "environment_type" {}
variable "tag_namespace" {}
variable "shard_role" {
  default = "rtmp-receiver"
}
variable "rtmps_port" {
  default = 1935
}
variable "ingress_cidrs" {
  type        = list(string)
  description = "Sources allowed to reach the RTMPS port: the egress (NAT gateway) addresses of the Jibris that stream to the receiver."
  validation {
    condition     = length(var.ingress_cidrs) > 0 && !contains(var.ingress_cidrs, "0.0.0.0/0")
    error_message = "ingress_cidrs must list the allowed sources; it can be neither empty nor 0.0.0.0/0."
  }
}
variable "dns_zone_name" {}
variable "dns_name" {}
variable "dns_compartment_ocid" {}

provider "oci" {
  region       = var.oracle_region
  tenancy_ocid = var.tenancy_ocid
}

terraform {
  backend "s3" {
    skip_region_validation      = true
    skip_credentials_validation = true
    skip_metadata_api_check     = true
    force_path_style            = true
  }
  required_providers {
    oci = {
      source = "oracle/oci"
    }
  }
}

locals {
  common_tags = {
    "${var.tag_namespace}.environment"      = var.environment
    "${var.tag_namespace}.environment_type" = var.environment_type
    "${var.tag_namespace}.Name"             = var.resource_name_root
    "${var.tag_namespace}.shard-role"       = var.shard_role
  }
}

data "oci_core_vcns" "vcns" {
  compartment_id = var.compartment_ocid
  display_name   = var.vcn_name
}

resource "oci_core_public_ip" "rtmp_receiver" {
  compartment_id = var.compartment_ocid
  display_name   = "${var.resource_name_root}-PublicIP"
  lifetime       = "RESERVED"
  defined_tags   = local.common_tags

  lifecycle {
    // The DNS record and the Jibri-side URLs depend on this address staying put.
    prevent_destroy = true
    // The instance attaches and detaches the IP at boot; that is not drift.
    ignore_changes = [private_ip_id]
  }
}

resource "oci_core_network_security_group" "rtmp_receiver" {
  compartment_id = var.compartment_ocid
  vcn_id         = data.oci_core_vcns.vcns.virtual_networks[0].id
  display_name   = "${var.resource_name_root}-SecurityGroup"
  defined_tags   = local.common_tags
}

resource "oci_core_network_security_group_security_rule" "rtmps_ingress" {
  for_each = toset(var.ingress_cidrs)

  network_security_group_id = oci_core_network_security_group.rtmp_receiver.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value
  source_type               = "CIDR_BLOCK"
  stateless                 = false
  description               = "RTMPS from Jibri egress ${each.value}"

  tcp_options {
    destination_port_range {
      min = var.rtmps_port
      max = var.rtmps_port
    }
  }
}

resource "oci_dns_rrset" "rtmp_receiver" {
  compartment_id  = var.dns_compartment_ocid
  zone_name_or_id = var.dns_zone_name
  domain          = var.dns_name
  rtype           = "A"
  items {
    domain = var.dns_name
    rtype  = "A"
    ttl    = "300"
    rdata  = oci_core_public_ip.rtmp_receiver.ip_address
  }
}

output "public_ip" {
  value = oci_core_public_ip.rtmp_receiver.ip_address
}

output "security_group_id" {
  value = oci_core_network_security_group.rtmp_receiver.id
}

output "dns_name" {
  value = var.dns_name
}
