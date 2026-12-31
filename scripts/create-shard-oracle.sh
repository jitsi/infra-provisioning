#!/bin/bash

set -x

#IF THE CURRENT DIRECTORY HAS stack-env.sh THEN INCLUDE IT
[ -e ./stack-env.sh ] && . ./stack-env.sh

if [ -z "$ENVIRONMENT" ]; then
  echo "No ENVIRONMENT found. Exiting..."
  exit 203
fi

[ -e ./sites/$ENVIRONMENT/stack-env.sh ] && . ./sites/$ENVIRONMENT/stack-env.sh

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

if [ -z "$ORACLE_REGION" ]; then
    # no region specified, check for cloud name
    if [ ! -z "$CLOUD_NAME" ]; then
        . $LOCAL_PATH/../clouds/$CLOUD_NAME.sh
    else
        echo "No ORACLE_REGION or CLOUD_NAME provided"
        exit 3
    fi
fi
if [ -z "$ORACLE_REGION" ]; then
    echo "No ORACLE_REGION found, exiting"
    exit 4
else
    export ORACLE_REGION
fi

#Default shard base name to environment name
[ -z "$SHARD_BASE" ] && SHARD_BASE=$ENVIRONMENT
[ -z "$SHARD_CREATE_OUTPUT_FILE" ] && SHARD_CREATE_OUTPUT_FILE="./shard_create_output.txt"

#shard name ends up like: lonely-us-phoenix-1-s3
if [ -z "$SHARD_NAME" ]; then
    [ -z "$SHARD_NUMBER" ] && SHARD_NUMBER=1
    export SHARD_NAME="${SHARD_BASE}-${ORACLE_REGION}-s${SHARD_NUMBER}"
fi
[ -z "$POSTINSTALL_STATUS_FILE" ] && export POSTINSTALL_STATUS_FILE="$(dirname $SHARD_CREATE_OUTPUT_FILE)/postinstall_status-$SHARD_NAME.txt"

# CAPACITY_WAIT_HOURS: when OCI has no host for the shard, try again every
# CAPACITY_RETRY_INTERVAL seconds for up to this many hours. Empty or 0 fails at once.
# It retries the launch and does not poll the capacity report, because in a full region
# a free host can be gone before terraform gets to the launch. A retry is safe: terraform
# keeps what it already created in the state of this shard, and goes on from there.
[ -z "$CAPACITY_WAIT_HOURS" ] && CAPACITY_WAIT_HOURS=0
[ -z "$CAPACITY_RETRY_INTERVAL" ] && CAPACITY_RETRY_INTERVAL=300
if ! [[ "$CAPACITY_WAIT_HOURS" =~ ^[0-9]+$ ]]; then
    echo "CAPACITY_WAIT_HOURS must be a whole number of hours, got '$CAPACITY_WAIT_HOURS'. Exiting..."
    exit 5
fi

CAPACITY_DEADLINE=$(( $(date +%s) + 10#$CAPACITY_WAIT_HOURS * 3600 ))
CREATE_LOG=$(mktemp)
trap 'rm -f "$CREATE_LOG"' EXIT
while true; do
    $LOCAL_PATH/../terraform/shard-core/create-shard-core-oracle.sh $1 2>&1 | tee "$CREATE_LOG"
    CREATE_RET=${PIPESTATUS[0]}
    [ $CREATE_RET -eq 0 ] && break
    # any other failure needs a person
    grep -q "Out of host capacity" "$CREATE_LOG" || break
    if [ $(( $(date +%s) + CAPACITY_RETRY_INTERVAL )) -gt $CAPACITY_DEADLINE ]; then
        echo "No host capacity for $SHARD_NAME in $ORACLE_REGION, and no time left to wait (CAPACITY_WAIT_HOURS=$CAPACITY_WAIT_HOURS)"
        break
    fi
    echo "No host capacity for $SHARD_NAME in $ORACLE_REGION, next try in $CAPACITY_RETRY_INTERVAL seconds"
    sleep $CAPACITY_RETRY_INTERVAL
done

if [ $CREATE_RET -eq 0 ]; then
    # finished building shard so write to shard create output
    echo "{\"StackId\":\"oracle/$SHARD_NAME\"}" >> $SHARD_CREATE_OUTPUT_FILE
    exit 0
else
    echo "Failed creating shard core"
    exit 2
fi