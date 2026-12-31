variable "environment" {}
variable "name" {}
variable "oracle_region" {}
variable "availability_domains" {
  type = list(string)
}
variable "role" {}
variable "pool_type" {}
variable "git_branch" {}
variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "resource_name_root" {}
variable "instance_config_name" {}
variable "image_ocid" {}
variable "user_public_key_path" {}
variable "security_group_id" {}
variable "shape" {}
variable "memory_in_gbs" {}
variable "ocpus" {}
variable "disk_in_gbs" {
  default = "100"
}
variable "pool_subnet_ocid" {}
variable "public_subnet_ocid" {}
variable "instance_pool_size" {}
variable "instance_pool_name" {}
variable "environment_type" {}
variable "tag_namespace" {}
variable "user" {}
variable "user_private_key_path" {}
variable "vcn_name" {}
variable "load_balancer_shape" {
  default = "flexible"
}
variable load_balancer_shape_details_maximum_bandwidth_in_mbps {
  default = "100"
}
variable load_balancer_shape_details_minimum_bandwidth_in_mbps {
  default = "10"
}
variable "certificate_certificate_name" {}
variable "certificate_ca_certificate" {}
variable "certificate_private_key" {}
variable "certificate_public_certificate" {}
variable "alt_certificate_certificate_name" {}
variable "alt_certificate_ca_certificate" {}
variable "alt_certificate_private_key" {}
variable "alt_certificate_public_certificate" {}

variable "lb_hostnames" {
    type = list(string)
}
variable "alt_hostnames" {
    type = list(string)
}

variable "dns_name" {}
variable "private_dns_name" {}
variable "dns_zone_name" {}
variable "dns_compartment_ocid" {}

variable "postinstall_status_file" {}
variable "user_data_lib_path" {
  default = "terraform/lib"
}
variable "user_data_file" {
  default = "terraform/nomad-pool/user-data/postinstall-runner-oracle.sh"
}
variable "infra_configuration_repo" {}
variable "infra_customizations_repo" {}
# In-region git mirror for boot-time clones (JIT-16092). Empty leaves boots on
# github; "auto" derives <environment>-<region>-git.jitsi.net; or a hostname.
variable "git_mirror_host" {
  default = ""
}
# A TCP passthrough on the private LB for the RTMPS receiver. 0 leaves the LB HTTP-only.
variable "private_rtmp_port" {
  default = 0
}
variable "private_rtmp_ingress_cidrs" {
  type    = list(string)
  default = []
}

locals {
  common_freeform_tags = {
    "pool_type" = var.pool_type
    shape = var.shape
  }
  common_tags = {
    "${var.tag_namespace}.environment" = var.environment
    "${var.tag_namespace}.environment_type" = var.environment_type
    "${var.tag_namespace}.git_branch" = var.git_branch
    "${var.tag_namespace}.role" = var.role
    "${var.tag_namespace}.Name" = var.name
  }
}

variable "internal_cidrs" {
  type = list(string)
  default = ["10.0.0.0/8"]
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

resource "oci_core_instance_configuration" "oci_instance_configuration" {
  lifecycle {
      create_before_destroy = true
  }

  compartment_id = var.compartment_ocid
  display_name = var.instance_config_name

  freeform_tags = local.common_freeform_tags
  defined_tags = local.common_tags

  instance_details {
    instance_type = "compute"

    launch_details {
      compartment_id = var.compartment_ocid
      shape = var.shape

      shape_config {
        memory_in_gbs = var.memory_in_gbs
        ocpus = var.ocpus
      }

      create_vnic_details {
        assign_public_ip = false
        subnet_id = var.pool_subnet_ocid
        nsg_ids = [var.security_group_id]
      }

      source_details {
        source_type = "image"
        image_id = var.image_ocid
        boot_volume_size_in_gbs = var.disk_in_gbs
      }

      metadata = {
        user_data = base64gzip(join("",[
          file("${path.cwd}/${var.user_data_lib_path}/postinstall-header.sh"), # load the header
          file("${path.cwd}/${var.user_data_lib_path}/postinstall-lib.sh"), # load the lib
          "\nexport INFRA_CONFIGURATION_REPO=${var.infra_configuration_repo}\nexport INFRA_CUSTOMIZATIONS_REPO=${var.infra_customizations_repo}\nexport GIT_MIRROR_HOST=${var.git_mirror_host}\n", #repo variables
          file("${path.cwd}/${var.user_data_file}"), # load our customizations
          file("${path.cwd}/${var.user_data_lib_path}/postinstall-footer.sh") # load the footer
        ]))
        ssh_authorized_keys = file(var.user_public_key_path)
      }

      freeform_tags = local.common_freeform_tags
      defined_tags = local.common_tags
    }
  }
}

data "oci_core_vcns" "vcns" {
  compartment_id = var.compartment_ocid
  display_name = var.vcn_name
}

resource "oci_core_network_security_group" "nomad_lb_security_group" {
  compartment_id = var.compartment_ocid
  vcn_id = data.oci_core_vcns.vcns.virtual_networks[0].id
  display_name = "${var.resource_name_root}-LB-SecurityGroup"
}

resource "oci_core_network_security_group_security_rule" "consul_nsg_rule_egress" {
  network_security_group_id = oci_core_network_security_group.nomad_lb_security_group.id
  direction = "EGRESS"
  destination = "0.0.0.0/0"
  protocol = "all"
}

resource "oci_core_network_security_group_security_rule" "consul_nsg_rule_ingress_consul_web" {
  network_security_group_id = oci_core_network_security_group.nomad_lb_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = "0.0.0.0/0"
  stateless = false

  tcp_options {
    destination_port_range {
      max = 443
      min = 443
    }
  }
}

resource "oci_core_network_security_group_security_rule" "consul_nsg_rule_ingress_consul_web_redirect" {
  network_security_group_id = oci_core_network_security_group.nomad_lb_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = "0.0.0.0/0"
  stateless = false

  tcp_options {
    destination_port_range {
      max = 80
      min = 80
    }
  }
}

resource "oci_core_network_security_group" "nomad_private_lb_security_group" {
  compartment_id = var.compartment_ocid
  vcn_id = data.oci_core_vcns.vcns.virtual_networks[0].id
  display_name = "${var.resource_name_root}-PrivateLBSecurityGroup"
}

resource "oci_core_network_security_group_security_rule" "consul_nsg_rule_private_egress" {
  network_security_group_id = oci_core_network_security_group.nomad_private_lb_security_group.id
  direction = "EGRESS"
  destination = "0.0.0.0/0"
  protocol = "all"
}

resource "oci_core_network_security_group_security_rule" "consul_nsg_rule_private_ingress" {
  for_each = toset(var.internal_cidrs)
  network_security_group_id = oci_core_network_security_group.nomad_private_lb_security_group.id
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

resource "oci_core_network_security_group_security_rule" "consul_nsg_rule_private_ingress_consul_web_redirect" {
  for_each = toset(var.internal_cidrs)
  network_security_group_id = oci_core_network_security_group.nomad_private_lb_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = each.value
  stateless = false

  tcp_options {
    destination_port_range {
      max = 80
      min = 80
    }
  }
}

data "oci_waf_web_app_firewall_policies" "regional_policy" {
    compartment_id = var.compartment_ocid
    display_name = "${var.environment}-${var.oracle_region}-PublicWAFPolicy"
}

resource "oci_load_balancer" "public_oci_load_balancer" {
  compartment_id = var.compartment_ocid
  display_name = "${var.resource_name_root}-LoadBalancer"
  shape = var.load_balancer_shape
  subnet_ids = [var.public_subnet_ocid]

    shape_details {
        maximum_bandwidth_in_mbps = var.load_balancer_shape_details_maximum_bandwidth_in_mbps
        minimum_bandwidth_in_mbps = var.load_balancer_shape_details_minimum_bandwidth_in_mbps
    }

  defined_tags = local.common_tags
  is_private = false
  network_security_group_ids = [oci_core_network_security_group.nomad_lb_security_group.id]
}

resource "oci_waf_web_app_firewall" "oci_ingress_waf_firewall" {
    #Required
    backend_type = "LOAD_BALANCER"
    compartment_id = var.compartment_ocid
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
    web_app_firewall_policy_id = data.oci_waf_web_app_firewall_policies.regional_policy.web_app_firewall_policy_collection[0].items[0].id

    #Optional
    defined_tags = {
      "${var.tag_namespace}.environment" = var.environment
      "${var.tag_namespace}.environment_type" = var.environment_type
    }

    display_name = "${var.oracle_region}-NomadPoolWAF"
    #freeform_tags = {"bar-key"= "value"}
    #system_tags = var.web_app_firewall_system_tags
}

resource "oci_load_balancer" "private_oci_load_balancer" {
  compartment_id = var.compartment_ocid
  display_name = "${var.resource_name_root}-PrivateLoadBalancer"
  shape = var.load_balancer_shape
  subnet_ids = [var.pool_subnet_ocid]

    shape_details {
        maximum_bandwidth_in_mbps = var.load_balancer_shape_details_maximum_bandwidth_in_mbps
        minimum_bandwidth_in_mbps = var.load_balancer_shape_details_minimum_bandwidth_in_mbps
    }

  defined_tags = local.common_tags
  is_private = true
  network_security_group_ids = [oci_core_network_security_group.nomad_private_lb_security_group.id]
}

resource "oci_load_balancer_backend_set" "oci_load_balancer_public_bs" {
  load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
  name = "NomadPublicBS"
  policy = "ROUND_ROBIN"
  health_checker {
    protocol = "HTTP"
    port = 9998
    retries = 3
    url_path = "/health"
  }
}

resource "oci_load_balancer_backend_set" "oci_load_balancer_private_bs" {
  load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
  name = "NomadPrivateBS"
  policy = "ROUND_ROBIN"
  health_checker {
    protocol = "HTTP"
    port = 9996
    retries = 3
    url_path = "/health"
  }
}

resource "oci_load_balancer_hostname" "lb_hostnames" {
    #Required
    for_each = toset(var.lb_hostnames)
    hostname = each.key
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
    name = each.key

    #Optional
    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_hostname" "alt_hostnames" {
    #Required
    for_each = toset(var.alt_hostnames)
    hostname = each.key
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
    name = each.key

    #Optional
    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_certificate" "main_certificate" {
    #Required
    certificate_name = var.certificate_certificate_name
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id

    ca_certificate = var.certificate_ca_certificate
    private_key = var.certificate_private_key
    public_certificate = var.certificate_public_certificate

    lifecycle {
        create_before_destroy = true
    }
}


resource "oci_load_balancer_certificate" "private_certificate" {
    #Required
    certificate_name = var.certificate_certificate_name
    load_balancer_id = oci_load_balancer.private_oci_load_balancer.id

    ca_certificate = var.certificate_ca_certificate
    private_key = var.certificate_private_key
    public_certificate = var.certificate_public_certificate

    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_certificate" "alt_certificate" {
    #Required
    certificate_name = var.alt_certificate_certificate_name
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id

    ca_certificate = var.alt_certificate_ca_certificate
    private_key = var.alt_certificate_private_key
    public_certificate = var.alt_certificate_public_certificate

    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_rule_set" "redirect_rule_set" {
    #Required
    items {
        #Required
        action = "REDIRECT"

        conditions {
            #Required
            attribute_name = "PATH"
            attribute_value = "/"
            #Optional
            operator = "PREFIX_MATCH"
        }
        description = "redirect http to https"
        redirect_uri {
            #Optional
            host = "{host}"
            path = "{path}"
            port = 443
            protocol = "https"
            query = "{query}"
        }
        response_code = 301
    }
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
    name = "RedirectToHTTPS"
}

resource "oci_load_balancer_rule_set" "private_redirect_rule_set" {
    #Required
    items {
        #Required
        action = "REDIRECT"

        conditions {
            #Required
            attribute_name = "PATH"
            attribute_value = "/"
            #Optional
            operator = "PREFIX_MATCH"
        }
        description = "redirect http to https"
        redirect_uri {
            #Optional
            host = "{host}"
            path = "{path}"
            port = 443
            protocol = "https"
            query = "{query}"
        }
        response_code = 301
    }
    load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
    name = "RedirectToHTTPS"
}

resource "oci_load_balancer_listener" "redirect_listener" {
  load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
  name = "NomadHTTPListener"
  port = 80
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_public_bs.name
  rule_set_names = [oci_load_balancer_rule_set.redirect_rule_set.name]
  protocol = "HTTP"
}

resource "oci_load_balancer_listener" "main_listener" {
  load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
  name = "NomadProxyListener"
  port = 443
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_public_bs.name
  protocol = "HTTP"
  hostname_names = [ for k,v in oci_load_balancer_hostname.lb_hostnames : v.name ]

  ssl_configuration {
      #Optional
      certificate_name = oci_load_balancer_certificate.main_certificate.certificate_name
      verify_peer_certificate = false
  }
}


resource "oci_load_balancer_listener" "alt_listener" {
  load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
  name = "NomadAltListener"
  port = 443
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_public_bs.name
  protocol = "HTTP"
  hostname_names = [ for k,v in oci_load_balancer_hostname.alt_hostnames : v.name ]

  ssl_configuration {
      #Optional
      certificate_name = oci_load_balancer_certificate.alt_certificate.certificate_name
      verify_peer_certificate = false
  }
}

resource "oci_load_balancer_listener" "private_listener" {
  load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
  name = "NomadPrivateListener"
  port = 443
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_private_bs.name
  protocol = "HTTP"

  ssl_configuration {
      #Optional
      certificate_name = oci_load_balancer_certificate.private_certificate.certificate_name
      verify_peer_certificate = false
  }
}

resource "oci_load_balancer_listener" "private_redirect_listener" {
  load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
  name = "NomadHTTPListener"
  port = 80
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_private_bs.name
  rule_set_names = [oci_load_balancer_rule_set.private_redirect_rule_set.name]
  protocol = "HTTP"
}

resource "oci_load_balancer_backend_set" "oci_load_balancer_private_rtmp_bs" {
  count = var.private_rtmp_port > 0 ? 1 : 0
  load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
  name = "NomadPrivateRtmpBS"
  policy = "ROUND_ROBIN"
  health_checker {
    protocol = "TCP"
    port = var.private_rtmp_port
    retries = 3
  }
}

resource "oci_load_balancer_listener" "private_rtmp_listener" {
  count = var.private_rtmp_port > 0 ? 1 : 0
  load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
  name = "NomadPrivateRtmpListener"
  port = var.private_rtmp_port
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_private_rtmp_bs[0].name
  protocol = "TCP"
}

resource "oci_core_network_security_group_security_rule" "private_lb_rtmp_ingress" {
  for_each = var.private_rtmp_port > 0 ? toset(var.private_rtmp_ingress_cidrs) : toset([])
  network_security_group_id = oci_core_network_security_group.nomad_private_lb_security_group.id
  direction = "INGRESS"
  protocol = "6"
  source = each.value
  stateless = false

  tcp_options {
    destination_port_range {
      max = var.private_rtmp_port
      min = var.private_rtmp_port
    }
  }
}

resource "oci_core_network_security_group_security_rule" "pool_rtmp_ingress_from_lb" {
  count = var.private_rtmp_port > 0 ? 1 : 0
  network_security_group_id = var.security_group_id
  direction = "INGRESS"
  protocol = "6"
  source = oci_core_network_security_group.nomad_private_lb_security_group.id
  source_type = "NETWORK_SECURITY_GROUP"
  stateless = false

  tcp_options {
    destination_port_range {
      max = var.private_rtmp_port
      min = var.private_rtmp_port
    }
  }
}

resource "oci_dns_rrset" "pool_dns_record" {
  provider = oci.dns
  zone_name_or_id = var.dns_zone_name
  domain = var.dns_name
  rtype = "A"
  compartment_id = var.dns_compartment_ocid
  items {
    domain = var.dns_name
    rtype = "A"
    ttl = "60"
    rdata = oci_load_balancer.public_oci_load_balancer.ip_address_details[0].ip_address
   }
}

resource "oci_dns_rrset" "pool_private_dns_record" {
  provider = oci.dns
  zone_name_or_id = var.dns_zone_name
  domain = var.private_dns_name
  rtype = "A"
  compartment_id = var.dns_compartment_ocid
  items {
    domain = var.private_dns_name
    rtype = "A"
    ttl = "60"
    rdata = oci_load_balancer.private_oci_load_balancer.ip_address_details[0].ip_address
   }
}

resource "oci_core_instance_pool" "oci_instance_pool" {
  compartment_id = var.compartment_ocid
  instance_configuration_id = oci_core_instance_configuration.oci_instance_configuration.id  
  display_name = var.instance_pool_name
  size = var.instance_pool_size

  dynamic "placement_configurations" {
    for_each = toset(var.availability_domains)
    content {
      primary_subnet_id   = var.pool_subnet_ocid
      availability_domain = placement_configurations.value
      fault_domains       = [for fd in data.oci_identity_fault_domains.ads_fault_domains[placement_configurations.value].fault_domains : fd.name]
    }
  }

  load_balancers {
    load_balancer_id = oci_load_balancer.public_oci_load_balancer.id
    backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_public_bs.name
    port = 9999
    vnic_selection = "PrimaryVnic"
  }

  load_balancers {
    load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
    backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_private_bs.name
    port = 9997
    vnic_selection = "PrimaryVnic"
  }

  dynamic "load_balancers" {
    for_each = var.private_rtmp_port > 0 ? [1] : []
    content {
      load_balancer_id = oci_load_balancer.private_oci_load_balancer.id
      backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_private_rtmp_bs[0].name
      port = var.private_rtmp_port
      vnic_selection = "PrimaryVnic"
    }
  }

  freeform_tags = local.common_freeform_tags
  defined_tags = local.common_tags
}

data "oci_identity_fault_domains" "ads_fault_domains" {
  for_each            = toset(var.availability_domains)
  availability_domain = each.value
  compartment_id      = var.compartment_ocid
}

data "oci_core_instance_pool_instances" "oci_instance_pool_instances" {
  compartment_id = var.compartment_ocid
  instance_pool_id = oci_core_instance_pool.oci_instance_pool.id
  depends_on = [oci_core_instance_pool.oci_instance_pool]
}

data "oci_core_instance" "oci_instance_datasources" {
  count = var.instance_pool_size
  instance_id = lookup(data.oci_core_instance_pool_instances.oci_instance_pool_instances.instances[count.index], "id")
}

locals {
  private_ips = data.oci_core_instance.oci_instance_datasources.*.private_ip
  lb_ip = oci_load_balancer.public_oci_load_balancer.ip_address_details[0].ip_address
  private_lb_ip = oci_load_balancer.private_oci_load_balancer.ip_address_details[0].ip_address
}

resource "null_resource" "verify_cloud_init" {
  count = var.instance_pool_size
  depends_on = [data.oci_core_instance.oci_instance_datasources]

  provisioner "remote-exec" {
    inline = [
      "cloud-init status --wait"
    ]
    connection {
      type = "ssh"
      host = element(local.private_ips, count.index)
      user = var.user
      private_key = file(var.user_private_key_path)

      script_path = "/home/${var.user}/script_%RAND%.sh"

      timeout = "10m"
    }
  }
}

resource "null_resource" "cloud_init_output" {
  count = var.instance_pool_size
  depends_on = [null_resource.verify_cloud_init]

  provisioner "local-exec" {
    command = "ssh -o StrictHostKeyChecking=no ${var.user}@${element(local.private_ips, count.index)} 'echo hostname: $HOSTNAME, privateIp: ${element(local.private_ips, count.index)} - $(cloud-init status)' >> ${var.postinstall_status_file}"
  }
}


output "private_ips" {
  value = local.private_ips
}
output "lb_ip" {
  value = local.lb_ip
}
output "private_lb_ip" {
  value = local.private_lb_ip
}
output "lb_dns_name" {
  value = var.dns_name
}
output "lb_private_dns_name" {
  value = var.private_dns_name
}