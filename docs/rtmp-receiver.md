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
- **Secrets.** Each environment's password is in one place: the `live_streaming_url` field of its
  `secret/<environment>/asap/validation-tests` entry in vault, next to the JaaS test keypair. The
  deploy script reads the URLs and hands Nomad only the `sha256:` hashes of their passwords. It
  refuses a password shorter than 32 letters and digits, since the hash is unsalted.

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

## Setting it up

Every step runs with `ENVIRONMENT=ops-prod ORACLE_REGION=us-phoenix-1`.

1. Add the URL to each source environment's validation-tests entry. `patch` keeps the other fields
   of the entry:

   ```bash
   vault kv patch -mount=secret stage-8x8/asap/validation-tests \
     live_streaming_url="rtmps://rtmp-receiver.jitsi.net:1935/stage-8x8/validate-shards?user=stage-8x8&pass=$(openssl rand -hex 24)"
   ```

   The same for `prod-8x8`. Then remove `TEST_YTUBE_TEST_BROADCAST_ID` from those sites'
   `stack-env.sh`.

2. Create the reserved public IP, the NSG and the A record
   `ops-prod-us-phoenix-1-rtmp-receiver.oracle.infra.jitsi.net`. The wrapper only plans unless you
   pass `ACTION=apply`:

   ```bash
   ACTION=apply terraform/rtmp-receiver/create-rtmp-receiver-stack.sh
   ```

3. Point `rtmp-receiver.jitsi.net` at the A record, so the `star.jitsi.net` certificate matches:

   ```bash
   UNIQUE_ID=rtmp-receiver PUBLIC_FLAG=true scripts/create-oracle-cname-stack.sh
   ```

4. Create the pool. Its node attaches the reserved IP at boot, picking it by its
   `shard-role=rtmp-receiver` tag:

   ```bash
   terraform/nomad-instance-pool/create-nomad-rtmp-receiver-pool-stack.sh
   ```

5. Deploy the job (`provision-nomad-rtmp-receiver` in Jenkins runs the same script). Run it again
   after changing a password in step 1:

   ```bash
   scripts/deploy-nomad-rtmp-receiver.sh
   ```

When a source environment gets a new region, run steps 2 and 5 again. Both look the addresses up
live.

To add a source environment once its validate-shards streams here, add its URL as in step 1, then
run steps 2 and 5 with `RTMP_RECEIVER_SOURCE_ENVIRONMENTS` listing every source
environment, for example `"stage-8x8 prod-8x8 meet-jit-si"`. Keep the list the same in both steps:
the NSG and the mediamtx users are built from it separately.
