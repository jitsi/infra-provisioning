variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "oracle_region" {}
variable "environment" {}
variable "vcn_cidr" {}
variable "public_subnet_cidr" {
  default = ""
}
variable "jvb_subnet_cidr" {
  default = ""
}
// SSH from anywhere on the public security group. The private security list still allows
// SSH from the VCN and the ops networks when this is false.
variable "public_ssh_ingress" {
  default = true
}
variable "vcn_name" {}
variable "vcn_dns_label" {}
variable "resource_name_root" {}

provider "oci" {
  region = var.oracle_region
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

// ============ VCN ============

resource "oci_core_vcn" "vcn" {
  cidr_block     = var.vcn_cidr
  compartment_id = var.compartment_ocid
  display_name   = var.vcn_name
  dns_label      = var.vcn_dns_label
}


resource "oci_core_internet_gateway" "internet_gateway" {
  compartment_id = var.compartment_ocid
  display_name   = "Internet Gateway ${oci_core_vcn.vcn.display_name}"
  vcn_id         = oci_core_vcn.vcn.id
}

data "oci_core_services" "object_storage_services" {
  filter {
    name   = "name"
    values = ["OCI .* Object Storage"]
    regex  = true
  }
}

data "oci_core_services" "all_services" {
  filter {
    name   = "name"
    values = ["All .* Services In Oracle Services Network"]
    regex  = true
  }
}

resource "oci_core_service_gateway" "service_gateway" {
  compartment_id = var.compartment_ocid
  vcn_id = oci_core_vcn.vcn.id
  display_name   = "Service Gateway ${oci_core_vcn.vcn.display_name}"

  services {
    service_id = lookup(data.oci_core_services.all_services.services[0], "id")
  }
}

resource "oci_core_route_table" "route_table" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.vcn.id
  display_name   = "Route Table ${oci_core_vcn.vcn.display_name}"

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.internet_gateway.id
  }

  route_rules {
    destination       = lookup(data.oci_core_services.object_storage_services.services[0], "cidr_block")
    destination_type  = "SERVICE_CIDR_BLOCK"
    network_entity_id = oci_core_service_gateway.service_gateway.id
  }
}

// ============ NETWORKS SECURITY GROUPS ============

resource "oci_core_network_security_group" "public_network_security_group" {
    compartment_id = var.compartment_ocid
    vcn_id         = oci_core_vcn.vcn.id
    display_name   = "${var.resource_name_root}-PublicSecurityGroup"
}

resource "oci_core_network_security_group_security_rule" "public_network_security_group_security_rule_1" {
    network_security_group_id = oci_core_network_security_group.public_network_security_group.id
    direction                 = "EGRESS"
    destination               = "0.0.0.0/0"
    protocol                  = "all"
}

resource "oci_core_network_security_group_security_rule" "public_network_security_group_security_rule_2" {
    count                     = var.public_ssh_ingress ? 1 : 0
    network_security_group_id = oci_core_network_security_group.public_network_security_group.id
    protocol                  = "6"   //tcp
    direction                 = "INGRESS"
    source                    = "0.0.0.0/0"
    stateless                 = false

    tcp_options {
        destination_port_range {
          min = 22
          max = 22
        }
    }
}

resource "oci_core_network_security_group" "jvb_network_security_group" {
    compartment_id = var.compartment_ocid
    vcn_id         = oci_core_vcn.vcn.id
    display_name   = "${var.resource_name_root}-JVBSecurityGroup"
}

resource "oci_core_network_security_group_security_rule" "jvb_network_security_group_security_rule_1" {
    network_security_group_id = oci_core_network_security_group.jvb_network_security_group.id
    direction                 = "EGRESS"
    destination               = "0.0.0.0/0"
    protocol                  = "all"
}

resource "oci_core_network_security_group_security_rule" "jvb_network_security_group_security_rule_2" {
    network_security_group_id = oci_core_network_security_group.jvb_network_security_group.id
    protocol                  = "6"   //tcp
    direction                 = "INGRESS"
    source                    = var.vcn_cidr
    stateless                 = false

    tcp_options {
        destination_port_range {
          min = 22
          max = 22
        }
    }
}

resource "oci_core_network_security_group_security_rule" "jvb_network_security_group_security_rule_4" {
    network_security_group_id = oci_core_network_security_group.jvb_network_security_group.id
    protocol                  = "17"   //udp
    direction                 = "INGRESS"
    source                    = "0.0.0.0/0"
    stateless                 = false

    udp_options {
        destination_port_range {
          min = 10000
          max = 10000
        }
    }
}



// ============ SECURITY LIST ============

// The private security list belongs to terraform/vcn-security-lists, which needs the VCN to exist.
// It is looked up by name only, so the result is known at plan time. In a new region it is not
// there yet: run this stack, then vcn-security-lists, then this stack again to add the subnets.
data "oci_core_security_lists" "private_security_list" {
  compartment_id = var.compartment_ocid
  display_name   = "${var.resource_name_root}-PrivateSecurityList"
}

locals {
  private_security_list_ids = data.oci_core_security_lists.private_security_list.security_lists[*].id
  create_subnets            = length(local.private_security_list_ids) > 0
}

// ============ SUBNETS ============

// A /16 keeps the fixed layout it has always had. A block of any other size is divided by
// fractions of the block, so the subnets always fit inside it. For a /19 at x.y.z.0:
//   z+1.0/24 public, z+2.0/24 public 2 (coturn), z+4.0/24 sip jibri, z+5.0/24 jigasi,
//   z+8.0/21 JVB, z+16.0/21 NAT. z+24.0/21 is left unassigned
locals {
  legacy_layout      = split("/", var.vcn_cidr)[1] == "16"
  public_subnet_cidr = var.public_subnet_cidr != "" ? var.public_subnet_cidr : (local.legacy_layout ? cidrsubnet(var.vcn_cidr, 8, 1) : cidrsubnet(var.vcn_cidr, 5, 1))
  jvb_subnet_cidr    = var.jvb_subnet_cidr != "" ? var.jvb_subnet_cidr : cidrsubnet(var.vcn_cidr, 2, 1)
}

resource "oci_core_subnet" "public_subnet" {
  count               = local.create_subnets ? 1 : 0
  depends_on          = [oci_core_network_security_group.public_network_security_group]
  cidr_block          = local.public_subnet_cidr
  display_name        = "${var.resource_name_root}-PublicSubnet1"
  dns_label           = "pubsubnet1"
  compartment_id      = var.compartment_ocid
  vcn_id              = oci_core_vcn.vcn.id
  security_list_ids   = [local.private_security_list_ids[0]]
  route_table_id      = oci_core_route_table.route_table.id
}

resource "oci_core_subnet" "jvb_subnet" {
  count               = local.create_subnets ? 1 : 0
  depends_on          = [oci_core_network_security_group.jvb_network_security_group]
  cidr_block          = local.jvb_subnet_cidr
  display_name        = "${var.resource_name_root}-JVBSubnet64"
  dns_label           = "jvbsubnet64"
  compartment_id      = var.compartment_ocid
  vcn_id              = oci_core_vcn.vcn.id
  security_list_ids   = [local.private_security_list_ids[0]]
  route_table_id      = oci_core_route_table.route_table.id
}

// ============ OUTPUTS ============

output "vcn_name" {
  value = oci_core_vcn.vcn.display_name
}

output "route_table_name" {
  value = oci_core_route_table.route_table.display_name
}

output "internet_gateway_name" {
  value = oci_core_internet_gateway.internet_gateway.display_name
}

output "private_security_list_name" {
  value = join("", data.oci_core_security_lists.private_security_list.security_lists[*].display_name)
}

output "public_network_security_group_name" {
  value = oci_core_network_security_group.public_network_security_group.display_name
}

output "jvb_network_security_group_name" {
  value = oci_core_network_security_group.jvb_network_security_group.display_name
}

output "public_subnet_name" {
  value = join("", oci_core_subnet.public_subnet[*].display_name)
}

output "jvb_subnet_name" {
  value = join("", oci_core_subnet.jvb_subnet[*].display_name)
}