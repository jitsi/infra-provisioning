variable "dc" {
  type = string
}

variable "prometheus_hostname" {
  type = string
}

variable "prometheus_version" {
  type = string
  default = "v2.55.1"
}

variable "enable_remote_write" {
  type = string
  default = "false"
}

variable "enable_incoming_write" {
  type = string
  default = "true"
}

variable "grafana_url" {
  type = string
  default = ""
}

variable "global_alertmanager_host" {
  type = string
  default = ""
}

variable "pages_via_global" {
  type = bool
  default = false
  description = "also send page=true alerts to the global alertmanager; must match the regional alertmanager's pages_via_global"
}

variable "environment_type" {
  type = string
  description = "route remote_write target and control whether 'severe' alerts are allowed"
  default = "nonprod"
}

variable "core_deployment" {
  type = bool
  description = "this is a deployment of that includes shards and jvbs" 
  default = false
}

variable "core_extended_services" {
  type = bool
  description = "the deployment has extended services like jibri, jigasi, etc."
  default = false
}

variable "production_alerts" {
  type = bool
  description = "use production alert thresholds for system alerts"
  default = false
}

variable "autoscaler_alerts" {
  type = bool
  description = "use autoscaler alerts for this deployment"
  default = false
}

variable "custom_alerts" {
  type = string
  description = "custom alerts to be added to the alerts.yml file"
  default = ""
}

variable "custom_external_labels" {
  type = string
  description = "custom external labels for prometheus.yml remote writes"
  default = ""
}

variable "custom_relabels" {
  type = string
  description = "custom relabel rules for prometheus.yml scrapes"
  default = ""
}

job "[JOB_NAME]" {
  datacenters = ["${var.dc}"]
  type        = "service"
  priority    = 75

  update {
    max_parallel = 1
    stagger      = "10s"
  }

  group "prometheus" {
    count = 1

    restart {
      attempts = 3
      delay    = "25s"
      interval = "5m"
      mode = "delay"
    }

    constraint {
      attribute  = "${meta.pool_type}"
      value     = "consul"
    }

    network {
      port "prometheus_ui" {
        to = 9090
      }
    }

    volume "prometheus" {
      type      = "host"
      read_only = false
      source    = "prometheus"
    }

    task "prometheus" {
      user = "root"
      driver = "docker"

      vault {
        change_mode = "noop"
      }

      config {
        image = "prom/prometheus:${var.prometheus_version}"
        force_pull = false
        ports = ["prometheus_ui"]
        args = [
          "--web.enable-remote-write-receiver",
          "--config.file=/local/prometheus.yml"
        ]
      }

      volume_mount {
        volume      = "prometheus"
        destination = "/prometheus"
        read_only   = false
      }

      template {
        destination = "local/prometheus.yml"
        data = <<EOH
---
global:
  scrape_interval:     10s
  evaluation_interval: 5s

  external_labels:
    datacenter: '${var.dc}'
    environment: '{{ env "meta.environment" }}'
    region: '{{ env "meta.cloud_region" }}'
${var.custom_external_labels}

alerting:
  %{ if var.environment_type != "prod" }alert_relabel_configs:
    - action: replace
      source_labels: [severity]
      target_label: severity
      regex: 'severe'
      replacement: 'warn'%{~ endif }
  alertmanagers:
  - consul_sd_configs:
    - server: '{{ env "NOMAD_IP_prometheus_ui" }}:8500'
      services: ['alertmanager']
  %{ if var.global_alertmanager_host != "" }- static_configs:
    - targets:
      - '${ var.global_alertmanager_host}'
    scheme: https
    alert_relabel_configs:
      - action: keep
        source_labels: [scope%{ if var.pages_via_global }, page%{ endif }]
        regex: 'global%{ if var.pages_via_global };.*|.*;true%{ endif }'%{~ endif }

rule_files:
  - "alerts.yml"

scrape_configs:
  - job_name: 'alertmanager'
    consul_sd_configs:
    - server: '{{ env "NOMAD_IP_prometheus_ui" }}:8500'
      services: ['alertmanager']
    metric_relabel_configs:
      - target_label: service
        replacement: 'alertmanager'
${var.custom_relabels}
  - job_name: 'cloudprober'
    scrape_interval: 10s
    consul_sd_configs:
    - server: '{{ env "NOMAD_IP_prometheus_ui" }}:8500'
      services: ['cloudprober']
    metric_relabel_configs:
      - target_label: service
        replacement: 'cloudprober'
${var.custom_relabels}
  - job_name: 'opus-transcriber-proxy-monitor'
    scrape_interval: 30s
    metrics_path: /metrics
    consul_sd_configs:
    - server: '{{ env "NOMAD_IP_prometheus_ui" }}:8500'
      services: ['opus-transcriber-proxy-monitor']
    metric_relabel_configs:
      - target_label: service
        replacement: 'jitsi'
${var.custom_relabels}
  - job_name: 'gitea-mirror'
    scrape_interval: 60s
    metrics_path: /metrics
    consul_sd_configs:
    - server: '{{ env "NOMAD_IP_prometheus_ui" }}:8500'
      services: ['gitea-mirror-metrics']
    metric_relabel_configs:
      - target_label: service
        replacement: 'infra'
${var.custom_relabels}
  - job_name: 'prometheus'
    scrape_interval: 5s
    static_configs:
      - targets: ['localhost:9090']
    metric_relabel_configs:
      - target_label: service
        replacement: 'prometheus'
${var.custom_relabels}
  - job_name: 'telegraf'
    consul_sd_configs:
    - server: '{{ env "NOMAD_IP_prometheus_ui" }}:8500'
      services: ['telegraf']
    scrape_interval: 30s
    metrics_path: /metrics
    relabel_configs:
      # keep the node name so target-level alerts can name the host; `up` would
      # otherwise carry only instance (an ip:port, and a dynamic port on nomad nodes)
      - source_labels: ['__meta_consul_node']
        target_label: node
      # nomad sets external_source on the services it registers; VM telegraf leaves
      # it unset, which lets alerts tell the two populations apart
      - source_labels: ['__meta_consul_service_metadata_external_source']
        target_label: registered_by
%{ if var.custom_relabels != "" }
    metric_relabel_configs:
${var.custom_relabels}
%{~ endif }

{{ with secret "secret/default/prometheus/remote_write/${ var.environment_type }" }}
remote_write:
  - url: "{{ .Data.data.endpoint }}"
    basic_auth:
      username: "{{ .Data.data.username }}"
      password: "{{ .Data.data.password }}"
    headers:
      X-Scope-OrgID: "{{ .Data.data.username }}"
{{ end }}
EOH
    }

    template {
        destination = "local/alerts.yml"
        left_delimiter = "{{{"
        right_delimiter = "}}}"
        data = <<EOH
---
groups:
- name: infra_service_alerts
  rules:
  - alert: Alertmanager_Down
    expr: absent(up{job="alertmanager"})
    for: 5m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: alertmanager service is down in ${var.dc}
      description: >-
        Metrics from alertmanager are not being received in ${var.dc}. This
        means that alerts are not being emitted from the datacenter. Thus, the
        fact that you received an alert from this datacenter is quite curious
        indeed.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=alertmanager_down
  - alert: AlertEmailer_Down
    expr: absent(flask_exporter_info{service="alert-emailer"})
    for: 10m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: alert-emailer service is down in ${var.dc}
      description: >-
        The alert-email service is not emitting metrics in ${var.dc}. This means that alert emails
        are not being sent from the datacenter, which will mean that SMOKE alerts will not be sent
        anywhere.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=alertemailer_down
  %{ if var.environment_type == "prod" }- alert: AlertEmailer_Config
    expr: default_email_subscribed < 1
    for: 10m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: the default email is not subscribed to alert-emailer ${var.dc}
      description: >-
        The default email address for alerts is not properly subscribed to the topic that is being
        used by alert-emailer in ${var.dc}. It needs to be re-subscribed and whoever unsubscribed it
        needs a stern talking to.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=alert_emailer%{ endif }
  - alert: Canary_Down
    expr: absent(nginx_connections_accepted{service="canary"})
    for: 5m
    labels:
      service: infra
      severity: severe
      page: true
    annotations:
      summary: canary service is down in ${var.dc}
      description: >-
        Metrics are not being collected from the canary service in ${var.dc}. The
        service is likely down and that latency metrics are not being collected.
        This may also lead to Cloudflare reporting the region as down.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=canary_down
  - alert: Cloudprober_Down
    expr: absent(up{job="cloudprober"})
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: cloudprober service is down in ${var.dc}
      description: >-
        Metrics from cloudprober are not being received in ${var.dc}. This means
        that data from synthetic probes is not being collected or alerted on in
        this datacenter.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=cloudprober_down
  - alert: Consul_Down
    expr: min(consul_members_servers) < 3
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: there are fewer than 3 consul servers in ${var.dc}
      description: >-
        At least one consul server is reporting that there are fewer than three
        consul servers in ${var.dc}, which means the cluster is incomplete. This
        may mean that service discovery may be compromised. Currently {{ $value }}
        servers are being reported as up.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=consul_down
  - alert: Consul_Down
    expr: absent(consul_server_isLeader)
    for: 5m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: the consul cluster is down in ${var.dc}
      description: >-
        The consul cluster in ${var.dc} is not emitting metrics and may be
        entirely down. This may mean that service discovery may not be
        functioning and all service may be compromised.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=consul_down
  - alert: Nomad_Down
    expr: count(nomad_runtime_alloc_bytes) < 3
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: nomad service is compromised in ${var.dc}
      description: >-
        There are fewer than 3 nomad clients emitting metrics in ${var.dc}. This
        may mean that service orchestration and job placement are not functioning.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_down
  - alert: Nomad_Down
    expr: absent(nomad_runtime_alloc_bytes)
    for: 5m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: nomad service is completely down in ${var.dc}
      description: >-
        No nomad clients are emitting metrics in ${var.dc}. This may mean that
        service orchestration and job placement are not functioning.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_down
  - alert: Nomad_Evals_Blocked
    expr: max(nomad_nomad_blocked_evals_total_blocked) > 0
    for: 30m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: nomad has evaluations blocked on resources in ${var.dc}
      description: >-
        Nomad has held at least one evaluation in the blocked state for 30m in
        ${var.dc}. A blocked evaluation means the scheduler gave up placing an
        allocation -- usually resources exhausted on every eligible node -- and
        will not retry on its own until cluster state changes. This counter is
        published by the nomad leader and so covers the whole cluster: the
        blocked job may belong to another datacenter. Check
        `nomad eval list -status=blocked` and the affected job's placement
        failure for the exhausted dimension.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_evals_blocked
  - alert: Prometheus_Down
    expr: absent(up{job="prometheus"})
    for: 5m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: prometheus service is down in ${var.dc}
      description: >-
        No prometheus services are emitting metrics in ${var.dc}. This may mean
        that no metrics are being stored or served.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=prometheus_down
  - alert: Telegraf_Down
    expr: >-
      up{job="telegraf", registered_by="nomad"} == 0
        unless on (node)
      (label_replace(max by (exported_node) (consul_health_checks_critical{check_id="serfHealth"}),
         "node", "$1", "exported_node", "(.+)") == 1)
    for: 15m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: telegraf on {{ $labels.node }} in ${var.dc} is not scrapeable
      description: >-
        The telegraf endpoint on {{ $labels.node }} ({{ $labels.instance }}) in
        ${var.dc} has failed every scrape for 15m while consul still sees the
        node as alive. Metrics for that node are not being collected, which
        also silences every other alert that depends on them -- including the
        pool_type-scoped ones that would otherwise report a missing service on
        this node.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=telegraf_down
  - alert: Telegraf_Metrics_Empty
    expr: >-
      max_over_time(up{job="telegraf"}[2m]) == 1
        unless on (instance)
      system_load1
    for: 10m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: telegraf on {{ $labels.node }} in ${var.dc} answers scrapes but returns no host metrics
      description: >-
        The telegraf endpoint on {{ $labels.node }} ({{ $labels.instance }}) in
        ${var.dc} has answered every scrape for 10m without any host metrics
        (at most telegraf's own runtime metrics). The host still accepts
        connections but has stopped collecting metrics, which is what a VM
        looks like when its boot volume has stopped responding. Every alert
        that depends on metrics from this host is silent.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=telegraf_metrics_empty
  - alert: Consul_Member_Failed
    expr: >-
      (label_replace(max by (exported_node) (consul_health_checks_critical{check_id="serfHealth"}),
         "node", "$1", "exported_node", "(.+)") == 1)
        and on (node) up{job="telegraf", registered_by="nomad"}
    for: 30m
    labels:
      service: infra
      severity: smoke
    annotations:
      summary: nomad node {{ $labels.node }} in ${var.dc} is a failed consul member
      description: >-
        Consul in ${var.dc} has had the serf health check of {{ $labels.node }}
        critical for 30m: the agent stopped gossiping without leaving, which is
        what a hard terminate of a nomad node looks like. Its services stay in
        the catalog until the 72h reap, so service discovery keeps pointing at
        a host that is gone. If the OCI instance is terminated, remove the
        member now with `consul force-leave -prune`; if it is running, the
        consul agent on it needs attention.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=consul_member_failed
  - alert: Nomad_Job_Restarts_High
    expr: sum(sum_over_time(nomad_client_allocs_restart_sum{task!="cloudprober"}[1h])) by (task) >= 15
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: jobs for {{ $labels.task }} in ${var.dc} have had high restarts
      description: >-
        The {{ $labels.task }} task in ${var.dc} has restarted on average of
        once every 5 minutes in the last hour. This may mean that the service is
        not stable or is being killed for some reason. This could simply be a
        service which restarts frequently due to consul-template updates, etc.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_job
  - alert: Nomad_Job_Restarts_High
    expr: sum(sum_over_time(nomad_client_allocs_restart_sum{task!="cloudprober"}[20m])) by (task) >= 4
    for: 2m
    labels:
      service: infra
      severity: smoke
    annotations:
      summary: jobs for {{ $labels.task }} in ${var.dc} have had high restarts
      description: >-
        The {{ $labels.task }} task in ${var.dc} has restarted on average of
        once every 5 minutes in the last 20 minutes. This may mean that the
        service is not stable or is being killed for some reason. This could
        simply be a service which restarts frequently due to consul-template
        updates, etc.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_job
  - alert: Nomad_Job_Memory_Use_High
    expr: 100 * (nomad_client_allocs_memory_usage{task!~"prometheus|gpu-monitor"} - nomad_client_allocs_memory_cache{task!~"prometheus|gpu-monitor"}) / nomad_client_allocs_memory_allocated{task!~"prometheus|gpu-monitor"} > 85
    for: 20m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: memory use for {{ $labels.exported_job }} on {{ $labels.node }} in ${var.dc} is high
      description: >-
        The {{ $labels.exported_job }} job on {{ $labels.node }} in ${var.dc} has been using more than 85% of its
        allocated memory for the last 20 minutes. It was most recently at {{ $value }}. Consider
        modifying the allocated memory and re-deploying the job.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_job
  # coturn is excluded only where production_alerts is off (meet-jit-si et al).
  # Those pools are scaled down hard, so coturn routinely runs over its static
  # cpu = 10000 reservation while the host still has plenty of headroom, which
  # pages daily for nothing. prod-8x8 pools are sized so that crossing the
  # reservation is worth knowing about, so the alert stays armed there.
  # Host-level saturation is covered either way by System_CPU_Usage_High and
  # Coturn_UDP_Errors_High.
  - alert: Nomad_Job_CPU_Use_High
    expr: 100 * nomad_client_allocs_cpu_total_ticks%{ if ! var.production_alerts }{task!~"coturn"}%{ endif } / nomad_client_allocs_cpu_allocated%{ if ! var.production_alerts }{task!~"coturn"}%{ endif } > 85
    for: 10m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: cpu use for {{ $labels.exported_job }} in ${var.dc} is high
      description: >-
        The {{ $labels.exported_job }} job in ${var.dc} has been using more than 85% of its
        allocated CPU for the last 10 minutes. It was most recently at {{ $value }}. Consider
        modifying the allocated CPU and re-deploying the job.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=nomad_job
  - alert: Fabio_Task_Missing
    expr: |-
      label_replace(
        count by (host) (mem_total{pool_type="general"})
          unless on (host)
        count by (host) (docker_container_cpu_usage_percent{pool_type="general", com_hashicorp_nomad_task_name="ext-fabio"}),
        "task", "ext-fabio", "", "")
      or
      label_replace(
        count by (host) (mem_total{pool_type="general"})
          unless on (host)
        count by (host) (docker_container_cpu_usage_percent{pool_type="general", com_hashicorp_nomad_task_name="int-fabio"}),
        "task", "int-fabio", "", "")
    for: 10m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: fabio task {{ $labels.task }} is not running on {{ $labels.host }} in ${var.dc}
      description: >-
        The node {{ $labels.host }} has pool_type=general but no {{ $labels.task }}
        container running on it. Fabio is the ingress for every nomad service in
        ${var.dc}. The OCI load balancer health check drops this node from rotation,
        so traffic keeps flowing on the remaining general nodes with reduced
        capacity, and nothing else reports the gap. If every general node in the
        datacenter is listed, the cloudprober probes behind fabio will also fail
        and Probe_Unhealthy will alert. Container presence comes from telegraf's
        docker input, because nomad allocation metrics are not emitted on
        general-pool nodes in every environment.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=fabio_task_missing

  - alert: Gitea_Mirror_Stale
    # The regional Gitea mirror's /ready gate only ever guards the FIRST sync, so a
    # replica keeps serving happily even if every scheduled pull since has failed --
    # handing booting VMs progressively older infra code with nothing else to notice.
    # gitea_mirror_last_sync_timestamp_seconds is Gitea's own mirror_updated, which
    # advances on each successful pull; the default mirror interval is 10m, so an hour
    # without one means several consecutive failures. The series is absent until a repo
    # has synced at least once, so a replica still doing its first clone cannot fire this.
    expr: time() - gitea_mirror_last_sync_timestamp_seconds > 3600
    for: 10m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: gitea mirror {{ $labels.repo }} is stale in ${var.dc}
      description: >-
        The regional Gitea mirror in ${var.dc} has not pulled {{ $labels.repo }} from
        GitHub for over an hour (last sync {{ $value | humanizeDuration }} ago), while the
        mirror interval is 10m. The replica is still serving the last snapshot, so VM boots
        are cloning increasingly stale code. Check the sync-gate logs and the mirror's
        status page for the repo.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=gitea_mirror
  - alert: Gitea_Mirror_Stale
    # Same signal held far longer: the mirror has been failing to pull for most of a day,
    # so anything booting from it is materially behind main.
    expr: time() - gitea_mirror_last_sync_timestamp_seconds > 21600
    for: 10m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: gitea mirror {{ $labels.repo }} has been stale for hours in ${var.dc}
      description: >-
        The regional Gitea mirror in ${var.dc} has not pulled {{ $labels.repo }} from GitHub
        for over six hours (last sync {{ $value | humanizeDuration }} ago). VM boots served
        by this mirror are getting materially outdated infra code. Check whether GitHub
        auth (the PAT in secret/default/gitea/github) or egress is broken.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=gitea_mirror

- name: cloudprober_alerts
  rules:
  - alert: Probe_Unhealthy
    expr: (cloudprober_failure{probe!~"shard|shard_https"} > 0) or (cloudprober_timeouts{probe!~"shard|shard_https"} > 0)
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: the {{ $labels.probe }} probe from ${var.dc} to {{ $labels.dst }} is unhealthy
      description: >-
        The {{ $labels.probe }} http probe from ${var.dc} to {{ $labels.dst }}
        timed-out or received unhealthy responses for 5 minutes.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_unhealthy
  - alert: Probe_Unhealthy
    expr: (cloudprober_failure{probe!~"shard|shard_https"} > 0) or (cloudprober_timeouts{probe!~"shard|shard_https"} > 0)
    for: 10m
    labels:
      service: infra
      severity: "{{ if $labels.severity }}{{ $labels.severity }}{{ else }}severe{{ end }}"
    annotations:
      summary: the {{ $labels.probe }} probe from ${var.dc} to {{ $labels.dst }} is unhealthy
      description: >-
        The {{ $labels.probe }} probe from ${var.dc} to {{ $labels.dst }}
        timed-out or received unhealthy responses for 10+ minutes.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_unhealthy
  - alert: Probe_Shard_Unhealthy
    expr: ((cloudprober_failure{probe=~"shard|shard_https"} > 0) and on(dst) count_over_time(cloudprober_total{probe=~"shard|shard_https"}[5m:1m]) >= 5) or ((cloudprober_timeouts{probe=~"shard|shard_https"} > 0) and on(dst) count_over_time(cloudprober_total{probe=~"shard|shard_https"}[5m:1m]) >= 5) > 0
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: false
    annotations:
      summary: shard {{ $labels.dst }} probe returned failed or timed-out from ${var.dc}
      description: >-
        An internal probe from ${var.dc} to the {{ $labels.dst }} shard
        timed-out or received an unhealthy response from signal-sidecar. This
        may be due to a variety of issues. If a local probe failed it is likely
        due to an unhealthy prosody or jicofo, if it's a remote probe then there
        may be a network issue between regions.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_shard_unhealthy
  - alert: Probe_Site_Unhealthy
    expr: ((cloudprober_failure{probe="haproxy_region"} > 0) and on(dst) count_over_time(cloudprober_total{probe="haproxy_region"}[5m:1m]) >= 5) or ((cloudprober_timeouts{probe="haproxy_region"} > 0) and on(dst) count_over_time(cloudprober_total{probe="haproxy_region"}[5m:1m]) >= 5) > 0
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: the site {{ $labels.dst }} probe returned failed or timed-out from ${var.dc}
      description: >-
        An internal probe from ${var.dc} to the {{ $labels.dst }} timed-out or received an unhealthy
        response. This may mean that the entire site is down from the perspective of this
        region and should be investigated immediately.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_site_unhealthy
  - alert: Opus_Transcriber_Proxy_Monitor_Unhealthy
    # The opus-transcriber-proxy-monitor service (opus-transcriber-proxy in monitor mode) exposes
    # opus_transcriber_proxy_monitor_healthy as a persistent gauge (1 healthy, 0 unhealthy); it is
    # 0 once every attempt of a check against /transcribe has failed (three by default, done in
    # the service) and stays 0 until a check succeeds. min() collapses the single
    # service instance to one alert. Absent where the monitor is not deployed (no data -> never
    # fires); pages only where alertmanager paging is enabled.
    expr: min(opus_transcriber_proxy_monitor_healthy) < 1
    for: 2m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: the opus-transcriber-proxy transcription monitor is unhealthy in ${var.dc}
      description: >-
        The opus-transcriber-proxy /transcribe monitor in ${var.dc} failed every attempt of a
        check, so live transcription is likely broken for some or all sessions. The
        opus-transcriber-proxy-monitor Nomad service replays a sample audio dump against the
        /transcribe endpoint on an interval, with up to three attempts per check on one session,
        so all of them reach the same Cloudflare container and location. Check its allocation
        logs for the failure reason and session id, then the proxy's container logs for that
        session to see the provider error and the container location.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=opus_transcriber_proxy_monitor_unhealthy
  - alert: Opus_Transcriber_Proxy_Monitor_Down
    # The monitor service itself is not being scraped (crashed, unscheduled, or unhealthy), so
    # transcription health is unknown. Warn only (does not page) since it is not itself an outage;
    # only fires where the monitor is expected to run, i.e. its Prometheus target exists.
    expr: max(up{job="opus-transcriber-proxy-monitor"}) < 1
    for: 15m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: the opus-transcriber-proxy transcription monitor is down in ${var.dc}
      description: >-
        The opus-transcriber-proxy-monitor service in ${var.dc} has not been scrapeable for 15m, so
        the transcription monitor is not reporting. Check the opus-transcriber-proxy-monitor Nomad job.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=opus_transcriber_proxy_monitor_down
  - alert: OTP_Backend_Errors
    # opus-transcriber-proxy (a Cloudflare Container) pushes otp_* metrics through
    # alloy-cloudflare into this region's prometheus, so this only has data in the 8x8
    # deployment environments (absent elsewhere -> never fires). The counter is registered
    # lazily by the service: the series does not exist until the first backend error ever
    # occurs, and the first increment after series creation may be missed since increase()
    # needs two samples.
    #
    # The max without (collector_replica) is not cosmetic. alloy-cloudflare runs several
    # collector replicas and each one carries a full copy of a container's cumulative
    # counter, so a bare sum() adds the same container in as many times as there are
    # replicas. Observed 2026-09-10: collector_replica eu-frankfurt-1-0 and -1 both
    # reported 84 for the same instance. Firing was never affected (the threshold is > 0),
    # but the count quoted in the description below was inflated by the replica count.
    # max without() collapses the copies first and is a no-op where the label is absent.
    expr: sum by (env, job) (max without (collector_replica) (increase(otp_backend_errors_total[5m]))) > 0
    for: 2m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: opus-transcriber-proxy backend errors in {{ $labels.env }} via ${var.dc}
      description: >-
        The opus-transcriber-proxy ({{ $labels.env }}) reported backend errors in the last
        5 minutes (currently {{ $value | printf "%.0f" }} over 5m), ingested via
        alloy-cloudflare in ${var.dc}. The proxy failed talking to its transcription
        backend; check the opus-transcriber-proxy Cloudflare Container logs.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=otp_backend_errors
  - alert: OTP_Backend_Errors
    # Same signal held for 15m: backend errors are ongoing rather than a blip. Severe but
    # does not page - Opus_Transcriber_Proxy_Monitor_Unhealthy above pages when transcription is
    # actually broken end-to-end.
    expr: sum by (env, job) (max without (collector_replica) (increase(otp_backend_errors_total[5m]))) > 0
    for: 15m
    labels:
      service: jitsi
      severity: severe
    annotations:
      summary: sustained opus-transcriber-proxy backend errors in {{ $labels.env }} via ${var.dc}
      description: >-
        The opus-transcriber-proxy ({{ $labels.env }}) has reported backend errors
        continuously for 15+ minutes (most recently {{ $value | printf "%.0f" }} over 5m),
        ingested via alloy-cloudflare in ${var.dc}. The transcription backend is likely
        unhealthy; check the opus-transcriber-proxy Cloudflare Container logs and the
        backend service health.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=otp_backend_errors
  - alert: OTP_Backend_Handshake_Failures
    # Early warning for a flaky transcription provider, which the two alerts above no
    # longer give on their own. opus-transcriber-proxy now retries a failed provider
    # handshake (up to 4 attempts with backoff), so a transient blip is absorbed and
    # never reaches otp_backend_errors_total - by design, that is the noise reduction we
    # wanted. This counter increments on every failed ATTEMPT, including the ones a retry
    # then rescues, so it still sees the provider degrading while the proxy is masking it.
    #
    # Same caveats as otp_backend_errors_total: 8x8 deployment environments only, and the
    # series does not exist until the first handshake failure (so it cannot fire before
    # the proxy build carrying the counter is rolled out).
    #
    # Threshold is deliberately well clear of the absorbed baseline rather than > 0: over
    # the 7 days to 2026-09-10 the pre-retry failure rate was mostly zero with occasional
    # 2-10/hour scatter, which post-retry becomes roughly 20-40 attempts/hour, against
    # 421/hour at the peak of that day's fleet-wide xAI 503 incident. 20 per 10m
    # (~120/hour) sits above the scatter and well below a real outage. Held for 10m so an
    # isolated burst does not fire. Warn only - it does not page, and if the degradation
    # is bad enough to break transcription, Opus_Transcriber_Proxy_Monitor_Unhealthy pages.
    expr: sum by (env, job, provider) (max without (collector_replica) (increase(otp_backend_handshake_failures_total[10m]))) > 20
    for: 10m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: opus-transcriber-proxy handshake failures to {{ $labels.provider }} in {{ $labels.env }} via ${var.dc}
      description: >-
        The opus-transcriber-proxy ({{ $labels.env }}) has been failing handshakes to the
        {{ $labels.provider }} transcription backend for 10+ minutes (currently
        {{ $value | printf "%.0f" }} failed attempts over 10m), ingested via
        alloy-cloudflare in ${var.dc}. Its retry is absorbing these, so transcription may
        still look healthy - this is an early warning that the provider is degrading.
        Check the opus-transcriber-proxy Cloudflare Container logs for the rejection
        status and xAI request id, and whether OTP_Backend_Errors is also firing (which
        would mean retries are being exhausted and connections actually lost).
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=otp_backend_handshake_failures
  - alert: Probe_Ingress_Region_Unhealthy
    expr: cloudprober_haproxy_region_check_passed < 1
    for: 5m
    labels:
      service: jitsi
      severity: %{ if var.environment_type != "prod" }disabled%{ else }smoke%{ endif }
    annotations:
      summary: domain probe from ${var.dc} reached an haproxy outside the local region for 2+ minutes
      description: >-
        A cloudprober probe to the domain reached an haproxy outside of the
        local region. This means that cloudflare may not be routing requests to
        ${var.dc} for some reason. This could mean that health checks are
        failing on a regional load balancer, it may have something to do with
        the way that cloudflare is chosing destinations via proximity, or it
        could perhaps be due to the vicissitudes of life.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_ingress_region_unhealthy
  - alert: Probe_Latency
    expr: avg_over_time(cloudprober_latency{probe="canary"}[5m]) > 750
    for: 10m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: http probe from ${var.dc} to {{ $labels.dst }} has had high latency for 10+ minutes
      description: >-
        The {{ $labels.probe }} http probe from ${var.dc} to {{ $labels.dst }}
        has had latency averaging over 750 ms for 10 minutes, and was most
        recently at {{ $value }} ms.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_latency
  - alert: Probe_Latency
    expr: avg_over_time(cloudprober_latency{probe="canary"}[5m]) > 1500
    for: 15m
    labels:
      service: infra
      severity: severe
      page: false
    annotations:
      summary: http probe from ${var.dc} to {{ $labels.dst }} has extremely high latency for 15+ minutes
      description: >-
        The {{ $labels.probe }} http probe from ${var.dc} to {{ $labels.dst }}
        has had latency averaging over 1500 ms for 15 minutes, and was most
        recently at {{ $value }} ms.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=probe_latency

- name: system_alerts
  rules:%{ if var.production_alerts }
  # A recording jibri runs Chrome and ffmpeg at 60-85% CPU in normal operation,
  # so it gets higher thresholds. ffmpeg loses real-time speed near 90%.
  - alert: System_CPU_Usage_High
    expr: (100 - cpu_usage_idle{role!="java-jibri"} > 70) or (100 - cpu_usage_idle{role="java-jibri"} > 85)
    for: 5m
    labels:
      service: infra
      severity: smoke
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} has had CPU usage > {{ if eq $labels.role "java-jibri" }}85{{ else }}70{{ end }}% for 5 minutes
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} has
        had a CPU running at over {{ if eq $labels.role "java-jibri" }}85{{ else }}70{{ end }}% in the last 5 minutes. It was most
        recently at {{ $value | printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_cpu_usage_high
  - alert: System_CPU_Usage_High
    expr: (100 - cpu_usage_idle{role!="java-jibri"} > 80) or (100 - cpu_usage_idle{role="java-jibri"} > 90)
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} has had CPU usage > {{ if eq $labels.role "java-jibri" }}90{{ else }}80{{ end }}% for 5 minutes
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} has
        had a CPU running at over {{ if eq $labels.role "java-jibri" }}90{{ else }}80{{ end }}% in the last 5 minutes. It was most
        recently at {{ $value | printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_cpu_usage_high%{ else }
  - alert: System_CPU_Usage_High
    expr: 100 - cpu_usage_idle > 95
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} has had CPU usage > 95% for 5 minutes
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} has
        had a CPU running at over 95% in the last 5 minutes. It was most
        recently at {{ $value | printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_cpu_usage_high
  - alert: System_CPU_Usage_High
    expr: 100 - cpu_usage_idle > 90
    for: 1h
    labels:
      service: infra
      severity: severe
      page: false
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} has had CPU usage > 90% for 1 hour
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} has
        had a CPU running at over 90% for an hour. This should be investigated
        immediately. It was most recently at {{ $value | printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_cpu_usage_high%{ endif }
  - alert: System_CPU_Steal_High
    expr: cpu_usage_steal > 15
    for: 10m
    labels:
      service: infra
      severity: severe 
      page: false
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} has had CPU steal > 15% for 10 minutes
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} has
        had a CPU steal at over 15% for 10 minutes. This should be investigated
        and may be a warning sign of poor user experience. It was most recently
        at {{ $value | printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_cpu_steal_high
  - alert: System_Memory_Usage_High
    expr: (mem_total - mem_available) / mem_total * 100 > 80
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} has had memory usage > 80% for 5 minutes.
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} is
        utilizing over 80% of its memory in the last 5 minutes. It was most
        recently at {{ $value | printf "%.2f"}}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_memory_usage_high
  - alert: System_Disk_Usage_High
    expr: (disk_used_percent{path="/"} or max(100-(disk_free{path="/."}/disk_total{path="/."})*100) by (host)) > 80
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} is using over 80% of its disk space
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} is
        using over 80% of its disk space. It was most recently at {{ $value |
        printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_disk_usage_high
  - alert: System_Disk_Usage_High
    expr: (disk_used_percent{path="/"} or max(100-(disk_free{path="/."}/disk_total{path="/."})*100) by (host)) > 90
    for: 5m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: host {{ $labels.host }} in ${var.dc} is using over 90% of its disk space
      description: >-
        host {{ $labels.host }} in ${var.dc} with role {{ $labels.role }} is
        using over 90% of its disk space. It was most recently at {{ $value |
        printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=system_disk_used_high
%{ if var.core_deployment }
- name: core_service_alerts
  rules:
  - alert: HAProxy_Redispatch_Rate_High
    expr: max_over_time(increase(haproxy_wredis[1m])[5m:1m]) > 4
    for: 1m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: haproxy in ${var.dc} is redispatching too many requests
      description: >-
        A HAProxy in ${var.dc} is unable to route requests to one or more shards, and has moved
        rooms to a different shard. This means that users will have been reloaded onto new shards.
        This is usually indicative of network issues between HAProxy and the shards and should be
        investigated.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_redispatch_rate_high
  - alert: HAProxy_Redispatch_Rate_High
    expr: count_over_time(((increase(haproxy_wredis[1m]) > bool 0) > 0)[10m:1m]) > 3
    for: 1m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: haproxies in ${var.dc} is redispatching too many requests
      description: >-
        HAProxies in ${var.dc} are unable to route requests to one or more shards, and have moved
        rooms to a different shard. This means that users have been reloaded onto new shards. This 
        has happened at at least 4 different points during the last 10 minutes, which indicates a 
        persistent underlying issue, most likely with the network between haproxies and shards.
        Investigate which shards are affected and consider draining one or more regions.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_redispatch_rate_high
  - alert: HAProxy_Shard_Unhealthy
    expr: (min(haproxy_agent_health) by (sv) unless count(haproxy_agent_health unless (haproxy_agent_health offset 5m) > bool 1) by (sv)) < 1
    for: 1m
    labels:
      service: jitsi
      severity: severe
      page: true
      scope: global
    annotations:
      summary: unhealthy shard in ${var.dc}
      description: >-
        The shard {{ $labels.sv }} is being reported as unhealthy by at least
        one HAProxy in ${var.dc}. Check signal-sidecar logs on the shard to
        understand more.  The HealthAnyAlarm email has also likely been
        triggered.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_shard_unhealthy
  - alert: HAProxy_Reconfig_Failed
    expr: max_over_time(jitsi_config_haproxy_reconfig_failed{role="haproxy"}[5m]) > 0
    for: 1m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: haproxy reconfiguration failed on {{ $labels.host }} in ${var.dc}
      description: >-
        consul-template failed to reload haproxy on {{ $labels.host }} in ${var.dc}.
        This usually means the rendered haproxy.cfg failed validation (a template
        bug or bad service metadata in consul), leaving haproxy running on a stale
        config while shards come and go. Check /var/log/consul-template on the host
        for the rejected *.invalid config and run 'haproxy -c -f <file>' against it
        to see the fatal error. If the config passed validation but haproxy did not
        load it, 'journalctl -u haproxy' shows "Loading failure!" and the reason.
        A failed load balancer drain also fires this alert: haproxy-template.log in
        /var/log/consul-template names the step that failed. This alert clears after about 5 minutes, but haproxy stays on the old config
        until a retry succeeds. The next consul change that alters the rendered config
        retries on its own.
        A failure that persists, such as a port already in use, fails on every retry:
        fix the cause first. To retry at once, run this on the host:
        'sudo cp /etc/haproxy/haproxy.cfg /tmp/haproxy.cfg.test && sudo service consul-template reload'.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_reconfig_failed
  - alert: HAProxy_Server_Held_Out
    expr: max by (host, proxy, server, state) (haproxy_server_status{state="MAINT"} or haproxy_server_status{state="DRAIN", proxy!~"release-.*"}) == 1
    for: 1h
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: haproxy server {{ $labels.server }} is in {{ $labels.state }} on {{ $labels.host }} in ${var.dc}
      description: >-
        Server {{ $labels.server }} in backend {{ $labels.proxy }} on {{ $labels.host }}
        has been in {{ $labels.state }} for 1 hour. Haproxy keeps this state across
        reloads and restarts. If nobody set it on purpose, clear it.
        On a release-* backend the shard itself reports this state in its agent reply,
        so a socat command is undone at the next reply: set the shard to ready with the
        reconfigure-shard-states Jenkins job. The server name there is <release>-<shard>
        or <release>-fallback-<shard>: give SHARDS_READY only the <shard> part. On any other backend,
        run: echo "set server {{ $labels.proxy }}/{{ $labels.server }} state ready"
        | sudo socat /run/haproxy/admin.sock stdio
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_server_held_out
  - alert: HAProxy_Tenant_Rate_Limited
    expr: sum by (host) (increase(haproxy_backend_requests_denied_total{proxy="tenant_rate_limited"}[5m])) > 0
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: haproxy {{ $labels.host }} in ${var.dc} is rejecting XMPP connects from a tenant
      description: >-
        haproxy {{ $labels.host }} in ${var.dc} answered {{ $value | printf "%.0f" }}
        XMPP connect attempts with 429 in the last 5 minutes, because a tenant went
        over the per-tenant cap for new connects or the cap for stream resumes. Those
        users see a disconnect and must join again. Find the tenant in Loki with
        {task="haproxy"} |= "rl_hit=1". The line has tenant= and either ws_rate=
        (new connects) or resume_rate= (stream resumes). On the host, gpc0 counts the
        hits in "show table tenant_connect_rates" and "show table tenant_resume_rates"
        on /run/haproxy/admin.sock. If the tenant has a real need for the rate, raise
        haproxy_tenant_connect_rate_10s or haproxy_tenant_resume_rate_10s for the site.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_tenant_rate_limited
  - alert: HAProxy_LB_Bandwidth_High
    expr: oci_lbaas_peak_bandwidth{lb_name=~".*haproxy.*"} > 2400
    for: 2m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: HAProxy OCI LB bandwidth is approaching max capacity in ${var.dc}
      description: >-
        OCI HAProxy load balancer {{ $labels.lb_name }} in ${var.dc} has sustained
        peak bandwidth above 2400 Mbps for 5 minutes (currently {{ $value | printf "%.0f" }} Mbps).
        The provisioned limit is 2500 Mbps. Investigate your traffic sources and consider
        upgrading the LB bandwidth allocation or applying mitigation WAF rules.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_lb
  - alert: HAProxy_LB_Bandwidth_High
    expr: oci_lbaas_peak_bandwidth{lb_name=~".*haproxy.*"} > 500
    for: 5m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: HAProxy OCI LB bandwidth is approaching max capacity in ${var.dc}
      description: >-
        OCI HAProxy load balancer {{ $labels.lb_name }} in ${var.dc} has sustained unusually high
        peak bandwidth above 500 Mbps for 5 minutes (currently {{ $value | printf "%.0f" }} Mbps).
        The provisioned limit is 2500 Mbps. Investigate your traffic sources and consider
        upgrading the LB bandwidth allocation or applying mitigation WAF rules.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_lb
  - alert: HAProxy_LB_Unhealthy_Backends
    expr: oci_lbaas_unhealthy_backend_servers{ lb_name=~".*haproxy.*"} >= 1
    for: 2m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: HAProxy OCI LB has detected unhealthy backends in ${var.dc}
      description: >-
        OCI load balancer {{ $labels.lb_name }} backend set {{ $labels.backend_set }}
        in ${var.dc} has {{ $value | printf "%.0f" }} unhealthy backend(s).
        Check HAProxy health and the signal path between the LB and affected backends.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_lb
  - alert: HAProxy_LB_5xx_Elevated
    expr: oci_lbaas_http_responses5xx{lb_name=~".*haproxy.*"} > 50
    for: 5m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: HAProxy OCI LB 5xx error rate is elevated in ${var.dc}
      description: >-
        OCI load balancer {{ $labels.lb_name }} in ${var.dc} has been returning
        more than 50 5xx errors per minute for the past 5 minutes (currently
        {{ $value | printf "%.0f" }}/min). This may indicate backend failures or an
        inbound traffic spike. Check backend health and upstream traffic patterns.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_lb
  - alert: Shard_HTTP_5xx_Elevated
    expr: >-
      sum by (shard) (label_replace(
      increase(haproxy_server_http_responses_total{code="5xx",proxy=~"release-.*"}[2m]),
      "shard", "$1", "server", "[0-9]+-(?:fallback-)?(.*)")) > 5
    for: 2m
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: shard {{ $labels.shard }} is returning 5xx responses in ${var.dc}
      description: >-
        Shard {{ $labels.shard }} returned {{ $value | printf "%.0f" }} 5xx responses
        in a 2 minute window, sustained for 2 minutes. Most shard 5xx observed so far
        have been vulnerability scanners probing paths that have no backend (Spring
        Boot actuator paths, /tmui/login.jsp, reportdownload.*), which HAProxy cannot
        distinguish from a real fault, so this is SMOKE rather than WARN. Before
        treating it as a shard problem, check the shard's nginx access log for the
        requested paths: junk paths mean a scanner, whereas /http-bind,
        /xmpp-websocket or /conference-request/v1 mean a real client. Note a 504 on
        /http-bind at exactly 90s is nginx proxy_read_timeout on a BOSH long-poll,
        not a fault.
        Note the shard's own region is in its name and is not necessarily the
        datacenter this alert fired in -- release backends route across regions, so
        one unhealthy shard can alert from several datacenters at once.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=shard_http_5xx
  - alert: Shard_XMPP_Connect_Limited
    expr: max by (shard) (max_over_time(nginx_xmpp_connect_limited_total{result="REJECTED"}[5m])) > 0
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: shard {{ $labels.shard }} in ${var.dc} is rejecting new XMPP connections
      description: >-
        nginx on shard {{ $labels.shard }} in ${var.dc} answered XMPP websocket connects
        with 429 in the last 5 minutes, because connects arrived faster than the
        per-shard cap. The counter shows {{ $value | printf "%.0f" }} rejections since
        it started, and it starts again after 1 to 2 minutes with no rejection. Those
        users see a disconnect and must join again. Find the zone and the tenant in Loki
        with {task="nginx-xmpp-connect-limit", job="shard-{{ $labels.shard }}"} |= "REJECTED ".
        zone=xmpp-new-connect means new joins, zone=xmpp-resume means stream resumes.
        Where haproxy enforces its tenant cap and HAProxy_Tenant_Rate_Limited did not
        fire, the load came from many tenants at once, from untenanted rooms (haproxy
        does not count them), from more than one haproxy, or from resumes under the
        haproxy resume cap.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=shard_xmpp_connect_limited
  - alert: Shard_XMPP_Connect_Limited_Dry_Run
    expr: max by (shard) (max_over_time(nginx_xmpp_connect_limited_total{result="REJECTED_DRY_RUN"}[5m])) > 0
    keep_firing_for: 1h
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: shard {{ $labels.shard }} in ${var.dc} would reject XMPP connections if the cap enforced
      description: >-
        nginx on shard {{ $labels.shard }} in ${var.dc} logged XMPP websocket connects
        over the per-shard cap in the last hour. The counter shows
        {{ $value | printf "%.0f" }} hits since it started. The cap is in dry run, so
        nginx let them through. With enforcement on, those users would get a 429 and
        must join again. Check the zone and the tenant in Loki with
        {task="nginx-xmpp-connect-limit", job="shard-{{ $labels.shard }}"} |= "REJECTED_DRY_RUN".
        A dry-run hit on a websocket is logged when the socket closes, so it can
        arrive long after the connect.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=shard_xmpp_connect_limited
  - alert: HAProxy_LB_Backend_Timeouts_Elevated
    expr: oci_lbaas_backend_timeouts{lb_name=~".*haproxy.*"} > 5
    for: 5m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: HAProxy OCI LB backend timeouts are elevated in ${var.dc}
      description: >-
        OCI load balancer {{ $labels.lb_name }} backend set {{ $labels.backend_set }}
        in ${var.dc} has sustained more than 5 backend timeouts per minute
        for 5 minutes (currently {{ $value | printf "%.1f" }}/min). Backends are not
        responding within the timeout window — check backend load and response times.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_lb
  - alert: OCI_Instance_Pool_Undersized
    expr: >-
      max by (pool) (oci_instancepools_instance_pool_size{pool!~".*RecoveryAgent.*"}) >
      (sum by (pool) (oci_instancepools_running_instances{pool!~".*RecoveryAgent.*"}) or
      max by (pool) (oci_instancepools_instance_pool_size{pool!~".*RecoveryAgent.*"}) * 0)
    for: 20m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: OCI instance pool {{ $labels.pool }} is below its configured size in ${var.dc}
      description: >-
        Instance pool {{ $labels.pool }} in ${var.dc} has had fewer running instances
        than its configured size for 20 minutes. A pool whose placement pins a single
        fault domain cannot launch elsewhere, so this is the expected symptom of that
        fault domain being out of capacity for the shape. Check the pool work requests
        for the launch failure, and use scripts/oci_capacity.py list_compute_capacity
        to see which fault domains still have room. RecoveryAgent pools are excluded
        because they are deliberately left STOPPED at size 1, which the OCI metrics
        cannot be distinguished from a pool that failed to launch.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=oci_instance_pool
  - alert: Consul_Servers_Share_Fault_Domain
    expr: sum by (ad, fd) (oci_instancepools_running_instances{pool=~"ConsulInstancePool-.*"}) > 1
    for: 30m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: More than one consul server is in fault domain {{ $labels.fd }} in ${var.dc}
      description: >-
        {{ $value | printf "%.0f" }} consul servers in ${var.dc} are running in
        {{ $labels.ad }} {{ $labels.fd }}. These nodes are also the Nomad servers and
        carry the loki, redis and prometheus volumes, so losing that one fault domain
        costs raft quorum. Re-run scripts/rotate-consul-oracle.sh for this region to
        redistribute them.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=consul_servers
  - alert: Jicofo_ICE_Restarts_High
    expr: >-
      max_over_time((100 * sum by (shard) (increase(jitsi_jicofo_participants_restart_requested_total[10m]) unless sum by (shard) (jitsi_jicofo_participants_current < 20)) /
      sum by (shard) (jitsi_jicofo_participants_current) unless (sum by (shard) (jitsi_jicofo_participants_current) < 20))[2m:]) > 50
    for: 5m
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: shard {{ $labels.shard }} in ${var.dc} has had an unusually high number of ICE restarts
      description: >-
        The jicofo for {{ $labels.shard }} in ${var.dc} has had an unusually
        number of ICE restarts in the last 10 minutes. This is typically due to
        network issues on the client side so is likely not a concern, but should
        be investigated if the situation persists or affects multiple shards.
        There were {{ $value | printf "%.2f" }} restarts per participant on the
        shard in the last 10 minutes.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_ice_restarts_high
  - alert: Jicofo_JVBs_Lost_High
    expr: max_over_time(increase(jitsi_jicofo_bridge_selector_lost_bridges_total[1m])[5m:1m]) > 4
    for: 1m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: shard {{ $labels.shard }} lost more than 4 jvbs in ${var.dc} within 1 minute.
      description: >-
        The jicofo for {{ $labels.shard }} lost {{ $value | printf "%.1f" }} jvbs
        in ${var.dc} within 1 minute, which may mean that some sort of failure
        is occurring.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jvbs_lost_high
  - alert: Jicofo_JVBs_Missing
    expr: min_over_time(min(jitsi_jicofo_bridge_selector_bridge_count) by (shard)[5m:1m]) and on(shard) (count_over_time(jitsi_jicofo_bridge_selector_bridge_count[10m:1m]) >= 10) < 1
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: no jvbs are available in ${var.dc}
      description: >-
        According to {{ $labels.shard }}, no jvbs are available in ${var.dc}.
        This means that no jvb instances are available to host meetings.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jvbs_missing
  - alert: Jicofo_JVB_Not_Operational
    expr: >-
      max by (release_number) (
        jitsi_jicofo_bridge_selector_bridge_count{role="core"}
          - jitsi_jicofo_bridge_selector_bridge_count_operational{role="core"}
      ) > 0
    for: 5m
    labels:
      service: jitsi
      severity: warn
      scope: global
    annotations:
      summary: a jvb of release {{ $labels.release_number }} has failed jicofo health checks for 5 minutes, seen from ${var.dc}
      description: >-
        The shards of release {{ $labels.release_number }} in ${var.dc} have
        had {{ $value | printf "%.0f" }} jvb(s) in their brewery that fail
        health checks for 5 minutes. A jvb that stays registered but does not
        answer is usually frozen or cut off. Every shard of the release sees
        the same jvb, so this fires in every region at once, and the jvb may
        be in another region. No new conferences are placed on it. To find it,
        look for Telegraf_Metrics_Empty on a jvb node: that alert covers every
        kind of host, and a jvb node it reports while this alert fires is very
        likely the one. It only helps when the jvb is in this region and its
        VM is still up.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jvb_not_operational
  - alert: Jicofo_JVB_Version_Mismatch
    expr: jitsi_jicofo_bridge_selector_bridge_version_count > 1
    for: 2h
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: shard {{ $labels.shard }} in ${var.dc} has bridges with different version-release strings
      description: >-
        The jicofo for {{ $labels.shard }} has bridges with different
        version-release strings in ${var.dc}. This may happen during a JVB pool
        upgrade; if this is not the case then cross-regional octo is likely
        broken, which will result in degraded service.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jvb_version_mismatch
  - alert: Jicofo_Participants_High
    expr: jitsi_jicofo_participants_current > %{ if var.production_alerts }5000%{ else }6000%{ endif }
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: false
    annotations:
      summary: shard {{ $labels.shard }} in ${var.dc} has had a high number of participants for 5 minutes
      description: >-
        The shard {{ $labels.shard }} in ${var.dc} has had more than %{ if var.production_alerts }5000%{ else }6000%{ endif }
        participants over the last 5 minutes. This indicates that the shard may
        be overloaded and new shards should be launched. If other shards in the
        same region have a much lower number of participants, it may indicate
        that there is an issue with the ingress haproxy. If other shards have a
        similar number of participants it means that the region may need more
        shards to be launched.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_participants_high
  - alert: Baron_HAProxy_Split_Brain
    expr: baron_haproxy_split_brains > 2
    for: 3m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: split brain - stick tables entries are inconsistent for multiple conferences
      description: >-
        Baron has detected that HAProxy stick table entries for multiple conferences have been
        inconsistent for more than 3 minutes. This appears to be an on going split brain condition
        and should be immediately investigated. The ingress is routing users to different shards for
        the same conference. Most recently this was affecting {{ $value }} conferences.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=baron
  - alert: Baron_Shard_Split_Brain
    expr: baron_shard_split_brains > 2
    for: 3m
    labels:
      service: jitsi
      severity: severe
      page: false
    annotations:
      summary: split brain - multiple shards are hosting the same conference
      description: >-
        Baron has detected that multiple shards are hosting the same conference. This may mean that
        users are experiencing a split brain condition. Even if the HAProxy stick table has
        converged, live websockets may be keeping users from reconnecting to the correct shard.
        This condition may also occurr if a conference is leaked or stale in prosody and has been
        recreated on a different shard.  Most recently, this was affecting {{ $value }} conferences.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=baron
  - alert: Baron_HAProxy_Ambiguous_Keys
    expr: baron_haproxy_ambiguous_keys > 4
    for: 5m
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: stick table keys forward to ambiguous conferences
      description: >-
        Baron has detected that some stick table keys are truncated such that they lead to multiple
        conferences with the same prefix. This is not necessarily a major issue - if this is only happening
        to a couple conferences they will land on the same shard and prosody will be able to distinguish
        between them without a problem. But if this is happening to a lot of conferences, it may lead to
        poor load balancing between shards. Most recently, this was affecting {{ $value }} conferences.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=baron
  - alert: Baron_HAProxy_Missing_Conference
    expr: baron_shard_missing_from_haproxy > 10
    for: 5m
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: conferences are missing from HAProxy stick tables
      description: >-
        Baron has detected that there are conferences on shards that do not appear on HAProxy stick tables.
        This probably indicates that there is an issue with prosody not properly terminating conferences but
        could also mean that there's some sort of stick table failure. Most recently, this was
        affecting {{ $value }} conferences.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=baron
  - alert: Baron_HAProxy_Shard_Mismatches
    expr: baron_shard_haproxy_mismatches > 1
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: false
    annotations:
      summary: stick table entries are mismatched with actual shard placements
      description: >-
        Baron has detected that there are mismatches between HAProxy stick table entries and which conferences
        that the shards are actually on. This may happen briefly as a conference comes up and the stick table
        converges but if it persists it indicates a serious issue that should be investigated. Most
        recently, this was affecting {{ $value }} conferences.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=baron
  %{ if var.environment_type == "prod" }- alert: JVB_CPU_High
    expr: 100 - cpu_usage_idle{role="JVB"} > %{ if var.production_alerts }90%{ else }95%{ endif }
    for: %{ if var.production_alerts }10m%{ else }15m%{ endif }
    labels:
      service: jitsi
      severity: severe
      page: true
      scope: global
    annotations:
      summary: a JVB in ${var.dc} has had extremely high CPU usage for %{ if var.production_alerts }10%{ else }15%{ endif } minutes
      description: >-
        A JVB in ${var.dc} has had a CPU running at over %{ if var.production_alerts }90%{ else }95%{ endif }%
        in the last %{ if var.production_alerts }10%{ else }15%{ endif } minutes.
        It was most recently at {{ $value | printf "%.2f" }}%.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jvb_cpu_high%{ endif }
  - alert: JVB_RTP_Delay_Host_High
    expr: >-
      100 * (1 - sum(idelta(jitsi_jvb_rtp_transit_time_bucket{le="50"}[10m:1m]) unless ignoring(le) (jitsi_jvb_rtp_transit_time_count < 200000)) by (host) /
      sum(idelta(jitsi_jvb_rtp_transit_time_count[10m:1m]) unless (jitsi_jvb_rtp_transit_time_count < 200000)) by (host) > 0) > 15
    for: 10m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: a JVB in ${var.dc} has too much RTP delayed > 50ms
      description: >-
        A JVB in ${var.dc} has had too many packets with a RTP delay > 50ms and
        should be investigated.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jvb_rtp_delay
  - alert: JVB_RTP_Delay_Group_High
    expr: >-
      100 * (1 - sum(idelta(jitsi_jvb_rtp_transit_time_bucket{le="50"}[10m:1m]) unless ignoring(le) (jitsi_jvb_rtp_transit_time_count < 200000)) by (shard) /
      sum(idelta(jitsi_jvb_rtp_transit_time_count[10m:1m]) unless (jitsi_jvb_rtp_transit_time_count < 200000)) by (shard) > 0) > 40
    for: 10m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: high jvb packets delayed over 50ms for {{ $labels.shard }} in ${var.dc}
      description: >-
        The JVB autoscaling group {{ $labels.shard }} in ${var.dc} has had more
        than 40% of packets with a delay > 50ms for the past 10 minutes, and
        should be investigated.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jvb_rtp_delay
  - alert: JVB_XMPP_Disconnects_High
    expr: count(increase(jitsi_jvb_xmpp_disconnects_total[5m]) > 0) > 1
    for: 1m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: more than one JVB in ${var.dc} has had XMPP disconnects in the past minute
      description: >-
        More than one JVB in ${var.dc} has had XMPP disconnects in the past
        minute. This should be investigated because it may mean that users are
        having a bad experience with video.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jvb_xmpp_disconnects
  - alert: Shard_CPU_High
    expr: 100 - cpu_usage_idle{role="core"} > 90
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: a shard in ${var.dc} has had CPU usage > 90% for 5 minutes
      description: >-
        A shard in ${var.dc} has had a CPU running at over 90% in the last 5
        minutes. It was most recently at {{ $value | printf "%.2f" }}%.
        Utilization should ideally stay below 60%. Log in to the shard and
        determine what process is using the most CPU. If nothing seems out of
        the ordinary, the region may be overloaded. Launch new shards if the
        number of participants on each shard is over 4000 users.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=shard_cpu_high
  - alert: HAProxy_CPU_High
    expr: 100 - cpu_usage_idle{role="haproxy"} > 90
    for: 2m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: a haproxy in ${var.dc} has had CPU usage > 90% for 2 minutes
      description: >-
        A haproxy in ${var.dc} has had a CPU running at over 90% for the last 2
        minutes. It was most recently at {{ $value | printf "%.2f" }}%. This
        should be immediately investigated because it may mean that traffic is
        being dropped in the ingress.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=haproxy_cpu_high
%{ if var.autoscaler_alerts }
  - alert: Autoscaler_Down
    expr: absent(autoscaling_groups_managed)
    for: 5m
    labels:
      service: jitsi
      severity: severe
    annotations:
      summary: the autoscaler is down in ${var.dc}
      description: >-
        The autoscaler is not emitting metrics in ${var.dc}. This means that
        the autoscaler may be not scaling JVBs.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=autoscaler_down%{ endif }
%{ if var.core_extended_services }
- name: core_extended_service_alerts
  rules:
  - alert: Coturn_UDP_Errors_High
    # Both names are the same /proc/net/snmp counter: telegraf 1.37 stopped
    # collecting protocol stats in inputs.net, so it comes from inputs.nstat as
    # nstat_UdpRcvbufErrors from telegraf 1.40 on. Regions upgrade one at a time,
    # so match both; drop net_udp_rcvbuferrors from the match once
    # count(net_udp_rcvbuferrors{pool_type="coturn"}) returns nothing.
    expr: sum(increase({__name__=~"net_udp_rcvbuferrors|nstat_UdpRcvbufErrors", pool_type="coturn"}[2m])) > 2000
    for: 2m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: coturn UDP errors are high in ${var.dc}
      description: >-
        There has been a spike of Coturn UDP errors in ${var.dc}. This could indicate that they are overloaded or that there are network issues.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=coturn_udp_errors_high
  - alert: Coturn_Task_Missing
    expr: |-
      count by (host) (mem_total{pool_type="coturn"})
        unless on (host)
      count by (host) (nomad_client_allocs_cpu_allocated{pool_type="coturn", task="coturn"})
    for: 10m
    labels:
      service: jitsi
      severity: severe
    annotations:
      summary: coturn is not running on {{ $labels.host }} in ${var.dc}
      description: >-
        The node {{ $labels.host }} has pool_type=coturn but has no coturn task
        allocation. The coturn system job may have failed to place or crash-looped
        past its restart attempts, leaving this node with zero TURN relay capacity.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=coturn_task_missing
  - alert: Jibris_Available_None
    expr: sum(jibri_available{role="java-jibri"}) == 0
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: no jibris are available in ${var.dc}
      description: >-
        No jibris were emitting metrics that they are currently available in ${var.dc} over the past
        5 minutes. This means that no jibri instances were available to record or stream meetings.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jibris_available_none
  - alert: Jicofo_Jibris_Available_None
    # A new shard's jicofo reports 0 jibris for about a minute before the jibris
    # join its brewery, so skip shards with under 10m of samples, as
    # Jicofo_Jibris_Missing does.
    expr: |-
      max_over_time(count(
        jitsi_jicofo_jibri_instances_available{role="core"} == 0
          and on (shard) (count_over_time(jitsi_jicofo_jibri_instances_available{role="core"}[10m:1m]) >= 10)
      )[1m:]) > 0
    for: 1m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: jibris are not available to some jicofos in ${var.dc}
      description: >-
        There are have been no jibris available to {{ $value }} jicofos in ${var.dc} over the past
        minute. This means that no jibri instances were available to record or stream meetings.
        If this only impacted a single jicofo there may be a problem with the shard. If several
        jicofos are reporting this, then there may be a problem with our jibri capacity and the
        group should be scaled up.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jibris_available_none
  - alert: Jicofo_Jibris_Missing
    expr: max by (shard) (jitsi_jicofo_jibri_instances{role="core"}) < 1 and on (shard) (count_over_time(jitsi_jicofo_jibri_instances{role="core"}[10m:1m]) >= 10)
    for: 5m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: jicofo is missing jibris in ${var.dc}
      description: >-
        The jicofo on shard {{ $labels.shard }} sees no jibris as available in
        ${var.dc}. This means that it will not be able to record or stream
        meetings on this shard.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jibris_missing
  - alert: Jicofo_Jibri_Recording_Failures
    expr: sum by (shard) (increase(jitsi_jicofo_jibri_recording_failures_total{role="core"}[30m])) >= 5
    for: 5m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: jibri recordings are failing on shard {{ $labels.shard }} in ${var.dc}
      description: >-
        Jicofo on shard {{ $labels.shard }} in ${var.dc} has counted {{ $value | printf "%.0f" }}
        failed jibri recording starts in the last 30 minutes. Healthy shards fail at most one
        recording start per 30 minutes, so this is a problem on the shard rather than jibri
        capacity, and the jibri availability alerts will not catch it: jicofo can still count
        jibris as available while every recording start fails. Check the jicofo log on the shard
        for jibri session errors. A jicofo restart has cleared this before. If this is the only
        shard affected, drain it so new recordings land on other shards.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jibri_recording_failures
  - alert: Jicofo_Jibri_Recording_Failures
    expr: sum by (shard) (increase(jitsi_jicofo_jibri_recording_failures_total{role="core"}[30m])) >= 10
    for: 5m
    keep_firing_for: 30m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: jibri recordings are failing continuously on shard {{ $labels.shard }} in ${var.dc}
      description: >-
        Jicofo on shard {{ $labels.shard }} in ${var.dc} has counted {{ $value | printf "%.0f" }}
        failed jibri recording starts in the last 30 minutes. Healthy shards fail at most one
        recording start per 30 minutes, so recording is effectively broken on this shard even
        though jicofo may still count its jibris as available. Restart jicofo on the shard and
        confirm the failure count stops rising; if it does not, drain the shard and investigate
        the jicofo and jibri logs. Failures only accrue when users try to record, so the alert
        is held for 30 minutes after the last burst rather than resolving between attempts.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_jibri_recording_failures
  - alert: Jicofo_Severe_Log_Rate
    expr: sum by (shard) (increase(jicofo_log_lines_total{level="SEVERE", role="core"}[10m])) >= 10 
    for: 5m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: jicofo on shard {{ $labels.shard }} in ${var.dc} is logging SEVERE continuously
      description: >-
        Jicofo on shard {{ $labels.shard }} in ${var.dc} has written {{ $value | printf "%.0f" }}
        SEVERE log lines in the last 10 minutes and has kept that rate up for 5 minutes. A 
        sustained stream of SEVERE usually means a component inside jicofo is stuck, for example,
        a MUC it can no longer use, and it fires long before users notice. Read the jicofo log
        on the shard in Loki to see which message is repeating. A jicofo restart may clear this
        condition but be aware that it would impact active conferences. Replacing then draining
        the shard is the safer remediation.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_severe_log_rate
  - alert: Jicofo_Severe_Log_Rate
    expr: sum by (shard) (increase(jicofo_log_lines_total{level="SEVERE", role="core"}[10m])) >= 100
    for: 10m
    labels:
      service: jitsi
      severity: severe
      page: false
    annotations:
      summary: jicofo on shard {{ $labels.shard }} in ${var.dc} is logging SEVERE continuously
      description: >-
        Jicofo on shard {{ $labels.shard }} in ${var.dc} has written {{ $value | printf "%.0f" }}
        SEVERE log lines in the last 10 minutes and has kept that rate up for 10 minutes. A
        sustained stream of SEVERE usually means a component inside jicofo is stuck, for example,
        a MUC it can no longer use, and it fires long before users notice. Read the jicofo log
        on the shard in Loki to see which message is repeating. A jicofo restart may clear this
        condition but be aware that it would impact active conferences. Replacing then draining
        the shard is the safer remediation.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_severe_log_rate
  - alert: Jicofo_SIP-Jigasi_Missing
    expr: max by (shard) (jitsi_jicofo_jigasi_sip_count{role="core"}) < 1 and on (shard) (count_over_time(jitsi_jicofo_jigasi_sip_count{role="core"}[10m:1m]) >= 10)
    for: 5m
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: jicofo is missing SIP jigasis in ${var.dc}
      description: >-
        The jicofo on shard {{ $labels.shard }} has not seen any SIP jigasis
        in ${var.dc} for 5 minutes. This may mean that a redeployment of SIP
        jigasis will be needed if the issue persists. This can be accomplished
        by triggering a jigasi release and overriding the git branch to match
        that of the running nodes.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_sip-jigasi_missing
  - alert: Jicofo_SIP-Jigasi_Missing
    expr: max by (shard) (jitsi_jicofo_jigasi_sip_count{role="core"}) < 1 and on (shard) (count_over_time(jitsi_jicofo_jigasi_sip_count{role="core"}[10m:1m]) >= 10)
    for: 20m
    labels:
      service: jitsi
      severity: severe
      page: true
    annotations:
      summary: jicofo is missing SIP jigasis in ${var.dc}
      description: >-
        The jicofo on shard {{ $labels.shard }} has not seen any SIP jigasis
        in ${var.dc} for over 20m. To redeploy, trigger a jigasi release and
        override the git branch to match the running nodes.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jicofo_sip-jigasi_missing
  - alert: Jigasi_Dropped_Media
    expr: max_over_time(increase(jitsi_jigasi_total_calls_with_dropped_media[5m:1m])[5m:1m]) > 1
    for: 2m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: a jigasi in ${var.dc} has dropped media
      description: >-
        A jigasi in ${var.dc} dropped media for 10+ seconds during calls. A new
        jigasi release may be required to resolve the problem.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=jigasi_dropped_media
  - alert: Skynet_Queue_Depth_High
    expr: max(Skynet_Summaries_summary_queue_size) > 100
    for: 5m
    labels:
      service: jitsi
      severity: smoke
    annotations:
      summary: skynet queue depth is high in ${var.dc}
      description: >-
        The Skynet queue depth is over 100, which means it may have gotten
        behind in ${var.dc}. If all existing nodes are operating as expected and
        the queue continues to grow, it may be neccessary to scale up the
        instance pool manually. The queue depth was most recently
        at {{ $value | printf "%.2f" }}.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=skynet_queue
  - alert: Skynet_Queue_Depth_High
    expr: max(Skynet_Summaries_summary_queue_size) > 500
    for: 5m
    labels:
      service: jitsi
      severity: warn
    annotations:
      summary: skynet queue size is high in ${var.dc}
      description: >-
        The Skynet queue depth is over 500, which means it may have gotten
        dangerously behind in ${var.dc}. If all existing nodes are operating as
        expected, it may be neccessary to scale up the instance pool manually.
        The queue depth was most recently at {{ $value | printf "%.2f" }}.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=skynet_queue
  - alert: Skynet_Queue_Depth_High
    expr: max(Skynet_Summaries_summary_queue_size) > 1000
    for: 10m
    labels:
      service: jitsi
      severity: severe 
      page: false
    annotations:
      summary: skynet queue size is dangerously high in ${var.dc}
      description: >-
        The Skynet queue size is over 1000 on a host in ${var.dc}, which means that
        transcription and summarization jobs are extremely backed up and the user
        experience may be poor. Immediately scale up the instance pool and check the
        affected host to see if it is stuck for some reason. The queue size was
        most recently at {{ $value | printf "%.2f" }}.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=skynet_queue
%{ endif }%{ endif }
- name: vector_alerts
  rules:
  # Vector metrics arrive through telegraf, not a scrape of vector itself:
  # the nomad telegraf job pulls the vector-metrics consul service on its own
  # node, the VM telegraf pulls localhost:9598, and both apply the same
  # namepass keep-list at the source. So there is no up{job="vector"}; a
  # vector that is down is a telegraf target that is up but reports no
  # vector_uptime_seconds. registered_by is "nomad" for the system job and
  # unset for the VM fleet, same as every other telegraf-scraped metric.
  - alert: Vector_Down
    expr: >-
      up{job="telegraf", registered_by="nomad"} == 1
        unless on (node) vector_uptime_seconds
    for: 15m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: vector on nomad node {{ $labels.node }} in ${var.dc} is not reporting
      description: >-
        Telegraf on {{ $labels.node }} in ${var.dc} is scrapeable but has
        reported no vector metrics for 15m. Vector runs as a system job on
        every nomad node, so either its allocation is down, which means the
        docker and syslog logs of every task on that node have stopped
        reaching Loki, or its vector-metrics consul service is missing and
        telegraf cannot find the port. Check the vector allocation on the node
        before assuming the job is fine.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_down
  # VM hosts are anchored on a telegraf metric that carries the role tag, so
  # this only considers host types that actually run vector; a coturn or
  # jenkins host reporting no vector metrics is correct, not an outage.
  # mem_used, not mem_used_percent: both telegraf configs pass an explicit
  # field list to [[inputs.mem]] that stops at "used" -- fieldpass in
  # infra-configuration roles/wavefront telegraf.conf.wfcopy.j2 and
  # fieldinclude in nomad/telegraf.hcl -- so used_percent is emitted by no
  # telegraf in the fleet and this alert matched nothing at all until the
  # 2026-09-18 swap. Anything from [[inputs.mem]] or [[inputs.system]] works;
  # if you move it, confirm the field survives both field lists first.
  - alert: Vector_Down
    expr: >-
      max by (node, role) (mem_used{job="telegraf", registered_by="",
        role=~"JVB|core|haproxy|standalone|java-jibri|sip-jibri|jigasi|jigasi-transcriber"})
        unless on (node) vector_uptime_seconds
    for: 30m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: vector on {{ $labels.role }} host {{ $labels.node }} in ${var.dc} is not reporting
      description: >-
        Telegraf on {{ $labels.node }} ({{ $labels.role }}) in ${var.dc} is
        scrapeable but has reported no vector metrics for 30m. Either the
        vector systemd unit is down, so that host's jitsi logs are not
        reaching Loki, or telegraf has no vector input on that host. If this
        fires for a whole class of hosts right after a release, the image most
        likely predates the telegraf vector input and this is "not yet
        deployed", not an outage.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_down
  # buffer_type is the label that proves the sink actually got the disk buffer
  # it was configured with (JIT-16464). A memory buffer here means the disk
  # config silently fell back, and its fill level is uninteresting because it
  # blocks the source long before it becomes visible. Metric names are the
  # 0.58 ones (vector_buffer_size_bytes / vector_buffer_max_size_bytes); 0.42
  # called them byte_size / max_byte_size and never emitted the fill gauge
  # for disk buffers until events flowed.
  - alert: Vector_Buffer_Filling
    expr: >-
      vector_buffer_size_bytes{buffer_type="disk"}
        / vector_buffer_max_size_bytes{buffer_type="disk"} > 0.5
    for: 15m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: vector disk buffer for {{ $labels.component_id }} on {{ $labels.node }} in ${var.dc} is {{ $value | humanizePercentage }} full
      description: >-
        The disk buffer in front of the {{ $labels.component_id }} sink on
        {{ $labels.node }} in ${var.dc} has been more than half full for 15m.
        Vector is reading logs faster than Loki is accepting them. Check the
        Loki (or Alloy) endpoint that sink writes to; when the buffer fills
        completely vector stops reading its sources rather than dropping
        events, and the backlog then shows up as a gap in Loki.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_buffer_filling
  - alert: Vector_Buffer_Filling
    expr: >-
      vector_buffer_size_bytes{buffer_type="disk"}
        / vector_buffer_max_size_bytes{buffer_type="disk"} > 0.9
    for: 5m
    labels:
      service: infra
      severity: severe
    annotations:
      summary: vector disk buffer for {{ $labels.component_id }} on {{ $labels.node }} in ${var.dc} is nearly full
      description: >-
        The disk buffer in front of the {{ $labels.component_id }} sink on
        {{ $labels.node }} in ${var.dc} is over 90% full. Once it fills, vector
        blocks its sources and logs from that node stop flowing until the sink
        drains. Loki is almost certainly not accepting writes from this node.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_buffer_filling
  # Counters here are lazily registered (0.42 never emitted
  # vector_component_errors_total even with every docker_logs source failing;
  # 0.58 registers it at startup for some components but not all): the series
  # may not exist until the first event is discarded, and a series that appears once and then stays
  # flat produces increase() == 0 forever. The second clause catches that
  # first appearance (present now, absent 15m ago) so the very first burst
  # still fires.
  # intentional="true" is excluded because those are drops the config asks
  # for: filters such as logs_drop_noise, and remaps that abort with
  # drop_on_abort, such as jibri_components_to_structure dropping chromedriver
  # DevTools lines (~2M per 7d in prod on 2026-10-30, flapping per jibri).
  # Only intentional="false" is a lost event that vector was asked to deliver.
  - alert: Vector_Events_Discarded
    expr: >-
      (sum by (node, registered_by, component_id, component_type)
        (increase(vector_component_discarded_events_total{intentional!="true"}[15m])) > 0)
      or
      (sum by (node, registered_by, component_id, component_type)
        (vector_component_discarded_events_total{intentional!="true"}) > 0
       unless sum by (node, registered_by, component_id, component_type)
        (vector_component_discarded_events_total{intentional!="true"} offset 15m))
    for: 5m
    labels:
      service: infra
      severity: warn
    annotations:
      summary: vector {{ $labels.component_id }} on {{ $labels.node }} in ${var.dc} is discarding events
      description: >-
        The {{ $labels.component_type }} component {{ $labels.component_id }}
        of vector on {{ $labels.node }} in ${var.dc} has discarded events in the
        last 15m ({{ $value | printf "%.0f" }} of them). For a loki sink this is
        Loki rejecting the batch (a 4xx such as an out-of-order or too-old
        entry, or a label limit); for a transform it is events failing the
        remap. Those log lines are gone, not delayed.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_events_discarded
  - alert: Vector_Component_Errors
    expr: >-
      (sum by (node, registered_by, component_id, component_type, error_type)
        (increase(vector_component_errors_total[15m])) > 0)
      or
      (sum by (node, registered_by, component_id, component_type, error_type)
        (vector_component_errors_total) > 0
       unless sum by (node, registered_by, component_id, component_type, error_type)
        (vector_component_errors_total offset 15m))
    for: 15m
    labels:
      service: infra
      severity: smoke
    annotations:
      summary: vector {{ $labels.component_id }} on {{ $labels.node }} in ${var.dc} is reporting {{ $labels.error_type }} errors
      description: >-
        The {{ $labels.component_type }} component {{ $labels.component_id }}
        of vector on {{ $labels.node }} in ${var.dc} has counted
        {{ $labels.error_type }} errors for 15m. A loki sink here usually means
        the endpoint is unreachable and the sink is retrying out of its buffer;
        a source usually means a file or socket it cannot read.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_component_errors
  # Version skew is evaluated per population on purpose: the nomad job pins
  # its image while the VM fleet takes whatever the base image installed from
  # apt. They match right after a pin bump (both 0.58.0 as of 2026-09-17) and
  # drift apart as apt moves on, so comparing across them would always fire.
  # Within the nomad population skew after a release is the max_parallel=1
  # wedge (one node updated, the rest left behind); within the VM fleet it
  # only resolves as the autoscaler replaces instances built from the old
  # image, which takes days for long-lived hosts.
  - alert: Vector_Version_Skew
    expr: count by (registered_by) (count by (registered_by, version) (vector_build_info{registered_by="nomad"})) > 1
    for: 2h
    labels:
      service: infra
      severity: warn
    annotations:
      summary: nomad vector allocations in ${var.dc} are running mixed versions
      description: >-
        The vector system job in ${var.dc} has been reporting more than one
        vector version for 2h. A system job update should replace every
        allocation on the registering evaluation; if it did not, the rollout
        wedged and some nodes are still shipping logs with the old config as
        well as the old binary. Check `nomad job status` for the vector job
        and compare allocation versions.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_version_skew
  - alert: Vector_Version_Skew
    expr: count by (registered_by) (count by (registered_by, version) (vector_build_info{registered_by=""})) > 1
    for: 3d
    labels:
      service: infra
      severity: smoke
    annotations:
      summary: VM vector fleet in ${var.dc} has run mixed versions for 3 days
      description: >-
        The VM vector population in ${var.dc} has reported more than one vector
        version for 3 days. Some hosts are still running an image whose vector
        predates the current base image. This is expected for a while after a
        base image release; it is worth a look if it persists, since the old
        hosts are also on the old vector config.
      dashboard_url: ${var.grafana_url}
      alert_url: https://${var.prometheus_hostname}/alerts?search=vector_version_skew
${var.custom_alerts}
EOH
    }

      resources {
        cpu    = 1000
        memory = "%{ if var.environment_type == "prod" }6144%{ else }2048%{ endif }"
      }

      shutdown_delay = "10s"
      service {
        name = "prometheus"
        tags = ["int-urlprefix-${var.prometheus_hostname}/"]
        port = "prometheus_ui"

        check {
          name     = "prometheus_ui port alive"
          type     = "http"
          path     = "/-/healthy"
          interval = "10s"
          timeout  = "2s"
        }
      }
    }
  }
}
