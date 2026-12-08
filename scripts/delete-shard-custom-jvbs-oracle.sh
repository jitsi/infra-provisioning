#!/bin/bash
set -x #echo on

#IF THE CURRENT DIRECTORY HAS stack-env.sh THEN INCLUDE IT
[ -e ./stack-env.sh ] && . ./stack-env.sh

if [ -z "$ENVIRONMENT" ]; then
  echo "No ENVIRONMENT found. Exiting..."
  exit 203
fi

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

[ -e ./sites/$ENVIRONMENT/stack-env.sh ] && . ./sites/$ENVIRONMENT/stack-env.sh

if [ -z "$SHARD" ]; then
  echo "No SHARD found.  Exiting..."
  exit 210
fi

if [ -z "$AUTOSCALER_URL" ]; then
  echo "No AUTOSCALER_URL provided or found. Exiting.. "
  exit 212
fi

if [ -z "$JWT_ENV_FILE" ]; then 
  if [ -z "$SIDECAR_ENV_VARIABLES" ]; then
    echo "No SIDECAR_ENV_VARIABLES provided or found. Exiting.. "
    exit 211
  fi

  JWT_ENV_FILE="/etc/jitsi/autoscaler-sidecar/$SIDECAR_ENV_VARIABLES"
fi

[ -z "$TOKEN" ] && TOKEN=$(JWT_ENV_FILE=$JWT_ENV_FILE /opt/jitsi/jitsi-autoscaler-sidecar/scripts/jwt.sh)

[ -z "$SHARD_CORE_CLOUD_PROVIDER" ] && SHARD_CORE_CLOUD_PROVIDER="aws"

if [ -z "$ORACLE_REGION" ]; then
  if [[ "$SHARD_CORE_CLOUD_PROVIDER" == "aws" ]]; then
    # Extract EC2_REGION from the shard name and use it to get the ORACLE_REGION
    EC2_REGION=$($LOCAL_PATH/shard.py  --shard_region --environment=$ENVIRONMENT --shard=$SHARD)
    #pull in AWS region-specific variables, including ORACLE_REGION
    [ -e "$LOCAL_PATH/../regions/${EC2_REGION}.sh" ] && . "$LOCAL_PATH/../regions/${EC2_REGION}.sh"
  fi
  if [[ "$SHARD_CORE_CLOUD_PROVIDER" == "oracle" ]]; then
    ORACLE_REGION=$($LOCAL_PATH/shard.py  --shard_region --environment=$ENVIRONMENT --shard=$SHARD --oracle)
  fi
  if [[ "$SHARD_CORE_CLOUD_PROVIDER" == "nomad" ]]; then
    ORACLE_REGION=$($LOCAL_PATH/shard.py  --shard_region --environment=$ENVIRONMENT --shard=$SHARD --oracle)
  fi
fi

if [ -z "$ORACLE_REGION" ]; then
  echo "No ORACLE_REGION found.  Exiting..."
  exit 1
fi

#pull in cloud-specific variables, e.g. tenancy
[ -e "$LOCAL_PATH/../clouds/all.sh" ] && . "$LOCAL_PATH/../clouds/all.sh"
[ -e "$LOCAL_PATH/../clouds/oracle.sh" ] && . "$LOCAL_PATH/../clouds/oracle.sh"

ORACLE_CLOUD_NAME="$ORACLE_REGION-$ENVIRONMENT-oracle"
[ -e "$LOCAL_PATH/../clouds/${ORACLE_CLOUD_NAME}.sh" ] && . $LOCAL_PATH/../clouds/"${ORACLE_CLOUD_NAME}".sh

[ -z "$GROUP_NAME" ] && GROUP_NAME="$SHARD-JVBCustomGroup"
[ -z "$INSTANCE_CONFIG_NAME" ] && INSTANCE_CONFIG_NAME="$SHARD-JVBInstanceConfig"

function findGroup() {
  instanceGroupGetResponse=$(curl -s -w "\n %{http_code}" -X GET \
    "$AUTOSCALER_URL"/groups/"$GROUP_NAME" \
    -H "Authorization: Bearer $TOKEN")

  getGroupHttpCode=$(tail -n1 <<<"$instanceGroupGetResponse" | sed 's/[^0-9]*//g') # get the last line
  instanceGroupDetails=$(sed '$ d' <<<"$instanceGroupGetResponse")                 # get all but the last line which contains the status code
}

echo "Retrieve instance group details for group $GROUP_NAME"
findGroup
if [ "$getGroupHttpCode" == 404 ]; then
  echo "No group $GROUP_NAME found at $AUTOSCALER_URL. Trying local autoscaler"
  export AUTOSCALER_URL="https://${ENVIRONMENT}-${ORACLE_REGION}-autoscaler.${TOP_LEVEL_DNS_ZONE_NAME}"
  findGroup
  if [ "$getGroupHttpCode" == 404 ]; then
    echo "No group $GROUP_NAME found at $AUTOSCALER_URL. Skipping autoscaler cleanup"
    GROUP_NOT_FOUND=true
  elif [ "$getGroupHttpCode" == 000 ]; then
    echo "Local autoscaler not present for $GROUP_NAME. Skipping autoscaler cleanup"
    GROUP_NOT_FOUND=true
  elif [ "$getGroupHttpCode" == 200 ]; then
    echo "Group $GROUP_NAME was found in the autoscaler"
    export CLOUD_PROVIDER="$(echo "$instanceGroupDetails" | jq -r ."instanceGroup.cloud")"
  fi
elif [ "$getGroupHttpCode" == 200 ]; then
  echo "Group $GROUP_NAME was found in the autoScaler"
  export CLOUD_PROVIDER="$(echo "$instanceGroupDetails" | jq -r ."instanceGroup.cloud")"
fi

export GROUP_NAME
export ORACLE_REGION
export TYPE="JVB"
export TOKEN
export MIN_DESIRED=0
export MAX_DESIRED=0
export DESIRED_COUNT=0


function delGroup() {
  # Delete the group
  ##################################
  echo "Deleting the group $GROUP_NAME"
  groupDeleteResponse=$(curl -s -w "\n %{http_code}" -X DELETE \
        "$AUTOSCALER_URL"/groups/"$GROUP_NAME" \
        -H "Authorization: Bearer $TOKEN")

  GROUP_REPORT_STATUS_CODE=$(tail -n1 <<<"$groupDeleteResponse" | sed 's/[^0-9]*//g') # get the last line
  GROUP_REPORT_VALUE=$(sed '$ d' <<<"$groupDeleteResponse")                 # get all but the last line which contains the status code

  if [ "$GROUP_REPORT_STATUS_CODE" == 200 ]; then
    echo "Successfully deleted the group $GROUP_NAME"
    return 0
  else
    echo "Failed deleting the group $GROUP_NAME. Returning"
    echo "Autoscaler response: $(sed '$ d' <<<"$groupDeleteResponse")"
    return 222
  fi  
}



if [ "$GROUP_NOT_FOUND" != "true" ]; then
  # Scale down JVB custom group to 0
  ##################################
  $LOCAL_PATH/custom-autoscaler-update-desired-values.sh
  RESULT=$?

  if [ "$RESULT" -eq 0 ]; then
    # Wait a while until the JVBs gracefully terminate
    ##################################
    export EXPECTED_COUNT=0
    export CHECK_SCALE_UP="false"
    $LOCAL_PATH/check-jvb-count-custom-autoscaler-oracle.sh

    # Force terminate remaining instances if there are any left
    ##################################
    echo "Force terminating remaining instances on group $GROUP_NAME, if any"
    instanceGroupGetResponse=$(curl -s -w "\n %{http_code}" -X GET \
          "$AUTOSCALER_URL"/groups/"$GROUP_NAME"/report \
          -H "Authorization: Bearer $TOKEN")

    GROUP_REPORT_STATUS_CODE=$(tail -n1 <<<"$instanceGroupGetResponse" | sed 's/[^0-9]*//g') # get the last line
    GROUP_REPORT_VALUE=$(sed '$ d' <<<"$instanceGroupGetResponse")                 # get all but the last line which contains the status code

    if [ "$GROUP_REPORT_STATUS_CODE" == 200 ]; then
      GROUP_REPORT_INSTANCES="$(echo "$GROUP_REPORT_VALUE" | jq '.groupReport.instances | map(select(.cloudStatus!="SHUTDOWN"))')"
      INSTANCES=$(echo "$GROUP_REPORT_INSTANCES" | jq -r '.[].instanceId')
      for INSTANCE_ID in $INSTANCES; do
        if (echo "$INSTANCE_ID" | grep -q "/dispatch-"); then
          echo "Terminating nomad instance $INSTANCE_ID"
          $LOCAL_PATH/nomad.sh job stop -purge $INSTANCE_ID
        else
          echo "Terminating JVB instance $INSTANCE_ID"
          oci --region $ORACLE_REGION compute instance terminate --force --instance-id $INSTANCE_ID
        fi
      done
    else
      echo "Failed to get remaining group report instances. Please retry the script"
      echo "Autoscaler response: $(sed '$ d' <<<"$instanceGroupGetResponse")"
      exit 220
    fi

    DELETE_FAILED=true
  # by default retry for up to 6 hours
    DELETE_RETRIES=180 # 30 retries in an hour (every 2 mins), 6 hours
    DELETE_RETRY=0
    while $DELETE_FAILED; do
      delGroup
      if [ $? -eq 0 ]; then
        DELETE_FAILED=false
      else
        DELETE_RETRY=$((DELETE_RETRY+1))
        if [[ $DELETE_RETRY -gt $DELETE_RETRIES ]]; then
          echo "Retries exhausted, failed to delete many times"
          DELETE_FAILED=false
        else
          # failed, but within our retry limit so sleep and try again in 5 mins
          sleep 120
        fi
      fi
    done
  elif [ "$RESULT" -eq 230 ]; then
    echo "Group $GROUP_NAME not found, but continuing to check if there are remaining instance configurations to be deleted"
  elif [ "$RESULT" -gt 0 ]; then
    echo "Failed setting min=max=desired=0 on the group $GROUP_NAME. Exiting.."
    exit 221
  fi
fi

# Delete instance configuration(s) for that shard
##################################
if [[ "$CLOUD_PROVIDER" == "oracle" ]]; then
  $LOCAL_PATH/../terraform/create-jvb-instance-configuration/delete-jvb-instance-configuration.sh
fi

# Terraform only knows the pool's first instance configuration. Every rotation
# (create-or-rotate-custom-jvb-oracle.sh) creates another one named
# "$SHARD-JVBInstanceConfig-<timestamp>" and never deletes the one it replaces,
# so delete every configuration still tagged with this pool. The shard tag is
# the full pool name, so the configurations of other pools are not matched.
#
# This also runs when the autoscaler group was not found, so re-running the job
# for a pool whose group is already gone still deletes its configurations.
#
# A failed list or delete does not stop the rest of the teardown, but the script
# exits non-zero at the end so the job does not report success with
# configurations left behind.
INSTANCE_CONFIG_CLEANUP_FAILED=false
if [[ "$CLOUD_PROVIDER" == "oracle" ]] || [[ "$GROUP_NOT_FOUND" == "true" ]]; then
  if [ -z "$COMPARTMENT_OCID" ] || [ -z "$TAG_NAMESPACE" ]; then
    echo "Cannot list instance configurations of $SHARD: COMPARTMENT_OCID or TAG_NAMESPACE is not set"
    INSTANCE_CONFIG_CLEANUP_FAILED=true
  elif ! INSTANCE_CONFIGURATIONS_JSON=$(oci compute-management instance-configuration list --region "$ORACLE_REGION" -c "$COMPARTMENT_OCID" --all \
      --query 'data[?"defined-tags".'\"$TAG_NAMESPACE\"'."shard" == `'"$SHARD"'`]'); then
    echo "Failed to list instance configurations of $SHARD in $ORACLE_REGION; they were not deleted"
    INSTANCE_CONFIG_CLEANUP_FAILED=true
  else
    # oci prints nothing on stdout when the query matches no configuration
    INSTANCE_CONFIGURATIONS=$(echo "${INSTANCE_CONFIGURATIONS_JSON:-[]}" | jq -r '.[].id')
    [ -z "$INSTANCE_CONFIGURATIONS" ] && echo "No instance configurations of $SHARD left in $ORACLE_REGION"
    for INSTANCE_CONFIGURATION_ID in $INSTANCE_CONFIGURATIONS; do
      echo "Deleting instance configuration $INSTANCE_CONFIGURATION_ID"
      if ! oci compute-management instance-configuration delete --instance-configuration-id "$INSTANCE_CONFIGURATION_ID" --region "$ORACLE_REGION" --force; then
        echo "Failed to delete instance configuration $INSTANCE_CONFIGURATION_ID"
        INSTANCE_CONFIG_CLEANUP_FAILED=true
      fi
    done
  fi
fi

# Purge the nomad-orchestrated JVB parameterized parent job and any leftover
# dispatch children.
#
# The autoscaler group teardown above only scales the group to 0, terminates the
# instances the group still reports, and deletes the group. It never removes the
# parameterized parent job that deploy-nomad-jvb.sh registered as "jvb-$SHARD",
# so each release otherwise leaves its parent behind permanently.
#
# Gated on CLOUD_PROVIDER (read from the autoscaler group's instanceGroup.cloud
# above) so this only runs for nomad-dispatched pools. VM-based pools (oracle/aws)
# have no nomad parent and would otherwise hit an unreachable nomad endpoint. If
# the group was not found, CLOUD_PROVIDER is unset and this is skipped; that orphan
# case is handled by the standalone nomad-side cleanup, not this path.
#
# On nomad 1.9.7 purging a parameterized parent does NOT stop its running child
# dispatches, so the children must be purged explicitly first.
if [[ "$CLOUD_PROVIDER" == "nomad" ]]; then
  PARENT_JOB="jvb-$SHARD"
  if ENVIRONMENT="$ENVIRONMENT" $LOCAL_PATH/nomad.sh job status "$PARENT_JOB" >/dev/null 2>&1; then
    echo "Purging nomad JVB parent job $PARENT_JOB and any child dispatches"
    CHILD_DISPATCHES=$(ENVIRONMENT="$ENVIRONMENT" $LOCAL_PATH/nomad.sh operator api "/v1/jobs?prefix=${PARENT_JOB}" \
      | jq -r --arg p "$PARENT_JOB" '.[] | select(.ParentID==$p) | .ID')
    for CHILD in $CHILD_DISPATCHES; do
      echo "Purging child dispatch $CHILD"
      ENVIRONMENT="$ENVIRONMENT" $LOCAL_PATH/nomad.sh job stop -purge "$CHILD"
    done
    echo "Purging parent job $PARENT_JOB"
    ENVIRONMENT="$ENVIRONMENT" $LOCAL_PATH/nomad.sh job stop -purge "$PARENT_JOB"
  else
    echo "No nomad JVB parent job $PARENT_JOB found, skipping nomad parent purge"
  fi
fi

if [ "$INSTANCE_CONFIG_CLEANUP_FAILED" == "true" ]; then
  echo "Some instance configurations of $SHARD were not deleted, see the errors above"
  exit 224
fi
