#!/bin/bash
set -e

if [ -z "$ENVIRONMENT" ]; then
    echo "No ENVIRONMENT set, exiting"
    exit 2
fi

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

[ -e "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh" ] && . "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh"

[ -e "$LOCAL_PATH/../clouds/all.sh" ] && . "$LOCAL_PATH/../clouds/all.sh"

if [ -z "$ORACLE_REGION" ]; then
    echo "No ORACLE_REGION set, exiting"
    exit 2
fi

if [ -z "$COMPARTMENT_OCID" ]; then
    echo "No COMPARTMENT_OCID found in environment, exiting"
    exit 2
fi

[ -z "$LOCAL_REGION" ] && LOCAL_REGION="$OCI_LOCAL_REGION"
[ -z "$LOCAL_REGION" ] && LOCAL_REGION="us-phoenix-1"

if [ -z "$NOMAD_ADDR" ]; then
    export NOMAD_ADDR="https://$ENVIRONMENT-$LOCAL_REGION-nomad.$TOP_LEVEL_DNS_ZONE_NAME"
fi

NOMAD_JOB_PATH="$LOCAL_PATH/../nomad"
NOMAD_DC="$ENVIRONMENT-$ORACLE_REGION"

export NOMAD_VAR_environment="$ENVIRONMENT"
export NOMAD_VAR_oracle_region="$ORACLE_REGION"
export NOMAD_VAR_compartment_ocid="$COMPARTMENT_OCID"

# OCI host capacity metrics. Capacity belongs to the region, not the environment,
# so one environment per region collects it: set OCULAR_CAPACITY_ENABLED=true in
# that site's stack-env.sh. The shapes reported are the ones each role's
# create/rotate script launches by default; OCULAR_CAPACITY_ROLES narrows the
# list of roles (default: every role in role-shapes-oracle.sh).
[ -z "$OCULAR_CAPACITY_ENABLED" ] && OCULAR_CAPACITY_ENABLED="false"
if [ "$OCULAR_CAPACITY_ENABLED" == "true" ]; then
    . "$LOCAL_PATH/../clouds/oracle.sh" || true
    . "$LOCAL_PATH/role-shapes-oracle.sh"
    OCULAR_CAPACITY_SHAPES="$(role_shapes_json $OCULAR_CAPACITY_ROLES)"
    if [ -z "$OCULAR_CAPACITY_SHAPES" ] || [ "$OCULAR_CAPACITY_SHAPES" == "[]" ]; then
        echo "OCULAR_CAPACITY_ENABLED is true but no role shapes resolved for $ENVIRONMENT, exiting"
        exit 2
    fi
    export NOMAD_VAR_capacity_enabled="true"
    export NOMAD_VAR_capacity_shapes="$OCULAR_CAPACITY_SHAPES"
fi

JOB_NAME="ocular-$ORACLE_REGION"

sed -e "s/\[JOB_NAME\]/$JOB_NAME/" "$NOMAD_JOB_PATH/ocular.hcl" | nomad job run -var="dc=$NOMAD_DC" -
exit $?
