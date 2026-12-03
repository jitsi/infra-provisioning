variable "oracle_region" {}
variable "tenancy_ocid" {}
variable "compartment_ocid" {}
variable "environment" {}
variable "environment_type" {
  default = "dev"
}
variable "tag_namespace" {
  default = "jitsi"
}
variable "alarm_email_topic_name" {}
variable "alarm_is_enabled" {
  default = "true"
}
variable "alarm_severity" {
  default = "WARNING"
}
variable "absence_detection_period" {
  default = "5m"
}
variable "alarm_pending_duration" {
  default = "PT5M"
}
variable "alarm_body" {
  default = "WARNING: No OCI health check data (oci_healthchecks HTTP.isHealthy) for any shard in this region. Shard HealthAlarm and HealthAnyAlarm cannot fire until the data returns. Check OCI status and watch shards through Prometheus (signal_health) and Probe_Shard_Unhealthy meanwhile."
}

locals {
  alarm_name = "${var.environment}-${var.oracle_region}-HealthCheckMetricsAbsentAlarm"
  common_tags = {
    "${var.tag_namespace}.Name"             = local.alarm_name
    "${var.tag_namespace}.environment"      = var.environment
    "${var.tag_namespace}.environment_type" = var.environment_type
  }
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

data "oci_ons_notification_topics" "email_notification_topics" {
  compartment_id = var.compartment_ocid
  name           = var.alarm_email_topic_name
}

resource "oci_monitoring_alarm" "healthcheck_absent" {
  compartment_id        = var.compartment_ocid
  destinations          = [data.oci_ons_notification_topics.email_notification_topics.notification_topics[0].topic_id]
  display_name          = local.alarm_name
  is_enabled            = var.alarm_is_enabled
  metric_compartment_id = var.compartment_ocid
  namespace             = "oci_healthchecks"
  query                 = "HTTP.isHealthy[1m]{resourceDisplayName =~ \"*-HealthCheck\"}.grouping().absent(${var.absence_detection_period})"
  severity              = var.alarm_severity

  body             = var.alarm_body
  defined_tags     = local.common_tags
  message_format   = "ONS_OPTIMIZED"
  pending_duration = var.alarm_pending_duration
}
