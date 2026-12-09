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
- **Secrets.** The plain passwords are in the ansible-vault file `ansible/secrets/rtmp-receiver.yml`
  of the customizations repo. The deploy script hands Nomad only their `sha256:` hashes. It refuses
  passwords shorter than 32 characters, since the hash is unsalted.

The stream URL for a Jibri:

```
rtmps://rtmp-receiver.jitsi.net:1935/<environment>/<name>?user=<environment>&pass=<password>
```

## Setting it up

Every step runs with `ENVIRONMENT=ops-prod ORACLE_REGION=us-phoenix-1`.

1. Create the passwords file in the customizations repo, encrypted with the usual vault password:

   ```yaml
   rtmp_receiver_publish_passwords:
     stage-8x8: "<openssl rand -hex 24>"
     prod-8x8: "<openssl rand -hex 24>"
   ```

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

5. Deploy the job (`provision-nomad-rtmp-receiver` in Jenkins runs the same script):

   ```bash
   scripts/deploy-nomad-rtmp-receiver.sh
   ```

When a source environment gets a new region, run steps 2 and 5 again. Both look the addresses up
live.

To add a source environment once its validate-shards streams here, add its password to the file
from step 1, then run steps 2 and 5 with `RTMP_RECEIVER_SOURCE_ENVIRONMENTS` listing every source
environment, for example `"stage-8x8 prod-8x8 meet-jit-si"`. Keep the list the same in both steps:
the NSG and the mediamtx users are built from it separately.
