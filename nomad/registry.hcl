variable "dc" {
  type = string
}

variable "oracle_region" {
    type = string
}

variable "oracle_s3_namespace" {
    type = string
}

variable "registry_hostname" {
    type = string
}

variable "registry_mode" {
    type = string
    default = "dhmirror"
}

variable "registry_redis_db" {
    type = string
    default = "3"
}

job "[JOB_NAME]" {
  datacenters = ["${var.dc}"]

  type = "service"

   constraint {
     attribute = "${attr.kernel.name}"
     value     = "linux"
   }

  group "docker-registry" {
    count = 1

    constraint {
      attribute  = "${meta.pool_type}"
      operator     = "set_contains_any"
      value    = "consul,general"
    }

    affinity {
      attribute  = "${meta.pool_type}"
      value     = "consul"
      weight    = -100
    }

    affinity {
      attribute  = "${meta.pool_type}"
      value     = "general"
      weight    = 100
    }

    restart {
      attempts = 3
      delay    = "30s"
      interval = "10m"
      mode     = "delay"
    }

    network {
      mode = var.registry_mode == "registry" ? "bridge" : "host"
      port "http" {
        to = var.registry_mode == "registry" ? 8080 : 5000
      }
      port "debug" {
        to = 5001
      }
    }

    # only need this in the case of dhmirror but it's easier to just always have it
    ephemeral_disk {
      migrate = true
      size    = 20000
      sticky  = true
    }

    task "docker-registry" {
      shutdown_delay = "10s"
      service {
        name = "docker-${var.registry_mode}"
        tags = ["int-urlprefix-${var.registry_hostname}/","ip-${attr.unique.network.ip-address}"]
        port = "http"
        meta {
          metrics_port = "${NOMAD_HOST_PORT_debug}"
          metrics_path = "/metrics"
        }
        check {
          check_restart {
            limit = 3
            grace = "90s"
            ignore_warnings = false
          }

          name     = "health"
          type     = "http"
          port     = "debug"
          path     = "/metrics"
          interval = "10s"
          timeout  = "2s"
        }
        dynamic "check" {
          for_each = var.registry_mode == "registry" ? [1] : []
          content {
            name     = "proxy"
            type     = "http"
            port     = "http"
            path     = "/v2/"
            interval = "10s"
            timeout  = "2s"
          }
        }
      }

      vault {
        change_mode = "noop"
        
      }

      driver = "docker"

      config {
        image = "registry:latest"
        ports = ["http","debug"]
      }

      env {
        REGISTRY_LOG_LEVEL="info"
        REGISTRY_HTTP_HOST="https://${var.registry_hostname}"
        # in registry mode only the proxy may reach the registry, or a client could skip the login
        REGISTRY_HTTP_ADDR = var.registry_mode == "registry" ? "127.0.0.1:5000" : ":5000"
        REGISTRY_HTTP_SECRET = "registrysecret"
        REGISTRY_HTTP_DEBUG_ADDR = ":5001"
        REGISTRY_HTTP_DEBUG_PROMETHEUS_ENABLED = "true"
        REGISTRY_HTTP_DEBUG_PROMETHEUS_PATH = "/metrics"
        OTEL_TRACES_EXPORTER="none"
        OTEL_SDK_DISABLED="true"
        REGISTRY_OTEL_ENABLED="false"
      }

      template {
        data = <<EOF
{{- if eq "${var.registry_mode}" "registry" }}
REGISTRY_STORAGE="s3"
REGISTRY_STORAGE_S3_BUCKET="ops-repo"
REGISTRY_STORAGE_S3_ROOTDIRECTORY="/registry"
REGISTRY_STORAGE_S3_REGION="${var.oracle_region}"
REGISTRY_STORAGE_S3_REGIONENDPOINT="https://${var.oracle_s3_namespace}.compat.objectstorage.${var.oracle_region}.oraclecloud.com"
REGISTRY_STORAGE_S3_FORCEPATHSTYLE="true"
REGISTRY_STORAGE_S3_SECURE="true"
REGISTRY_STORAGE_DELETE_ENABLED="true"
{{ with secret "secret/default/docker-registry/s3" -}}
AWS_ACCESS_KEY_ID="{{ .Data.data.access_key }}"
AWS_SECRET_ACCESS_KEY="{{ .Data.data.secret_key }}"
{{ end -}}
{{ end -}}

{{- if eq "${var.registry_mode}" "dhmirror" }}
REGISTRY_STORAGE="filesystem"
REGISTRY_STORAGE_FILESYSTEM_ROOTDIRECTORY="/local/registry"
REGISTRY_PROXY_REMOTEURL="https://registry-1.docker.io"
{{ with secret "secret/default/docker-registry/dockerhub" -}}
REGISTRY_PROXY_USERNAME="{{ .Data.data.username }}"
REGISTRY_PROXY_PASSWORD="{{ .Data.data.password }}"
{{ end -}}
{{ end -}}
        EOF
        destination = "secrets/env"
        env = true
      }

      template {
        data = <<EOF
{{ range $index, $item := service "master.resec-redis" -}}
    {{ scratch.SetX "redis" $item  -}}
{{ end -}}
{{ with scratch.Get "redis" -}}
REGISTRY_REDIS_ADDR="{{ .Address }}:{{ .Port }}"
REGISTRY_REDIS_DB="${var.registry_redis_db}"
{{ end -}}

        EOF
        destination = "local/registry.env"
        env = true
      }

      # The proxy cannot read this itself: the tasks of a job share one Vault identity, so two tasks
      # that use Vault take away each other's access.
      dynamic "template" {
        for_each = var.registry_mode == "registry" ? [1] : []
        content {
          destination = "${NOMAD_ALLOC_DIR}/htpasswd"
          perms       = "644"
          change_mode = "noop"
          data        = <<EOF
{{ with secret "secret/default/docker-registry/push-login" }}{{ .Data.data.htpasswd }}{{ end }}
EOF
        }
      }

      // eventually decide if this is going to be a volume mount or a bucket
      // volume_mount {
      //   volume      = "registry"
      //   destination = "/registry/data"
      //   read_only   = false
      // }

      resources {
        cpu    = 512
        memory = 4096
      }

    }

    # The htpasswd login of the registry also applies to pulls, so the proxy asks for one on writes only.
    dynamic "task" {
      for_each = var.registry_mode == "registry" ? [1] : []
      labels   = ["registry-proxy"]

      content {
        driver         = "docker"
        shutdown_delay = "10s"

        config {
          image   = "nginx:1.30.9-alpine"
          ports   = ["http"]
          volumes = ["local/nginx.conf:/etc/nginx/nginx.conf"]
        }

        template {
          destination = "local/nginx.conf"
          data        = <<EOF
user nginx;
events {}
http {
  access_log /dev/stdout combined;
  error_log /dev/stderr;
  client_max_body_size 0;
  server {
    listen 8080;
    location / {
      limit_except GET {
        auth_basic "Registry";
        auth_basic_user_file /alloc/htpasswd;
      }
      proxy_pass http://127.0.0.1:5000;
      proxy_http_version 1.1;
      proxy_request_buffering off;
      proxy_buffering off;
      proxy_read_timeout 900s;
      proxy_set_header Host $http_host;
      proxy_set_header Authorization "";
    }
  }
}
EOF
        }

        resources {
          cpu    = 256
          memory = 128
        }
      }
    }
  }
}
