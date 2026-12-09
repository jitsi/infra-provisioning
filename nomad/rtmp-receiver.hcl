// Publish-only RTMPS receiver (mediamtx) that the live-streaming test of validate-shards streams
// to from the Jibris of the tested environments, in place of a YouTube stream key. It accepts a
// stream and drops it: nothing can read, play back or record what is published.
//
// Locked down in two layers:
// - the NSG from terraform/rtmp-receiver opens the port only to the Jibris' NAT gateway addresses;
// - mediamtx itself has one user per environment, which may only publish, only under
//   "<environment>/", and only from that environment's NAT gateway addresses. Every other
//   protocol and listener (RTSP, HLS, WebRTC, SRT, MoQ, playback, API, metrics, pprof) is off,
//   and plain RTMP is off: the password travels in the URL, so only RTMPS is served.
//
// A Jibri streams to rtmps://<host>:<port>/<environment>/<name>?user=<environment>&pass=<password>.
// Deployed by scripts/deploy-nomad-rtmp-receiver.sh.

variable "dc" {
  type = string
}

variable "mediamtx_version" {
  type = string
  // Pinned: re-running a deploy with the same image string is a no-op, and a floating tag would
  // change what runs without a diff.
  default = "1.22.1"
}

variable "pool_type" {
  type    = string
  default = "rtmp-receiver"
}

variable "rtmps_port" {
  type    = number
  default = 1935
}

variable "ssl_cert_name" {
  type    = string
  default = "star.jitsi.net"
}

// One entry per publishing environment, keyed by the environment name, which is both the user
// name and the path prefix the user may publish under. pass_hash is "sha256:<base64 digest>" of
// the plain password; ips are the CIDRs the user may connect from.
variable "publishers" {
  type = map(object({
    pass_hash = string
    ips       = list(string)
  }))
}

locals {
  // A stream name is one path element under the environment prefix.
  stream_name_regex = "[A-Za-z0-9_.-]+"
  auth_users = [
    for name, publisher in var.publishers : {
      user = name
      pass = publisher.pass_hash
      ips  = publisher.ips
      permissions = [
        {
          action = "publish"
          path   = "~^${name}/${local.stream_name_regex}$"
        }
      ]
    }
  ]
  // The only path configured. Any other path, "all_others" included, does not exist and is refused.
  publish_path_regex = "~^(${join("|", keys(var.publishers))})/${local.stream_name_regex}$"
}

job "[JOB_NAME]" {
  datacenters = [var.dc]
  type        = "service"

  update {
    max_parallel     = 1
    health_check     = "checks"
    min_healthy_time = "10s"
    healthy_deadline = "3m"
    auto_revert      = true
  }

  group "rtmp-receiver" {
    count = 1

    constraint {
      attribute = "${meta.pool_type}"
      value     = var.pool_type
    }

    restart {
      attempts = 3
      delay    = "25s"
      interval = "5m"
      mode     = "delay"
    }

    network {
      port "rtmps" {
        static = var.rtmps_port
      }
    }

    // Named rtmp-receiver to match the group; reads only secret/ssl, as coturn does.
    task "rtmp-receiver" {
      driver = "docker"

      vault {
        change_mode = "noop"
      }

      config {
        network_mode = "host"
        image        = "bluenviron/mediamtx:${var.mediamtx_version}"
        args         = ["/secrets/mediamtx.yml"]
        ports        = ["rtmps"]
      }

      template {
        destination = "secrets/mediamtx.yml"
        change_mode = "restart"
        // Rendered by Nomad's HCL, not by the template engine: no {{ }} below. JSON is valid YAML.
        data = <<EOH
logLevel: info
logDestinations: [stdout]

authMethod: internal
authInternalUsers: ${jsonencode(local.auth_users)}

api: false
metrics: false
pprof: false
playback: false
rtsp: false
hls: false
webrtc: false
srt: false
moq: false

rtmp: true
rtmpEncryption: "strict"
rtmpsAddress: ":${var.rtmps_port}"
rtmpServerKey: /secrets/ssl.key
rtmpServerCert: /secrets/ssl.crt

pathDefaults:
  source: publisher
  record: false

paths:
  "${local.publish_path_regex}": {}
EOH
      }

      template {
        data        = <<EOF
{{- with secret "secret/ssl/${var.ssl_cert_name}/cert" }}{{ .Data.data.cert }}{{ .Data.data.chain }}{{ end -}}
EOF
        destination = "secrets/ssl.crt"
        // mediamtx loads the certificate at start only.
        change_mode = "restart"
      }

      template {
        data        = <<EOF
{{- with secret "secret/ssl/${var.ssl_cert_name}/cert" }}{{ .Data.data.key }}{{ end -}}
EOF
        destination = "secrets/ssl.key"
        change_mode = "restart"
      }

      resources {
        cpu    = 500
        memory = 256
      }

      service {
        name = "rtmp-receiver"
        port = "rtmps"
        tags = ["ip-${attr.unique.network.ip-address}"]
        meta {
          public_ip = "${meta.public_ip}"
        }
        check {
          name     = "rtmps listener"
          type     = "tcp"
          port     = "rtmps"
          interval = "30s"
          timeout  = "5s"
          check_restart {
            limit = 3
            grace = "60s"
          }
        }
      }
    }
  }
}
