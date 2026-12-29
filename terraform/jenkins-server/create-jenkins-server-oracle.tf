variable "environment" {}
variable "domain" {}
variable "name" {}
variable "oracle_region" {}
variable "shape" {}
variable "availability_domains" {
  type = list(string)
}
variable "role" {}
variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "vcn_name" {}
variable "resource_name_root" {}
variable "subnet_ocid" {}
variable "image_ocid" {}
variable "dns_name" {}
variable "internal_dns_name" {}
variable "dns_zone_name" {}
variable "dns_compartment_ocid" {}
variable "environment_type" {}
variable "tag_namespace" {}
variable "user" {}
variable "user_private_key_path" {}
variable "user_public_key_path" {}
variable "ingress_nsg_cidrs" {
  type = list(string)
}
variable "instance_display_name" {}
variable "instance_shape_config_memory_in_gbs" {}
variable "instance_shape_config_ocpus" {}
variable "postinstall_status_file" {}
variable "connection_ssh_proxy_host" {
  default = ""
}
variable "connection_ssh_proxy_port" {
  default = "1080"
}
variable "disk_in_gbs" {}
variable "user_data_lib_path" {
  default = "terraform/lib"
}
variable "user_data_file" {
  default = "terraform/jenkins-server/user-data/postinstall-runner-oracle.sh"
}
variable "infra_configuration_repo" {}
variable "infra_customizations_repo" {}

variable "cloudflare_ip_ranges" {
  type = list(string)
  default = [
    "173.245.48.0/20",
    "103.21.244.0/22",
    "103.22.200.0/22",
    "103.31.4.0/22",
    "141.101.64.0/18",
    "108.162.192.0/18",
    "190.93.240.0/20",
    "188.114.96.0/20",
    "197.234.240.0/22",
    "198.41.128.0/17",
    "162.158.0.0/15",
    "104.16.0.0/13",
    "104.24.0.0/14",
    "172.64.0.0/13",
    "131.0.72.0/22"
  ]
}

locals {
  common_tags = {
    "${var.tag_namespace}.environment" = var.environment
    "${var.tag_namespace}.domain" = var.domain
    "${var.tag_namespace}.environment_type" = var.environment_type
    "${var.tag_namespace}.role" = var.role
    "${var.tag_namespace}.shard-role" = var.role
    "${var.tag_namespace}.Name" = var.name
  }
}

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

data "oci_core_vcns" "vcns" {
  compartment_id = var.compartment_ocid
  display_name = var.vcn_name
}

resource "oci_core_network_security_group" "instance_security_group" {
  compartment_id = var.compartment_ocid
  vcn_id = data.oci_core_vcns.vcns.virtual_networks[0].id
  display_name = "${var.resource_name_root}-SecurityGroup"
}

resource "oci_core_network_security_group_security_rule" "instance_nsg_rule_egress" {
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction = "EGRESS"
  destination = "0.0.0.0/0"
  protocol = "all"
}

resource "oci_core_network_security_group_security_rule" "instance_nsg_rule_ingress_ssh" {
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = data.oci_core_vcns.vcns.virtual_networks[0].cidr_block
  stateless = false

  tcp_options {
    destination_port_range {
      max = 22
      min = 22
    }
  }
}

# TCP Ingress for default access to 443
resource "oci_core_network_security_group_security_rule" "instance_nsg_rule_ingress_tcp" {
  for_each = toset(var.ingress_nsg_cidrs)
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = each.value
  stateless = false

  tcp_options {
    destination_port_range {
      max = 443
      min = 443
    }
  }
}

# TCP access to Cloudflare IP ranges

resource "oci_core_network_security_group_security_rule" "instance_nsg_rule_ingress_tcp_cloudflare" {
  count = length(var.cloudflare_ip_ranges)
  network_security_group_id = oci_core_network_security_group.instance_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = var.cloudflare_ip_ranges[count.index]
  stateless = false

  tcp_options {
    destination_port_range {
      max = 443
      min = 443
    }
  }
}


resource "oci_core_instance" "instance" {
    #Required
    availability_domain = var.availability_domains[0]
    compartment_id = var.compartment_ocid
    shape = var.shape

    create_vnic_details {
        assign_public_ip = true
        subnet_id = var.subnet_ocid
        nsg_ids = [oci_core_network_security_group.instance_security_group.id]
    }

    source_details {
        source_type = "image"
        source_id = var.image_ocid
        # Apply this to set the size of the boot volume that's created for this instance.
        # Otherwise, the default boot volume size of the image is used.
        # This should only be specified when source_type is set to "image".
        boot_volume_size_in_gbs = var.disk_in_gbs
    }

    metadata = {
        user_data = base64gzip(join("",[
          file("${path.cwd}/${var.user_data_lib_path}/postinstall-header.sh"), # load the header
          file("${path.cwd}/${var.user_data_lib_path}/postinstall-lib.sh"), # load the lib
          file("${path.cwd}/${var.user_data_file}"), # load our customizations
          file("${path.cwd}/${var.user_data_lib_path}/postinstall-footer.sh") # load the footer
        ]))
        ssh_authorized_keys = file(var.user_public_key_path)
    }

    defined_tags = local.common_tags

    freeform_tags = {
      configuration_repo = var.infra_configuration_repo
      customizations_repo = var.infra_customizations_repo
      shape = var.shape
    }

    display_name = var.instance_display_name

    shape_config {
        #Optional
        memory_in_gbs = var.instance_shape_config_memory_in_gbs
        ocpus = var.instance_shape_config_ocpus
    }

    preserve_boot_volume = false
}


locals {
  private_ip = oci_core_instance.instance.private_ip
  public_ip = oci_core_instance.instance.public_ip
  ssh_proxy_option = var.connection_ssh_proxy_host == "" ? "" : "-o ProxyCommand='nc -X 5 -x ${var.connection_ssh_proxy_host}:${var.connection_ssh_proxy_port} %h %p'"
}

resource "oci_dns_rrset" "instance_dns_record_internal" {
  provider = oci.dns
  zone_name_or_id = var.dns_zone_name
  domain = var.internal_dns_name
  rtype = "A"
  compartment_id = var.dns_compartment_ocid
  items {
    domain = var.internal_dns_name
    rtype = "A"
    ttl = "60"
    rdata = oci_core_instance.instance.private_ip
   }
}

resource "oci_dns_rrset" "instance_dns_record" {
  provider = oci.dns
  zone_name_or_id = var.dns_zone_name
  domain = var.dns_name
  rtype = "A"
  compartment_id = var.dns_compartment_ocid
  items {
    domain = var.dns_name
    rtype = "A"
    ttl = "60"
    rdata = oci_core_instance.instance.public_ip
   }
}
resource "null_resource" "verify_cloud_init" {
  count = 1
  depends_on = [oci_core_instance.instance]

  provisioner "remote-exec" {
    inline = [
      "cloud-init status --wait"
    ]
    connection {
      type = "ssh"
      host = local.private_ip
      user = var.user
      private_key = file(var.user_private_key_path)

      proxy_scheme = var.connection_ssh_proxy_host == "" ? null : "socks5"
      proxy_host = var.connection_ssh_proxy_host == "" ? null : var.connection_ssh_proxy_host
      proxy_port = var.connection_ssh_proxy_host == "" ? null : var.connection_ssh_proxy_port

      script_path = "/home/${var.user}/script_%RAND%.sh"

      timeout = "10m"
    }
  }
  triggers = {
    always_run = "${timestamp()}"
  }
}

resource "null_resource" "cloud_init_output" {
  count = 1
  depends_on = [null_resource.verify_cloud_init]

  provisioner "local-exec" {
    command = "ssh -i \"${var.user_private_key_path}\" -o StrictHostKeyChecking=no ${local.ssh_proxy_option} ${var.user}@${local.private_ip} 'echo hostname: $HOSTNAME, privateIp: ${local.private_ip} - $(cloud-init status)' >> ${var.postinstall_status_file}"
  }
  triggers = {
    always_run = "${timestamp()}"
  }
}

output "private_ip" {
  value = local.private_ip
}

output "public_ip" {
  value = local.public_ip
}
