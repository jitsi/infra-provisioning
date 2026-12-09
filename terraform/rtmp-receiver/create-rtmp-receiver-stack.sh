#!/usr/bin/env bash
set -x

# Creates or updates the network pieces of the publish-only RTMPS receiver (see rtmp-receiver.tf)
# in one region of the environment that hosts it, e.g.
#   ENVIRONMENT=ops-prod ORACLE_REGION=us-phoenix-1 terraform/rtmp-receiver/create-rtmp-receiver-stack.sh
#
# The NSG sources are looked up live from the NAT gateways of RTMP_RECEIVER_SOURCE_ENVIRONMENTS
# (scripts/rtmp-receiver-source-ips.sh); re-run this after a source environment gains a region.
# Run scripts/deploy-nomad-rtmp-receiver.sh afterwards so mediamtx's per-user ips match.

#IF THE CURRENT DIRECTORY HAS stack-env.sh THEN INCLUDE IT
[ -e ./stack-env.sh ] && . ./stack-env.sh

if [ -z "$ENVIRONMENT" ]; then
  echo "No ENVIRONMENT found. Exiting..."
  exit 203
fi

[ -e ./sites/$ENVIRONMENT/stack-env.sh ] && . ./sites/$ENVIRONMENT/stack-env.sh

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

[ -e "$LOCAL_PATH/../../clouds/all.sh" ] && . $LOCAL_PATH/../../clouds/all.sh
[ -e "$LOCAL_PATH/../../clouds/oracle.sh" ] && . $LOCAL_PATH/../../clouds/oracle.sh

if [ -z "$ORACLE_REGION" ]; then
  echo "No ORACLE_REGION found. Exiting..."
  exit 203
fi

ORACLE_CLOUD_NAME="$ORACLE_REGION-$ENVIRONMENT-oracle"
[ -e "$LOCAL_PATH/../../clouds/${ORACLE_CLOUD_NAME}.sh" ] && . $LOCAL_PATH/../../clouds/${ORACLE_CLOUD_NAME}.sh

[ -z "$RESOURCE_NAME_ROOT" ] && RESOURCE_NAME_ROOT="$ENVIRONMENT-$ORACLE_REGION-rtmp-receiver"
VCN_NAME="$ORACLE_REGION-$ENVIRONMENT-vcn"

# Matches what scripts/create-oracle-cname-stack.sh points to with UNIQUE_ID=rtmp-receiver and
# PUBLIC_FLAG=true, so rtmp-receiver.$TOP_LEVEL_DNS_ZONE_NAME can CNAME to it and the
# star.$TOP_LEVEL_DNS_ZONE_NAME certificate matches the name the Jibris connect to.
[ -z "$DNS_ZONE_NAME" ] && DNS_ZONE_NAME="$DEFAULT_DNS_ZONE_NAME"
[ -z "$DNS_NAME" ] && DNS_NAME="$RESOURCE_NAME_ROOT.$DNS_ZONE_NAME"

[ -z "$RTMP_RECEIVER_SOURCE_ENVIRONMENTS" ] && RTMP_RECEIVER_SOURCE_ENVIRONMENTS="stage-8x8 prod-8x8"

SOURCE_IPS="$($LOCAL_PATH/../../scripts/rtmp-receiver-source-ips.sh $RTMP_RECEIVER_SOURCE_ENVIRONMENTS)"
if [ $? -ne 0 ] || [ -z "$SOURCE_IPS" ]; then
  echo "Failed to look up the Jibri egress addresses. Exiting..."
  exit 2
fi
echo "Allowing RTMPS from:"
echo "$SOURCE_IPS"
INGRESS_CIDRS="$(echo "$SOURCE_IPS" | awk '{print $3 "/32"}' | sort -u | jq -R . | jq -s -c .)"

[ -z "$S3_PROFILE" ] && S3_PROFILE="oracle"
[ -z "$S3_STATE_BUCKET" ] && S3_STATE_BUCKET="tf-state-$ENVIRONMENT"
[ -z "$S3_ENDPOINT" ] && S3_ENDPOINT="https://$ORACLE_S3_NAMESPACE.compat.objectstorage.$ORACLE_REGION.oraclecloud.com"
[ -z "$S3_STATE_KEY" ] && S3_STATE_KEY="$ENVIRONMENT/rtmp-receiver/terraform.tfstate"

TERRAFORM_MAJOR_VERSION=$(terraform -v | head -1  | awk '{print $2}' | cut -d'.' -f1)
TF_GLOBALS_CHDIR=
if [[ "$TERRAFORM_MAJOR_VERSION" == "v1" ]]; then
  TF_GLOBALS_CHDIR="-chdir=$LOCAL_PATH"
  TF_POST_PARAMS=
else
  TF_POST_PARAMS="$LOCAL_PATH"
fi

# The —reconfigure option disregards any existing configuration, preventing migration of any existing state
terraform $TF_GLOBALS_CHDIR init \
  -backend-config="bucket=$S3_STATE_BUCKET" \
  -backend-config="key=$S3_STATE_KEY" \
  -backend-config="region=$ORACLE_REGION" \
  -backend-config="profile=$S3_PROFILE" \
  -backend-config="endpoint=$S3_ENDPOINT" \
  -reconfigure $TF_POST_PARAMS

# Defaults to a plan: pass ACTION=apply to change anything.
[ -z "$ACTION" ] && ACTION="plan"

if [[ "$ACTION" == "apply" ]]; then
  ACTION_POST_PARAMS="-auto-approve"
fi
if [[ "$ACTION" == "import" ]]; then
  ACTION_POST_PARAMS="$1 $2"
fi

terraform $TF_GLOBALS_CHDIR $ACTION \
  -var="oracle_region=$ORACLE_REGION" \
  -var="tenancy_ocid=$TENANCY_OCID" \
  -var="compartment_ocid=$COMPARTMENT_OCID" \
  -var="vcn_name=$VCN_NAME" \
  -var="resource_name_root=$RESOURCE_NAME_ROOT" \
  -var="environment=$ENVIRONMENT" \
  -var="environment_type=$ENVIRONMENT_TYPE" \
  -var="tag_namespace=$TAG_NAMESPACE" \
  -var="ingress_cidrs=$INGRESS_CIDRS" \
  -var="dns_zone_name=$DNS_ZONE_NAME" \
  -var="dns_name=$DNS_NAME" \
  -var="dns_compartment_ocid=$TENANCY_OCID" \
  $ACTION_POST_PARAMS $TF_POST_PARAMS
