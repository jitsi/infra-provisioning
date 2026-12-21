variable "environment" {
  type = string
}

variable "dc" {
  type = string
}

variable "cloud_provider" {
  type    = string
  default = "oracle"
}

variable "oracle_region" {
  type = string
}

variable "compartment_ocid" {
  type = string
}

# OCI host capacity is a property of the region, not of the environment, so
# only one environment per region needs to collect it. Off unless the site
# sets OCULAR_CAPACITY_ENABLED=true.
variable "capacity_enabled" {
  type    = bool
  default = false
}

# json list of {"role", "shape", "ocpus", "memory_gbs"}: the shapes to report
# capacity for. deploy-nomad-ocular.sh builds it from role-shapes-oracle.sh.
variable "capacity_shapes" {
  type    = string
  default = "[]"
}

job "[JOB_NAME]" {
  datacenters = [var.dc]
  type        = "service"
  priority    = 50

  meta {
    environment    = "${var.environment}"
    cloud_provider = "${var.cloud_provider}"
  }

  constraint {
    attribute = "${attr.kernel.name}"
    value     = "linux"
  }

  group "ocular" {
    count = 1

    constraint {
      attribute  = "${meta.pool_type}"
      value     = "general"
    }

    restart {
      attempts = 3
      delay    = "15s"
      interval = "10m"
      mode     = "delay"
    }

    network {
      mode = "host"
      port "metrics" {}
    }

    task "ocular" {
      shutdown_delay = "5s"
      service {
        name = "ocular"
        tags = ["ip-${attr.unique.network.ip-address}"]
        port = "metrics"
        check {
          name     = "alive"
          type     = "http"
          path     = "/metrics"
          port     = "metrics"
          interval = "30s"
          timeout  = "5s"
        }
      }

      driver = "docker"

      config {
        network_mode = "host"
        image        = "python:3.11-slim"
        ports        = ["metrics"]
        command      = "/bin/sh"
        args         = ["-c", "pip install --quiet --no-cache-dir oci && python3 /local/ocular.py"]
        volumes      = ["local/ocular.py:/local/ocular.py"]
      }

      env {
        OCULAR_CAPACITY_ENABLED = "${var.capacity_enabled}"
        OCULAR_CAPACITY_SHAPES  = var.capacity_shapes
      }

      template {
        data = <<PYEOF
#!/usr/bin/env python3
import datetime
import json
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

import oci

COMPARTMENT_ID = "${var.compartment_ocid}"
REGION         = "${var.oracle_region}"
PORT           = int(os.environ.get("NOMAD_HOST_PORT_metrics", "9273"))
CYCLE_SECS     = 60
STALE_SECS     = 120

# OCI Monitoring rate-limits summarize_metrics_data over a short window, and
# a burst of back-to-back queries gets its last few rejected with 429. Space
# the queries out across the cycle instead: 15 queries at 3s fit in 60s.
QUERY_SPACING_SECS = 3

# Bounded retries for throttling and transient errors. The SDK default retries
# up to 8 times over 10 minutes, which would stall the whole collection cycle.
RETRY_STRATEGY = oci.retry.RetryStrategyBuilder(
    max_attempts=3,
    total_elapsed_time_seconds=15,
    retry_base_sleep_time_seconds=2,
    retry_max_wait_between_calls_seconds=8,
    backoff_type=oci.retry.BACKOFF_FULL_JITTER_EQUAL_ON_THROTTLE_VALUE,
).get_retry_strategy()

# One entry per OCI monitoring namespace.
#
# interval_secs is how often the namespace is queried. A metric whose query
# fails keeps its last good samples and is retried on the next cycle.
# Samples are served until interval_secs + STALE_SECS after they were
# collected, so one failed query does not drop a series.
#
# lookback_min and max_age_secs are per namespace because posting cadence
# differs. oci_lbaas posts about every minute. oci_instancepools posts sparsely
# and irregularly, alternating gaps of roughly 9 and 22 minutes between points,
# so the short lookback and 120s staleness used for lbaas would silently drop
# most pools. Its lookback and max age cover the longest gap with room to
# spare; a pool's newest point is as current as OCI gets.
#
# The OCI "region" and "resourceId" dimensions are deliberately not mapped:
# telegraf already applies a region global tag, and resourceId is high
# cardinality without adding anything the display name does not.
#
# active_pools_only drops series whose resourceId is not a live instance pool.
# OCI keeps publishing oci_instancepools metrics for a pool after it is
# stopped or terminated, which otherwise shows a dead pool as a live one
# short of its configured size.
SOURCES = [
    {
        "namespace":    "oci_lbaas",
        "prefix":       "oci_lbaas",
        "aggregation":  "sum",
        "interval_secs": 60,
        "lookback_min": 5,
        "max_age_secs": 120,
        "labels": {
            "lb_name":      "lbName",
            "backend_set":  "backendSetName",
            "ad":           "availabilityDomain",
            "lb_component": "lbComponent",
        },
        "metrics": [
            "AcceptedConnections",
            "ActiveConnections",
            "ActiveSSLConnections",
            "BackendTimeouts",
            "HttpRequests",
            "HttpResponses2xx",
            "HttpResponses4xx",
            "HttpResponses5xx",
            "PeakBandwidth",
            "ResponseTimeHttpHeader",
            "UnHealthyBackendServers",
        ],
    },
    {
        "namespace":    "oci_instancepools",
        "prefix":       "oci_instancepools",
        "aggregation":  "max",
        # OCI posts these only every few minutes (see above), so querying
        # every minute adds load and no data.
        "interval_secs": 300,
        "lookback_min": 40,
        "max_age_secs": 1800,
        "active_pools_only": True,
        "labels": {
            "pool": "DisplayName",
            "ad":   "AvailabilityDomain",
            "fd":   "FaultDomain",
        },
        "metrics": [
            "InstancePoolSize",
            "RunningInstances",
            "ProvisioningInstances",
            "TerminatedInstances",
        ],
    },
]

SERVE_SECS = {s["namespace"]: s["interval_secs"] + STALE_SECS for s in SOURCES}

# Host capacity for the shapes our automation launches, from the compute
# capacity report: how many more instances of a shape OCI can place in each
# fault domain right now. A pool that scales up into a fault domain with no
# capacity just stays short, so this is what tells us whether a rotation or a
# recycle can go ahead.
#
# This is not an OCI Monitoring metric, so it does not go through SOURCES. It
# runs in its own thread and cannot delay the queries above.
#
# OCI publishes no rate limit for the capacity report and documents it as a
# check to make before creating an instance, not as something to poll. So the
# collector asks for little and backs off:
#   - only the shapes in OCULAR_CAPACITY_SHAPES, each distinct shape once
#   - one pass every CAPACITY_INTERVAL_SECS, requests QUERY_SPACING_SECS apart
#   - no retries; a failed pass keeps the last values and waits for the next
#   - a 429 doubles the interval, up to CAPACITY_MAX_INTERVAL_SECS, until a
#     pass succeeds again
CAPACITY_ENABLED           = os.environ.get("OCULAR_CAPACITY_ENABLED", "false").lower() == "true"
CAPACITY_NAMESPACE         = "oci_compute_capacity"
CAPACITY_INTERVAL_SECS     = 600
CAPACITY_MAX_INTERVAL_SECS = 3600
# The API rejects a report that asks about more than 10 shape entries.
CAPACITY_MAX_ENTRIES       = 10
CAPACITY_FAULT_DOMAINS     = ["FAULT-DOMAIN-1", "FAULT-DOMAIN-2", "FAULT-DOMAIN-3"]

# Twice the interval, so one failed pass does not drop the series. A value can
# be that old; check capacity directly before acting on it.
SERVE_SECS[CAPACITY_NAMESPACE] = 2 * CAPACITY_INTERVAL_SECS + STALE_SECS

# A pool in any other state (RUNNING, SCALING during a rotation, PROVISIONING,
# STARTING) is live and keeps its series.
INACTIVE_POOL_STATES = {"STOPPING", "STOPPED", "TERMINATING", "TERMINATED"}

_lock     = threading.Lock()
_samples  = {}    # (namespace, metric) -> (prom_lines: list[str], collected_at: float)
_last_ok  = {}    # (namespace, metric) -> time of the last successful query
_pool_ids = None  # last successful active_pool_ids() result

_capacity_ads         = []    # availability domain names, once listed
_capacity_compartment = None  # the compartment the capacity report accepted
_capacity_requests    = 0     # capacity reports sent
# Capacity reports that failed, by HTTP status. 429 starts at 0 so the series
# exists before the first throttle.
_capacity_errors      = {"429": 0}

try:
    _signer       = oci.auth.signers.InstancePrincipalsSecurityTokenSigner()
    _client       = oci.monitoring.MonitoringClient(
        {"region": REGION}, signer=_signer, retry_strategy=RETRY_STRATEGY)
    _compute_mgmt = oci.core.ComputeManagementClient(
        {"region": REGION}, signer=_signer, retry_strategy=RETRY_STRATEGY)
    if CAPACITY_ENABLED:
        _compute  = oci.core.ComputeClient(
            {"region": REGION}, signer=_signer, retry_strategy=oci.retry.NoneRetryStrategy())
        _identity = oci.identity.IdentityClient(
            {"region": REGION}, signer=_signer, retry_strategy=RETRY_STRATEGY)
except Exception as e:
    print(f"init failed: {e}", file=sys.stderr)
    sys.exit(1)


def to_snake(name):
    s = re.sub(r"(.)([A-Z][a-z]+)", r"\1_\2", name)
    return re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", s).lower()


def escape_label(value):
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def make_labels(dims, label_map):
    parts = [
        f'{label}="{escape_label(dims.get(dim))}"'
        for label, dim in label_map.items()
        if dims.get(dim)
    ]
    return "{" + ",".join(parts) + "}" if parts else ""


def active_pool_ids():
    """OCIDs of the compartment's live instance pools. If the list call fails,
    the last successful result, or None if there has not been one. None means
    keep every series: an OCI API error must not make every pool vanish from
    the metrics."""
    global _pool_ids
    try:
        pools = oci.pagination.list_call_get_all_results(
            _compute_mgmt.list_instance_pools,
            compartment_id=COMPARTMENT_ID,
        ).data
    except Exception as e:
        print(f"error listing instance pools: {e}", file=sys.stderr)
        return _pool_ids
    _pool_ids = {p.id for p in pools if p.lifecycle_state not in INACTIVE_POOL_STATES}
    return _pool_ids


def collect():
    cycle_ts = time.time()
    queried  = 0

    for source in SOURCES:
        namespace = source["namespace"]
        # Half a cycle of slack so timer jitter cannot push a due metric to
        # the cycle after.
        due = [
            metric for metric in source["metrics"]
            if cycle_ts - _last_ok.get((namespace, metric), 0) >= source["interval_secs"] - CYCLE_SECS / 2
        ]
        if not due:
            continue
        pool_ids = active_pool_ids() if source.get("active_pools_only") else None
        for metric in due:
            if queried:
                time.sleep(QUERY_SPACING_SECS)
            queried += 1
            end_time = datetime.datetime.utcnow()
            start    = end_time - datetime.timedelta(minutes=source["lookback_min"])
            try:
                resp = _client.summarize_metrics_data(
                    compartment_id=COMPARTMENT_ID,
                    summarize_metrics_data_details=oci.monitoring.models.SummarizeMetricsDataDetails(
                        namespace=source["namespace"],
                        query=f"{metric}[1m].{source['aggregation']}()",
                        start_time=start.strftime("%Y-%m-%dT%H:%M:%SZ"),
                        end_time=end_time.strftime("%Y-%m-%dT%H:%M:%SZ"),
                    ),
                )
            except Exception as e:
                # Leave the metric's previous samples in place; it is still
                # due, so the next cycle retries it.
                print(f"error querying {namespace} {metric}: {e}", file=sys.stderr)
                continue

            lines = []
            for item in resp.data:
                if not item.aggregated_datapoints:
                    continue
                if pool_ids is not None and (item.dimensions or {}).get("resourceId") not in pool_ids:
                    continue
                dp  = max(item.aggregated_datapoints, key=lambda d: d.timestamp)
                age = (end_time - dp.timestamp.replace(tzinfo=None)).total_seconds()
                if age > source["max_age_secs"]:
                    continue
                labels = make_labels(item.dimensions or {}, source["labels"])
                name   = f"{source['prefix']}_{to_snake(metric)}"
                lines.append(f"{name}{labels} {dp.value}")

            with _lock:
                _samples[(namespace, metric)] = (lines, time.time())
            _last_ok[(namespace, metric)] = cycle_ts


def collector_loop():
    while True:
        started = time.monotonic()
        try:
            collect()
        except Exception as e:
            print(f"collector error: {e}", file=sys.stderr)
        time.sleep(max(0, CYCLE_SECS - (time.monotonic() - started)))


def as_number(value):
    return None if value is None else float(value)


def label_set(pairs):
    return "{" + ",".join(f'{name}="{escape_label(value)}"' for name, value in pairs) + "}"


def capacity_configs():
    """(shape, ocpus, memory_gbs) -> the roles that launch it, from
    OCULAR_CAPACITY_SHAPES. Roles that share a shape share one report entry."""
    configs = {}
    try:
        shapes = json.loads(os.environ.get("OCULAR_CAPACITY_SHAPES") or "[]")
        for entry in shapes:
            key = (entry["shape"], as_number(entry.get("ocpus")), as_number(entry.get("memory_gbs")))
            configs.setdefault(key, []).append(entry["role"])
    except (ValueError, TypeError, KeyError) as e:
        print(f"bad OCULAR_CAPACITY_SHAPES: {e}", file=sys.stderr)
        return {}
    return configs


_capacity_configs = capacity_configs() if CAPACITY_ENABLED else {}


def capacity_compartments():
    """Compartments to address the capacity report to. OCI documents the
    tenancy, and an identity policy may grant the report there or only in the
    environment's compartment, so try the compartment first and remember
    whichever is accepted."""
    if _capacity_compartment:
        return [_capacity_compartment]
    tenancy = getattr(_signer, "tenancy_id", None)
    return [COMPARTMENT_ID] + ([tenancy] if tenancy and tenancy != COMPARTMENT_ID else [])


def capacity_ads():
    """The region's availability domain names. They do not change, so one
    successful listing is kept."""
    global _capacity_ads
    if _capacity_ads:
        return _capacity_ads
    for compartment_id in capacity_compartments():
        try:
            ads = _identity.list_availability_domains(compartment_id=compartment_id).data
        except Exception as e:
            print(f"error listing availability domains: {e}", file=sys.stderr)
            continue
        if ads:
            _capacity_ads = sorted(ad.name for ad in ads)
            break
    return _capacity_ads


def capacity_report(ad, entries):
    """One capacity report for a list of ((shape, ocpus, memory_gbs), fault
    domain) pairs in one availability domain. Returns the report's rows."""
    global _capacity_compartment, _capacity_requests
    denied = None
    for compartment_id in capacity_compartments():
        details = oci.core.models.CreateComputeCapacityReportDetails(
            compartment_id=compartment_id,
            availability_domain=ad,
            shape_availabilities=[
                oci.core.models.CreateCapacityReportShapeAvailabilityDetails(
                    instance_shape=shape,
                    fault_domain=fd,
                    instance_shape_config=None if ocpus is None and memory is None else
                    oci.core.models.CapacityReportInstanceShapeConfig(ocpus=ocpus, memory_in_gbs=memory),
                )
                for (shape, ocpus, memory), fd in entries
            ],
        )
        with _lock:
            _capacity_requests += 1
        try:
            report = _compute.create_compute_capacity_report(details).data
        except oci.exceptions.ServiceError as e:
            if e.status in (401, 403, 404):
                denied = e
                continue
            raise
        _capacity_compartment = compartment_id
        return report.shape_availabilities
    raise denied


def collect_capacity():
    """One pass over every availability domain. Returns True if OCI throttled
    it. The pass stops at the first failed report: a permission error or a
    throttle would fail the rest the same way."""
    entries = [(config, fd) for config in _capacity_configs for fd in CAPACITY_FAULT_DOMAINS]
    # whole shapes per report, so a shape's fault domains arrive together
    per_report = CAPACITY_MAX_ENTRIES - CAPACITY_MAX_ENTRIES % len(CAPACITY_FAULT_DOMAINS)
    sent = 0

    for ad in capacity_ads():
        lines = []
        for start in range(0, len(entries), per_report):
            if sent:
                time.sleep(QUERY_SPACING_SECS)
            sent += 1
            try:
                rows = capacity_report(ad, entries[start:start + per_report])
            except Exception as e:
                code = str(getattr(e, "status", None) or "error")
                with _lock:
                    _capacity_errors[code] = _capacity_errors.get(code, 0) + 1
                detail = f"{e.code}: {e.message}" if isinstance(e, oci.exceptions.ServiceError) else e
                print(f"error {code} in capacity report for {ad}: {detail}", file=sys.stderr)
                return code == "429"

            for row in rows:
                if row.availability_status == "HARDWARE_NOT_SUPPORTED":
                    continue
                count = 0 if row.availability_status == "OUT_OF_HOST_CAPACITY" else row.available_count
                if count is None:
                    continue
                config = row.instance_shape_config
                ocpus  = as_number(config.ocpus) if config else None
                memory = as_number(config.memory_in_gbs) if config else None
                roles  = _capacity_configs.get((row.instance_shape, ocpus, memory))
                if not roles:
                    print(f"capacity report row matches no requested shape: {row.instance_shape} "
                          f"{ocpus} {memory}", file=sys.stderr)
                    continue
                for role in roles:
                    pairs = [("role", role), ("shape", row.instance_shape)]
                    if ocpus is not None:
                        pairs.append(("ocpus", "%g" % ocpus))
                    if memory is not None:
                        pairs.append(("memory_gbs", "%g" % memory))
                    pairs += [("ad", ad), ("fd", row.fault_domain)]
                    lines.append(f"{CAPACITY_NAMESPACE}_available_count{label_set(pairs)} {count}")

        with _lock:
            _samples[(CAPACITY_NAMESPACE, ad)] = (lines, time.time())
    return False


def capacity_loop():
    interval = CAPACITY_INTERVAL_SECS
    while True:
        started   = time.monotonic()
        throttled = False
        try:
            throttled = collect_capacity()
        except Exception as e:
            print(f"capacity collector error: {e}", file=sys.stderr)
        if throttled:
            interval = min(interval * 2, CAPACITY_MAX_INTERVAL_SECS)
            print(f"capacity report throttled, next pass in {interval}s", file=sys.stderr)
        else:
            interval = CAPACITY_INTERVAL_SECS
        time.sleep(max(0, interval - (time.monotonic() - started)))


def capacity_self_metrics():
    """Counters for the collector's own requests. They are served on every
    scrape, not through _samples: they must not go stale while it backs off."""
    with _lock:
        lines = [f"{CAPACITY_NAMESPACE}_report_requests_total {_capacity_requests}"]
        for code, count in sorted(_capacity_errors.items()):
            lines.append(f"{CAPACITY_NAMESPACE}_report_errors_total{label_set([('code', code)])} {count}")
    return lines


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_response(404)
            self.end_headers()
            return
        now = time.time()
        with _lock:
            lines = [
                line
                for (namespace, _), (prom_lines, collected_at) in _samples.items()
                if now - collected_at <= SERVE_SECS[namespace]
                for line in prom_lines
            ]
        if CAPACITY_ENABLED:
            lines += capacity_self_metrics()
        body = ("\n".join(lines) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    threading.Thread(target=collector_loop, daemon=True).start()
    if CAPACITY_ENABLED:
        if _capacity_configs:
            threading.Thread(target=capacity_loop, daemon=True).start()
        else:
            print("capacity collection is enabled but OCULAR_CAPACITY_SHAPES lists no shapes",
                  file=sys.stderr)
    print(f"listening on :{PORT}", file=sys.stderr, flush=True)
    HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
PYEOF
        destination = "local/ocular.py"
        perms       = "0755"
      }

      resources {
        cpu    = 100
        memory = 768
      }
    }
  }
}
