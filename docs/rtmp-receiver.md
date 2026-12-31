# RTMPS receiver for the live-streaming test

The live-streaming test of `validate-shards` (`jaas/recording.spec.ts` in jitsi-meet) starts a
stream from a shard's Jibri. Jibri takes a full `rtmp://`/`rtmps://` URL as the stream key. So the
test can stream to our own receiver instead of a YouTube stream key. The receiver is mediamtx
(`nomad/rtmp-receiver.hcl`). It accepts a stream and drops it.

The receiver runs as a system job on the general Nomad pool of one ops environment and region.
Jibris reach it over the private network through the private load balancer of that pool. Nothing
about it is public.

## What keeps it closed

- **Network.** The private load balancer has a TCP listener on the RTMPS port. Its NSG admits that
  port only from the CIDRs in `NOMAD_PRIVATE_RTMP_INGRESS_CIDRS`. The pool nodes admit the port
  only from the load balancer's NSG. The listener passes TCP through, so TLS ends at mediamtx.
- **No per-address check in mediamtx.** The load balancer proxies each connection. mediamtx sees
  the load balancer's address, never the Jibri's. So the NSG is the only source filter.
- **mediamtx.** There is one user per source environment, named after it. A user may only
  `publish`, and only to `<environment>/<name>`. No user may read or play back, and nothing is
  recorded. RTSP, HLS, WebRTC, SRT, MoQ, playback, API, metrics and pprof are off. Only RTMPS is
  served. Plain RTMP is off because the password is part of the URL.
- **Secrets.** Each environment's URL, password included, is stored in one place. That place is
  the `live_streaming_url` field of `secret/<environment>/asap/validation-tests` in vault. The
  deploy script reads the URLs and gives Nomad only the `sha256:` hashes of the passwords. It
  refuses a password shorter than 32 letters and digits.

  The password still shows up in logs. Jibri logs its whole ffmpeg command line, URL included
  (`FfmpegCapturer.kt` in jibri). So treat the password as known to anyone who can read Jibri
  logs. It allows only one thing: a publish, from the private network, of a stream that is dropped.

The URL in vault has exactly this form:

```
rtmps://<receiver hostname>:<port>/<environment>/<name>?user=<environment>&pass=<password>
```

`scripts/validate-shard.sh` gives the URL to the test as `YTUBE_TEST_STREAM_KEY`. The spec
already uses that variable. The script replaces `<name>` with the shard. So shards validated at
the same time publish to different paths and do not take each other's stream over. The source
site must not set `TEST_YTUBE_TEST_BROADCAST_ID`. Otherwise the spec looks for a YouTube viewing
URL that a receiver cannot give. Without `live_streaming_url` in vault, the test streams to the
site's YouTube key as before.

## Site settings

All deployment-specific values come from the customizations repo.

| Setting | Where | What |
| --- | --- | --- |
| `NOMAD_PRIVATE_RTMP_PORT` | hosting site `stack-env.sh` | The listener port, usually 1935. Unset or 0 means no listener. |
| `NOMAD_PRIVATE_RTMP_INGRESS_CIDRS` | hosting site `stack-env.sh` | JSON list of the source CIDRs, for example the VCN CIDRs of the source environments. |
| `NOMAD_PRIVATE_RTMP_POOL_TYPE` | hosting site `stack-env.sh`, optional | The pool type that gets the listener, `general` by default. Every other pool type in the region gets none. |
| `RTMP_RECEIVER_SOURCE_ENVIRONMENTS` | hosting site `stack-env.sh` | The publishing environments, space-separated. |
| `RTMP_RECEIVER_CERTIFICATE_NAME` | hosting site `stack-env.sh` | The certificate under `secret/ssl/` in vault. It must match the receiver hostname. |
| `iptables_nomad_extra_tcp_ports_by_pool_type` | hosting site `vars.yml` | Maps a pool type to its ports. The `general` key must include the listener port, so the pool nodes accept it (infra-configuration). |
| `live_streaming_url` | vault, per source environment | The URL above. |

## Setting it up

Run every command with the hosting `ENVIRONMENT` and `ORACLE_REGION`. The commands that read vault
need `scripts/vault-login.sh` from the customizations repo, or a vault login of your own.

1. Open the port on the pool nodes. Set `iptables_nomad_extra_tcp_ports_by_pool_type` in the site's
   `vars.yml`, for example `{ general: ["1935"] }`. The setting comes from
   jitsi/infra-configuration#1074, so that change must be merged first.
   New nodes get the rule at boot. On the existing nodes, rotate the pool or add the rule by hand.

2. Add the listener to the private load balancer. Set the `NOMAD_PRIVATE_RTMP_*` settings, then
   plan and apply the pool stack. The plan must show the instance pool updated in place.

   Run the plan as soon as the site settings merge, before any rotation of the pool.
   `rotate-nomad-pool-oracle.sh` runs the stack wrapper, which applies with `-auto-approve`. So the
   next rotation adds the listener and the NSG rules with no plan review.

   ```bash
   ACTION=plan terraform/nomad-pool/create-nomad-pool-stack.sh
   ```

   ```bash
   terraform/nomad-pool/create-nomad-pool-stack.sh
   ```

3. Point the receiver hostname at the pool's private load balancer, with a CNAME to
   `<environment>-<region>-nomad-pool-general-internal.<dns zone>`.

4. Create the `provision-nomad-rtmp-receiver` Jenkins job:

   ```bash
   JOB_NAME=provision-nomad-jobs scripts/update-jenkins-job-from-yaml.sh
   ```

5. Start with one source environment. Check that its site does not set
   `TEST_YTUBE_TEST_BROADCAST_ID`. Add its URL to vault (`patch` keeps the other fields). Deploy
   straight after, because validate-shards uses the URL as soon as it is in vault:

   ```bash
   vault kv patch -mount=secret <source env>/asap/validation-tests \
     live_streaming_url="rtmps://<receiver hostname>:<port>/<source env>/validate-shards?user=<source env>&pass=$(openssl rand -hex 24)"
   ```

   ```bash
   RTMP_RECEIVER_SOURCE_ENVIRONMENTS=<source env> scripts/deploy-nomad-rtmp-receiver.sh
   ```

6. Validate one shard of that environment. Its live-streaming test must pass, and the receiver's
   allocation logs must show `is publishing to path '<source env>/<shard>'`.

7. Add the other source environments the same way. Then deploy with the site's full list.

## Running it

- **Changing a password.** Write the new URL to vault and deploy straight away. Until the deploy
  ends, the receiver expects the old password and that environment's tests fail.
- **Adding a source environment.** Add its CIDRs to `NOMAD_PRIVATE_RTMP_INGRESS_CIDRS` and apply
  the pool stack. Add it to `RTMP_RECEIVER_SOURCE_ENVIRONMENTS`, add its URL to vault, and deploy.
- **Adding a region to a source environment.** Add the VCN CIDR of the new region to
  `NOMAD_PRIVATE_RTMP_INGRESS_CIDRS`. Then apply the pool stack. The new region also needs a private
  route to the hosting region. Until both are in place, its live-streaming tests fail.
- **Replacing nodes.** The job is a system job, so every general pool node runs one receiver. Pool
  rotation needs no special steps, if the new nodes have the iptables rule from step 1.
- **Monitoring.** The hosting site can add an alert on the job in `prometheus_custom_alerts`. The
  live-streaming test is the end-to-end check. A broken NSG, iptables rule or DNS record shows as
  failing live-streaming tests. When the tests fail, check in this order:

  1. The NSG rules. The load balancer NSG must admit the port from the VCN of the failing source.
  2. The iptables rule. Every general pool node must accept the port. A node without the rule shows
     as an unhealthy backend in `oci lb backend-set-health get`.
  3. DNS. The receiver hostname must resolve to the private load balancer from the source network.
