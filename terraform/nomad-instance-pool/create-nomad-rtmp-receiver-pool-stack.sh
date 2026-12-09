#!/usr/bin/env bash
set -x
unset SSH_USER

# A one-node Nomad pool for the publish-only RTMPS receiver (nomad/rtmp-receiver.hcl). The node
# boots with the reserved public IP that terraform/rtmp-receiver created (tagged
# jitsi.shard-role=rtmp-receiver) and carries that stack's NSG, which opens 1935 to the Jibri
# egress addresses only. Create terraform/rtmp-receiver first, in the same ENVIRONMENT and
# ORACLE_REGION.

if [ -z "$ENVIRONMENT" ]; then
  echo "No ENVIRONMENT provided or found.  Exiting ..."
  exit 201
fi

if [ -z "$ORACLE_REGION" ]; then
  echo "No ORACLE_REGION found. Exiting..."
  exit 203
fi

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

[ -e "$LOCAL_PATH/../../sites/$ENVIRONMENT/stack-env.sh" ] && . "$LOCAL_PATH/../../sites/$ENVIRONMENT/stack-env.sh"

[ -z "$POOL_TYPE" ] && export POOL_TYPE="rtmp-receiver"
[ -z "$SHAPE" ] && export SHAPE="VM.Standard.A1.Flex"
[ -z "$OCPUS" ] && export OCPUS="1"
[ -z "$MEMORY_IN_GBS" ] && export MEMORY_IN_GBS="6"
[ -z "$DISK_IN_GBS" ] && export DISK_IN_GBS="50"
[ -z "$INSTANCE_POOL_SIZE" ] && export INSTANCE_POOL_SIZE="1"
export POOL_USE_EIP="true"
export POOL_PUBLIC="false"

RTMP_RECEIVER_NSG_NAME="$ENVIRONMENT-$ORACLE_REGION-rtmp-receiver-SecurityGroup"
if [ -z "$EXTRA_SECURITY_GROUP_IDS" ]; then
  RTMP_RECEIVER_NSG_ID="$(oci network nsg list --region "$ORACLE_REGION" --compartment-id "$COMPARTMENT_OCID" --display-name "$RTMP_RECEIVER_NSG_NAME" --lifecycle-state AVAILABLE --all | jq -r '.data[0].id // empty')"
  if [ -z "$RTMP_RECEIVER_NSG_ID" ]; then
    echo "No NSG $RTMP_RECEIVER_NSG_NAME found; create terraform/rtmp-receiver first. Exiting..."
    exit 2
  fi
  export EXTRA_SECURITY_GROUP_IDS="[\"$RTMP_RECEIVER_NSG_ID\"]"
fi

$LOCAL_PATH/create-nomad-instance-pool-stack.sh $@
