variable "environment" {}
variable "name" {}
variable "oracle_region" {}
variable "availability_domains" {
  type = list(string)
}
variable "role" {}
variable "git_branch" {}
variable "haproxy_release_number" {}
variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "resource_name_root" {}
variable "load_balancer_shape" {
  default = "flexible"
}
variable load_balancer_shape_details_maximum_bandwidth_in_mbps {
  default = "500"
}
variable load_balancer_shape_details_minimum_bandwidth_in_mbps {
  default = "10"
}
variable "instance_config_name" {}
variable "image_ocid" {}
variable "user_public_key_path" {}
variable "security_group_id" {}
variable "shape" {}
variable "memory_in_gbs" {}
variable "ocpus" {}
variable "public_subnet_ocid" {}
variable "private_subnet_ocid" {}
variable "instance_pool_size" {}
# the backend set, path route, pool attachment and alarms of the shard websocket proxy (port 8089)
variable "websocket_backend_enabled" {
  type = bool
  default = true
}
variable "instance_pool_name" {}
variable "dns_name" {}
variable "dns_zone_name" {}
variable "dns_compartment_ocid" {}
variable "environment_type" {}
variable "tag_namespace" {}
variable "user" {}
variable "alarm_pagerduty_topic_name" {}
variable "alarm_email_topic_name" {}
# alarm will go into alert on first build until HAProxies are marked healthy after full mesh reconfiguration
variable "alarm_is_enabled" {
  default = "true"
}
variable "alarm_pagerduty_is_enabled" {
  default = "false"
}
variable "alarm_health_body" {
  default = "HAProxy health check failed from on at least one haproxy in the region and environment.\nCheck the on call cheat sheet for more details:\n https://docs.google.com/document/d/1hFMNI6tbahZhXDWqimJQ9cJO4Ofa3P02lKCAOUegdNM/edit"
}
variable "alarm_5xx_body" {
  default = "Served more than 10 requests with response code 5XX in a minute.  A shard or region may be having problems.\nCheck the on call cheat sheet for more details:\n https://docs.google.com/document/d/1hFMNI6tbahZhXDWqimJQ9cJO4Ofa3P02lKCAOUegdNM/edit"
}
variable "ws_alarm_health_body" {
  default = "Websocket Proxy health check failed from on at least one nginx on an haproxy in the region and environment.\nCheck the on call cheat sheet for more details:\n https://docs.google.com/document/d/1hFMNI6tbahZhXDWqimJQ9cJO4Ofa3P02lKCAOUegdNM/edit"
}
variable "ws_alarm_5xx_body" {
  default = "Websocket Proxy nginx served more than 10 requests with response code 5XX in a minute.  A shard or region may be having problems.\nCheck the on call cheat sheet for more details:\n https://docs.google.com/document/d/1hFMNI6tbahZhXDWqimJQ9cJO4Ofa3P02lKCAOUegdNM/edit"
}

variable "alarm_repeat_notification_duration" {
  default = ""
}

variable "alarm_severity" {
  default = "ERROR"
}

variable "user_private_key_path" {}
variable "postinstall_status_file" {}
variable "lb_security_group_id" {}
variable "certificate_certificate_name" {}
variable "certificate_ca_certificate" {}
variable "certificate_private_key" {}
variable "certificate_public_certificate" {}
variable "lb_hostnames" {
    type = list(string)
}
variable "signal_api_lb_hostnames" {
  type = list(string)
  default = []
}
variable "signal_api_hostname" {}
variable "signal_api_certificate_certificate_name" {}
variable "signal_api_certificate_ca_certificate" {}
variable "signal_api_certificate_private_key" {}
variable "signal_api_certificate_public_certificate" {}
variable "user_data_lib_path" {
  default = "terraform/lib"
}
variable "user_data_file" {
  default = "terraform/haproxy-shards/user-data/postinstall-runner-oracle.sh"
}
variable "infra_configuration_repo" {}
variable "infra_customizations_repo" {}
# In-region git mirror for boot-time clones (JIT-16092). Empty leaves boots on
# github; "auto" derives <environment>-<region>-git.jitsi.net; or a hostname.
variable "git_mirror_host" {
  default = ""
}

locals {
  common_freeform_tags = {
    haproxy_release_number = var.haproxy_release_number
    configuration_repo = var.infra_configuration_repo
    customizations_repo = var.infra_customizations_repo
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

data "oci_ons_notification_topics" "email_notification_topics" {
    #Required
    compartment_id = var.compartment_ocid

    #Optional
 #   id = var.notification_topic_id
    name = var.alarm_email_topic_name
}

data "oci_ons_notification_topics" "pagerduty_notification_topics" {
    #Required
    compartment_id = var.compartment_ocid

    #Optional
 #   id = var.notification_topic_id
    name = var.alarm_pagerduty_topic_name
}

data "oci_identity_fault_domains" "ads_fault_domains" {
  for_each            = toset(var.availability_domains)
  availability_domain = each.value
  compartment_id      = var.compartment_ocid
}

data "oci_waf_web_app_firewall_policies" "regional_policy" {
    #Required
    compartment_id = var.compartment_ocid

    #Optional
    display_name = "${var.environment}-${var.oracle_region}-PublicWAFPolicy"
}

locals {
  overall_alarm_targets = var.alarm_pagerduty_is_enabled == "true" ? [data.oci_ons_notification_topics.pagerduty_notification_topics.notification_topics[0].topic_id] : [data.oci_ons_notification_topics.email_notification_topics.notification_topics[0].topic_id]
}

resource "oci_load_balancer" "oci_load_balancer" {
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
  network_security_group_ids = [var.lb_security_group_id]
}

resource "oci_waf_web_app_firewall" "oci_ingress_waf_firewall" {
    #Required
    backend_type = "LOAD_BALANCER"
    compartment_id = var.compartment_ocid
    load_balancer_id = oci_load_balancer.oci_load_balancer.id
    web_app_firewall_policy_id = data.oci_waf_web_app_firewall_policies.regional_policy.web_app_firewall_policy_collection[0].items[0].id

    #Optional
    defined_tags = {
      "${var.tag_namespace}.environment" = var.environment
      "${var.tag_namespace}.environment_type" = var.environment_type
    }

    display_name = "${var.oracle_region}-HAProxyWAF"
    #freeform_tags = {"bar-key"= "value"}
    #system_tags = var.web_app_firewall_system_tags
}

resource "oci_load_balancer_backend_set" "oci_load_balancer_bs" {
  load_balancer_id = oci_load_balancer.oci_load_balancer.id
  name = "HAProxyLBBS"
  policy = "ROUND_ROBIN"
  health_checker {
    protocol = "HTTP"
    url_path = "/haproxy_health"
    port = 8081
    retries = 3
  }
}

resource "oci_load_balancer_backend_set" "websocket_load_balancer_bs" {
  count = var.websocket_backend_enabled ? 1 : 0
  load_balancer_id = oci_load_balancer.oci_load_balancer.id
  name = "WebSocketLBBS"
  policy = "ROUND_ROBIN"
  health_checker {
    protocol = "TCP"
    port = 8089
    retries = 3
  }
}

resource "oci_load_balancer_certificate" "main_certificate" {
    #Required
    certificate_name = var.certificate_certificate_name
    load_balancer_id = oci_load_balancer.oci_load_balancer.id

    ca_certificate = var.certificate_ca_certificate
    private_key = var.certificate_private_key
    public_certificate = var.certificate_public_certificate

    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_certificate" "signal_api_certificate" {
    #Required
    certificate_name = var.signal_api_certificate_certificate_name
    load_balancer_id = oci_load_balancer.oci_load_balancer.id

    ca_certificate = var.signal_api_certificate_ca_certificate
    private_key = var.signal_api_certificate_private_key
    public_certificate = var.signal_api_certificate_public_certificate

    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_hostname" "main_hostname" {
    #Required
    hostname = var.lb_hostnames[0]
    load_balancer_id = oci_load_balancer.oci_load_balancer.id
    name = var.lb_hostnames[0]

    #Optional
    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_hostname" "regional_hostnames" {
    #Required
    for_each = toset([ for i,v in var.lb_hostnames: v if i > 0])
    hostname = each.key
    load_balancer_id = oci_load_balancer.oci_load_balancer.id
    name = each.key

    #Optional
    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_hostname" "signal_api_hostname" {
    #Required
    hostname = var.signal_api_hostname
    load_balancer_id = oci_load_balancer.oci_load_balancer.id
    name = var.signal_api_hostname

    #Optional
    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_hostname" "signal_api_hostnames" {
    #Required
    for_each = toset([ for i,v in var.signal_api_lb_hostnames: v ])
    hostname = each.key
    load_balancer_id = oci_load_balancer.oci_load_balancer.id
    name = each.key

    #Optional
    lifecycle {
        create_before_destroy = true
    }
}

resource "oci_load_balancer_path_route_set" "websocket_path_route_set" {
  count = var.websocket_backend_enabled ? 1 : 0
  load_balancer_id = oci_load_balancer.oci_load_balancer.id
  name = "WebSocketPathRouteSet"

  path_routes {
    backend_set_name = oci_load_balancer_backend_set.websocket_load_balancer_bs[0].name
    path = "/v1/_ws/"
    path_match_type {
      match_type = "PREFIX_MATCH"
    }
  }
}

resource "oci_load_balancer_listener" "main_listener" {
  load_balancer_id = oci_load_balancer.oci_load_balancer.id
  name = "HAProxyHTTPSListener"
  port = 443
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_bs.name
  protocol = "HTTP"
  hostname_names = concat([oci_load_balancer_hostname.main_hostname.name],[ for k,v in oci_load_balancer_hostname.regional_hostnames : v.name ])
  path_route_set_name = var.websocket_backend_enabled ? oci_load_balancer_path_route_set.websocket_path_route_set[0].name : null
  ssl_configuration {
      #Optional
      certificate_name = oci_load_balancer_certificate.main_certificate.certificate_name
      verify_peer_certificate = false
  }
  connection_configuration {
    idle_timeout_in_seconds = 91      # 1 second more than the 90 in haproxy
  }
}

resource "oci_load_balancer_listener" "signal_api_listener" {
  load_balancer_id = oci_load_balancer.oci_load_balancer.id
  name = "HAProxySignalAPIListener"
  port = 443
  default_backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_bs.name
  protocol = "HTTP"
  hostname_names = concat([ oci_load_balancer_hostname.signal_api_hostname.name ],[ for k,v in oci_load_balancer_hostname.signal_api_hostnames : v.name])
  ssl_configuration {
      #Optional
      certificate_name = oci_load_balancer_certificate.signal_api_certificate.certificate_name
      verify_peer_certificate = false
  }
  connection_configuration {
    idle_timeout_in_seconds = 91      # 1 second more than the 90 in haproxy
  }
}

resource "oci_core_instance_configuration" "oci_instance_configuration" {
  lifecycle {
      create_before_destroy = true
  }

  compartment_id = var.compartment_ocid
  display_name = var.instance_config_name

  defined_tags = local.common_tags
  freeform_tags = local.common_freeform_tags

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
        subnet_id = var.private_subnet_ocid
        nsg_ids = [var.security_group_id]
      }

      source_details {
        source_type = "image"
        image_id = var.image_ocid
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

      defined_tags = local.common_tags
      freeform_tags = local.common_freeform_tags
    }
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
      primary_subnet_id   = var.private_subnet_ocid
      availability_domain = placement_configurations.value
      fault_domains       = [for fd in data.oci_identity_fault_domains.ads_fault_domains[placement_configurations.value].fault_domains : fd.name]
    }
  }

  load_balancers {
    load_balancer_id = oci_load_balancer.oci_load_balancer.id
    backend_set_name = oci_load_balancer_backend_set.oci_load_balancer_bs.name
    port = 80
    vnic_selection = "PrimaryVnic"
  }

  dynamic "load_balancers" {
    for_each = var.websocket_backend_enabled ? [1] : []
    content {
      load_balancer_id = oci_load_balancer.oci_load_balancer.id
      backend_set_name = oci_load_balancer_backend_set.websocket_load_balancer_bs[0].name
      port = 8089
      vnic_selection = "PrimaryVnic"
    }
  }

  defined_tags = local.common_tags
  freeform_tags = local.common_freeform_tags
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
  lb_ip = oci_load_balancer.oci_load_balancer.ip_address_details[0].ip_address
  lb_id = oci_load_balancer.oci_load_balancer.id
}

resource "oci_dns_rrset" "haproxy_dns_record" {
  provider = oci.dns
  zone_name_or_id = var.dns_zone_name
  domain = var.dns_name
  rtype = "A"
  compartment_id = var.dns_compartment_ocid
  items {
    domain = var.dns_name
    rtype = "A"
    ttl = "60"
    rdata = oci_load_balancer.oci_load_balancer.ip_address_details[0].ip_address
  }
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

      timeout = "5m"
    }
  }
  triggers = {
    always_run = "${timestamp()}"
  }

}

resource "null_resource" "cloud_init_output" {
  count = var.instance_pool_size
  depends_on = [data.oci_core_instance.oci_instance_datasources]

  provisioner "local-exec" {
    command = "ssh -o StrictHostKeyChecking=no ${var.user}@${element(local.private_ips, count.index)} 'cloud-init status --wait && echo hostname: $HOSTNAME, privateIp: ${element(local.private_ips, count.index)} - $(cloud-init status)' >> ${var.postinstall_status_file}"
  }
  triggers = {
    always_run = "${timestamp()}"
  }

}

resource "oci_monitoring_alarm" "proxy_5xx_alarm_email" {
    compartment_id = var.compartment_ocid
    destinations = [data.oci_ons_notification_topics.email_notification_topics.notification_topics[0].topic_id]
    display_name = "${var.resource_name_root}-HAProxy5xxAlarm"
    is_enabled = var.alarm_is_enabled
    metric_compartment_id = var.compartment_ocid
    namespace = "oci_lbaas"
    query = "HttpResponses5xx[1m]{backendSetName = \"HAProxyLBBS\", resourceId = \"${oci_load_balancer.oci_load_balancer.id}\"}.sum() > 10"

    severity = "WARNING"
    depends_on = [
      null_resource.cloud_init_output
    ]
    #Optional
    body = var.alarm_5xx_body
    defined_tags = local.common_tags
    message_format = "ONS_OPTIMIZED"
#    metric_compartment_id_in_subtree = var.alarm_metric_compartment_id_in_subtree
#    pending_duration = var.alarm_pending_duration
# can be set to repeat emails while a shard is down
    repeat_notification_duration = var.alarm_repeat_notification_duration
#    resolution = var.alarm_resolution
#    resource_group = var.alarm_resource_group
}

resource "oci_monitoring_alarm" "proxy_health_alarm" {
    compartment_id = var.compartment_ocid
    destinations = local.overall_alarm_targets
    display_name = "${var.resource_name_root}-HAProxyUnhealthyAlarm"
    is_enabled = var.alarm_is_enabled
    metric_compartment_id = var.compartment_ocid
    namespace = "oci_lbaas"
    query = "UnHealthyBackendServers[1m]{backendSetName = \"HAProxyLBBS\", resourceId = \"${oci_load_balancer.oci_load_balancer.id}\"}.max() > 0"
    severity = var.alarm_severity
    depends_on = [
      null_resource.cloud_init_output
    ]
    #Optional
    body = var.alarm_health_body
    defined_tags = local.common_tags
    message_format = "ONS_OPTIMIZED"
    pending_duration = "PT1M"
    repeat_notification_duration = var.alarm_repeat_notification_duration
}

resource "oci_monitoring_alarm" "ws_proxy_5xx_alarm_email" {
    count = var.websocket_backend_enabled ? 1 : 0
    compartment_id = var.compartment_ocid
    destinations = [data.oci_ons_notification_topics.email_notification_topics.notification_topics[0].topic_id]
    display_name = "${var.resource_name_root}-WebSocketLBBS5xxAlarm"
    is_enabled = var.alarm_is_enabled
    metric_compartment_id = var.compartment_ocid
    namespace = "oci_lbaas"
    query = "HttpResponses5xx[1m]{backendSetName = \"WebSocketLBBS\", resourceId = \"${oci_load_balancer.oci_load_balancer.id}\"}.sum() > 10"

    severity = "WARNING"
    depends_on = [
      null_resource.cloud_init_output
    ]
    #Optional
    body = var.ws_alarm_5xx_body
    defined_tags = local.common_tags
    message_format = "ONS_OPTIMIZED"
#    metric_compartment_id_in_subtree = var.alarm_metric_compartment_id_in_subtree
#    pending_duration = var.alarm_pending_duration
# can be set to repeat emails while a shard is down
    repeat_notification_duration = var.alarm_repeat_notification_duration
#    resolution = var.alarm_resolution
#    resource_group = var.alarm_resource_group
}

resource "oci_monitoring_alarm" "ws_proxy_health_alarm" {
    count = var.websocket_backend_enabled ? 1 : 0
    compartment_id = var.compartment_ocid
    destinations = local.overall_alarm_targets
    display_name = "${var.resource_name_root}-WebSocketLBBSUnhealthyAlarm"
    is_enabled = var.alarm_is_enabled
    metric_compartment_id = var.compartment_ocid
    namespace = "oci_lbaas"
    query = "UnHealthyBackendServers[1m]{backendSetName = \"WebSocketLBBS\", resourceId = \"${oci_load_balancer.oci_load_balancer.id}\"}.max() > 0"
    severity = var.alarm_severity
    depends_on = [
      null_resource.cloud_init_output
    ]
    #Optional
    body = var.ws_alarm_health_body
    defined_tags = local.common_tags
    message_format = "ONS_OPTIMIZED"
    pending_duration = "PT1M"
    repeat_notification_duration = var.alarm_repeat_notification_duration
}

# these resources had no count before the switch: keep the ones that exist
moved {
  from = oci_load_balancer_backend_set.websocket_load_balancer_bs
  to = oci_load_balancer_backend_set.websocket_load_balancer_bs[0]
}

moved {
  from = oci_load_balancer_path_route_set.websocket_path_route_set
  to = oci_load_balancer_path_route_set.websocket_path_route_set[0]
}

moved {
  from = oci_monitoring_alarm.ws_proxy_5xx_alarm_email
  to = oci_monitoring_alarm.ws_proxy_5xx_alarm_email[0]
}

moved {
  from = oci_monitoring_alarm.ws_proxy_health_alarm
  to = oci_monitoring_alarm.ws_proxy_health_alarm[0]
}

output "private_ips" {
  value = local.private_ips
}

output "lb_ip" {
  value = local.lb_ip
}

output "lb_id" {
  value = local.lb_id
}
