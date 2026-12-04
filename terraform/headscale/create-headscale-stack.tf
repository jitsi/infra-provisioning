variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "subnet_ocid" {}
variable "vcn_name" {}
variable "user" {}
variable "user_private_key_path" {}
variable "user_public_key_path" {}
variable "image_ocid" {}
variable "oracle_region" {}
variable "environment" {}
variable "environment_type" {}
variable "display_name" {}
variable "shape" {}
variable "availability_domain" {}
variable "git_branch" {}
variable "name" {}
variable "tag_namespace" {}
variable "ocpus" {}
variable "memory_in_gbs" {}
variable "dns_compartment_ocid" {}
variable "dns_name" {}
variable "dns_zone_name" {}
variable "user_data_file" {
  default = "terraform/headscale/configure-headscale-local-oracle.sh"
}
variable "user_data_lib_path" {
  default = "terraform/lib"
}
variable "infra_configuration_repo" {}
variable "infra_customizations_repo" {}
# In-region git mirror for boot-time clones. Empty leaves boots on github;
# "auto" derives <environment>-<region>-git.jitsi.net; or a hostname.
variable "git_mirror_host" {
  default = ""
}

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

data "oci_core_vcns" "vcns" {
  compartment_id = var.compartment_ocid
  display_name   = var.vcn_name
}

resource "oci_core_network_security_group" "instance_security_group" {
  compartment_id = var.compartment_ocid
  vcn_id         = data.oci_core_vcns.vcns.virtual_networks[0].id
  display_name   = "${var.display_name}-SecurityGroup"
}

resource "oci_core_network_security_group_security_rule" "headscale_nsg_rule_egress" {
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction                 = "EGRESS"
  destination               = "0.0.0.0/0"
  protocol                  = "all"
}

# control protocol and the embedded DERP relay
resource "oci_core_network_security_group_security_rule" "headscale_nsg_rule_ingress_tcp_https" {
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = "0.0.0.0/0"
  stateless                 = false

  tcp_options {
    destination_port_range {
      max = 443
      min = 443
    }
  }
}

# STUN for the embedded DERP relay
resource "oci_core_network_security_group_security_rule" "headscale_nsg_rule_ingress_udp_stun" {
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction                 = "INGRESS"
  protocol                  = "17"
  source                    = "0.0.0.0/0"
  stateless                 = false

  udp_options {
    destination_port_range {
      max = 3478
      min = 3478
    }
  }
}

# WireGuard to the subnet router on this host
resource "oci_core_network_security_group_security_rule" "headscale_nsg_rule_ingress_udp_wireguard" {
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction                 = "INGRESS"
  protocol                  = "17"
  source                    = "0.0.0.0/0"
  stateless                 = false

  udp_options {
    destination_port_range {
      max = 41641
      min = 41641
    }
  }
}

resource "oci_core_instance" "oci-instance" {
  availability_domain = var.availability_domain
  compartment_id      = var.compartment_ocid
  shape               = var.shape
  shape_config {
    memory_in_gbs = var.memory_in_gbs
    ocpus         = var.ocpus
  }

  display_name = var.display_name

  create_vnic_details {
    assign_public_ip = true
    subnet_id        = var.subnet_ocid
    nsg_ids          = [oci_core_network_security_group.instance_security_group.id]
  }

  source_details {
    source_type = "image"
    source_id   = var.image_ocid
  }

  defined_tags = {
    "${var.tag_namespace}.environment"      = var.environment
    "${var.tag_namespace}.environment_type" = var.environment_type
    "${var.tag_namespace}.git_branch"       = var.git_branch
    "${var.tag_namespace}.shard-role"       = "headscale"
    "${var.tag_namespace}.Name"             = var.name
  }

  freeform_tags = {
    configuration_repo  = var.infra_configuration_repo
    customizations_repo = var.infra_customizations_repo
    shape               = var.shape
  }

  metadata = {
    ssh_authorized_keys = file(var.user_public_key_path)
  }

  provisioner "file" {
    connection {
      type        = "ssh"
      host        = oci_core_instance.oci-instance.private_ip
      user        = var.user
      private_key = file(var.user_private_key_path)
    }

    content = join("", [
      file("${path.cwd}/${var.user_data_lib_path}/postinstall-header.sh"),                                                                                                                     # load the header
      file("${path.cwd}/${var.user_data_lib_path}/postinstall-lib.sh"),                                                                                                                        # load the lib
      "\nexport INFRA_CONFIGURATION_REPO=${var.infra_configuration_repo}\nexport INFRA_CUSTOMIZATIONS_REPO=${var.infra_customizations_repo}\nexport GIT_MIRROR_HOST=${var.git_mirror_host}\n", #repo variables
      file("${path.cwd}/${var.user_data_file}"),                                                                                                                                               # load our customizations
      file("${path.cwd}/${var.user_data_lib_path}/postinstall-footer.sh")                                                                                                                      # load the footer
    ])
    destination = "/tmp/configure-headscale-local-oracle.sh"
  }

  provisioner "remote-exec" {
    connection {
      type        = "ssh"
      host        = oci_core_instance.oci-instance.private_ip
      user        = var.user
      private_key = file(var.user_private_key_path)

      script_path = "/home/${var.user}/script_%RAND%.sh"
    }

    inline = [
      "cloud-init status --wait",
      "sudo cp /tmp/configure-headscale-local-oracle.sh /usr/local/bin/configure-headscale-local-oracle.sh",
      "sudo chmod +x /usr/local/bin/configure-headscale-local-oracle.sh",
      "sudo /usr/local/bin/configure-headscale-local-oracle.sh"
    ]
  }
}

resource "oci_dns_rrset" "headscale_dns" {
  compartment_id  = var.dns_compartment_ocid
  zone_name_or_id = var.dns_zone_name
  domain          = var.dns_name
  rtype           = "A"
  items {
    domain = var.dns_name
    rtype  = "A"
    ttl    = "60"
    rdata  = oci_core_instance.oci-instance.public_ip
  }
}

output "dns_name" {
  value = var.dns_name
}

output "headscale_public_ip" {
  value = oci_core_instance.oci-instance.public_ip
}

output "headscale_private_ip" {
  value = oci_core_instance.oci-instance.private_ip
}
