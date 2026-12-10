# RTMPS receiver for the live-streaming test

The live-streaming test of `validate-shards` (`jaas/recording.spec.ts` in jitsi-meet) starts a
stream from a shard's Jibri. Jibri takes a full `rtmp://`/`rtmps://` URL as the stream key, so the
test can stream to our own receiver instead of a YouTube stream key. The receiver is mediamtx
(`nomad/rtmp-receiver.hcl`) on a one-node Nomad pool in ops-prod us-phoenix-1. It accepts a stream
and drops it.

## What keeps it closed

- **Network.** The `terraform/rtmp-receiver` NSG opens TCP 1935 only to the NAT gateway addresses
  of the source environments (`scripts/rtmp-receiver-source-ips.sh`; by default stage-8x8 and
  prod-8x8, the ones whose validate-shards runs the live-streaming test). Jibris have no public IP
  and leave through that gateway. The subnet security list allows nothing from the internet, and
  the pool NSG keeps Nomad's ports on 10/8.
- **mediamtx.** One user per source environment, named after it. A user may only `publish`, only
  to `<environment>/<name>`, and only from that environment's NAT gateway addresses. No user may
  read or play back, nothing is recorded, and RTSP, HLS, WebRTC, SRT, MoQ, playback, API, metrics
  and pprof are off. Only RTMPS is served. Plain RTMP is off because the password is part of the
  URL.
- **Secrets.** Each environment's URL, password included, is stored in one place: the
  `live_streaming_url` field of its `secret/<environment>/asap/validation-tests` entry in vault,
  next to the JaaS test keypair. The deploy script reads the URLs and hands Nomad only the `sha256:`
  hashes of their passwords. It refuses a password shorter than 32 letters and digits.

  The password still shows up in logs. Jibri logs its whole ffmpeg command line
  ("Starting ffmpeg with command: …", `FfmpegCapturer.kt` in jibri), and that line holds the URL,
  just as it held the YouTube key before. So treat the password as known to anyone who can read
  Jibri logs. What it allows is limited: publishing, from the source environment's NAT gateways
  only, a stream that is dropped.

The URL in vault has exactly this form:

```
rtmps://rtmp-receiver.jitsi.net:1935/<environment>/<name>?user=<environment>&pass=<password>
```

`scripts/validate-shard.sh` passes it to the test as `YTUBE_TEST_STREAM_KEY`, the variable the spec
already uses: Jibri treats a key that starts with `rtmps://` as a full URL. It replaces `<name>`
with the shard, so shards validated at the same time publish to different paths; otherwise
mediamtx would let each new publisher take the stream over from the previous one. The site must not
set `TEST_YTUBE_TEST_BROADCAST_ID`, or the spec checks for a YouTube viewing URL that a receiver
cannot give. Without `live_streaming_url` in vault, the test streams to the site's YouTube key as
before.

The validation of every stage-8x8 and prod-8x8 shard depends on this one node. The ops-prod site
has a Prometheus alert for it (`RTMP_Receiver_Down` in `prometheus_custom_alerts` of
`sites/ops-prod/vars.yml` in the customizations repo). It fires when the receiver has run in the
last 7 days but has had no running allocation for 10 minutes, so it stays quiet until the first
deploy. It does not see the path from the internet: a broken NSG, DNS record or IP attachment shows
up only as failing live-streaming tests.

## Setting it up

Every command runs with `ENVIRONMENT=ops-prod ORACLE_REGION=us-phoenix-1`. The commands that read
vault (step 5 and the `vault kv` ones) need `scripts/vault-login.sh`, which comes from the
customizations repo: Jenkins copies that repo over this one. To run them from a checkout of this
repo, copy or link that script in, or log in to vault yourself first.

1. Create the reserved public IP, the NSG and the A record
   `ops-prod-us-phoenix-1-rtmp-receiver.oracle.infra.jitsi.net`. Run the plan first and check the
   NSG sources in it, then apply:

   ```bash
   terraform/rtmp-receiver/create-rtmp-receiver-stack.sh
   ```

   ```bash
   ACTION=apply terraform/rtmp-receiver/create-rtmp-receiver-stack.sh
   ```

2. Point `rtmp-receiver.jitsi.net` at the A record, so the `star.jitsi.net` certificate matches:

   ```bash
   UNIQUE_ID=rtmp-receiver PUBLIC_FLAG=true scripts/create-oracle-cname-stack.sh
   ```

3. Create the pool. Its node attaches the reserved IP at boot, picking it by its
   `shard-role=rtmp-receiver` tag:

   ```bash
   terraform/nomad-instance-pool/create-nomad-rtmp-receiver-pool-stack.sh
   ```

4. Create the `provision-nomad-rtmp-receiver` Jenkins job:

   ```bash
   JOB_NAME=provision-nomad-jobs scripts/update-jenkins-job-from-yaml.sh
   ```

5. Start with stage-8x8 only. Make sure its site no longer sets `TEST_YTUBE_TEST_BROADCAST_ID`,
   add its URL to vault (`patch` keeps the entry's other fields), and deploy with only that
   environment. validate-shards uses the URL as soon as it is in vault, so deploy straight after
   writing it:

   ```bash
   vault kv patch -mount=secret stage-8x8/asap/validation-tests \
     live_streaming_url="rtmps://rtmp-receiver.jitsi.net:1935/stage-8x8/validate-shards?user=stage-8x8&pass=$(openssl rand -hex 24)"
   ```

   ```bash
   RTMP_RECEIVER_SOURCE_ENVIRONMENTS=stage-8x8 scripts/deploy-nomad-rtmp-receiver.sh
   ```

6. Validate one stage-8x8 shard and check that its live-streaming test passed. The receiver's
   allocation logs should show `is publishing to path 'stage-8x8/<shard>'`. This is the first
   end-to-end run: Jibri, out through the NAT gateway, the NSG, then mediamtx.

7. Then the same for prod-8x8: check its site the same way, add its URL, and deploy
   with the default list, which has both environments:

   ```bash
   scripts/deploy-nomad-rtmp-receiver.sh
   ```

## Running it

- **Changing a password.** Write the new URL to vault and run the deploy straight away. Until the
  deploy finishes, the receiver still expects the old password while validate-shards already sends
  the new one, so that environment's live-streaming tests fail.
- **A source environment gets a new region.** Run step 1 and the deploy again. Both look the
  addresses up live.
- **Adding a source environment** once its validate-shards streams here: add its URL as in step 5,
  then run step 1 and the deploy with `RTMP_RECEIVER_SOURCE_ENVIRONMENTS` listing every source
  environment, for example `"stage-8x8 prod-8x8 meet-jit-si"`. Keep the list the same in both: the
  NSG and the mediamtx users are built from it separately.
- **Replacing the node.** Terminate the instance and let the pool start a new one. The reserved IP
  is freed when the old instance goes, and the new one picks it up at boot. Do not grow the pool or
  start a replacement while the old node runs: there is one reserved IP, and a node that cannot get
  it keeps retrying for about 15 minutes, then fails its boot and is terminated. It never falls back
  to another address, which would take the service off the address DNS points to. Do not use
  `scripts/rotate-nomad-pool-oracle.sh` either: it drives `terraform/nomad-pool`, whose state is
  under `nomad-pool/<type>`, while this pool's is under `nomad-instance-pool/<type>`.
