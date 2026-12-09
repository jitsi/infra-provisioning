#!/bin/bash

# Prints the egress addresses of the Jibris that stream to the RTMPS receiver, one
# "<environment> <region> <ip>" line per NAT gateway, for each environment given as an argument
# (default: RTMP_RECEIVER_SOURCE_ENVIRONMENTS, or "stage-8x8 prod-8x8").
#
# Jibris run in their VCN's NAT subnet without a public IP, so every connection they open to the
# internet leaves from the NAT gateway of that VCN. The regions of an environment are the ones it
# has a clouds/<region>-<environment>-oracle.sh for; its compartment comes from its stack-env.sh.
#
# Used by terraform/rtmp-receiver (NSG sources) and scripts/deploy-nomad-rtmp-receiver.sh (the
# per-user ips lists). Fails rather than print a partial list: a lookup that fails would otherwise
# silently drop a region's Jibris from the allowlist.

set -o pipefail

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

ENVIRONMENTS="$*"
[ -z "$ENVIRONMENTS" ] && ENVIRONMENTS="$RTMP_RECEIVER_SOURCE_ENVIRONMENTS"
[ -z "$ENVIRONMENTS" ] && ENVIRONMENTS="stage-8x8 prod-8x8"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

PIDS=()
for SOURCE_ENVIRONMENT in $ENVIRONMENTS; do
  SOURCE_STACK_ENV="$LOCAL_PATH/../sites/$SOURCE_ENVIRONMENT/stack-env.sh"
  if [ ! -e "$SOURCE_STACK_ENV" ]; then
    echo "No $SOURCE_STACK_ENV, exiting" >&2
    exit 2
  fi
  SOURCE_COMPARTMENT_OCID="$(. "$SOURCE_STACK_ENV" > /dev/null 2>&1; echo "$COMPARTMENT_OCID")"
  if [ -z "$SOURCE_COMPARTMENT_OCID" ]; then
    echo "No COMPARTMENT_OCID in $SOURCE_STACK_ENV, exiting" >&2
    exit 2
  fi

  SOURCE_REGIONS="$(ls "$LOCAL_PATH/../clouds/" | sed -n -E "s/^([a-z]+-[a-z]+-[0-9]+)-${SOURCE_ENVIRONMENT}-oracle\.sh$/\1/p")"
  if [ -z "$SOURCE_REGIONS" ]; then
    echo "No clouds/<region>-$SOURCE_ENVIRONMENT-oracle.sh files, exiting" >&2
    exit 2
  fi

  for SOURCE_REGION in $SOURCE_REGIONS; do
    (
      oci network nat-gateway list --region "$SOURCE_REGION" --compartment-id "$SOURCE_COMPARTMENT_OCID" --all \
        | jq -r --arg env "$SOURCE_ENVIRONMENT" --arg region "$SOURCE_REGION" \
          '(.data // [])[] | select(."lifecycle-state" == "AVAILABLE") | "\($env) \($region) \(."nat-ip")"'
    ) > "$WORK_DIR/$SOURCE_ENVIRONMENT-$SOURCE_REGION" &
    PIDS+=("$!:$SOURCE_ENVIRONMENT $SOURCE_REGION")
  done
done

FAILED=0
for ENTRY in "${PIDS[@]}"; do
  if ! wait "${ENTRY%%:*}"; then
    echo "NAT gateway lookup failed for ${ENTRY#*:}" >&2
    FAILED=1
  fi
done
[ "$FAILED" -eq 0 ] || exit 3

for SOURCE_ENVIRONMENT in $ENVIRONMENTS; do
  if ! grep -q -h "^$SOURCE_ENVIRONMENT " "$WORK_DIR"/*; then
    echo "No NAT gateway found for $SOURCE_ENVIRONMENT, exiting" >&2
    exit 4
  fi
done

cat "$WORK_DIR"/* | sort
