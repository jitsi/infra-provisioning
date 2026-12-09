# nomad customizations

# with no overrides, provision based on the variables below using default_provision
# default_provision takes the following variables ANSIBLE_PLAYBOOK, ANSIBLE_VARS and HOST_ROLE (defaults to $SHARD_ROLE)
export ANSIBLE_PLAYBOOK="nomad-client.yml"

. /usr/local/bin/oracle_cache.sh
[ -z "$CACHE_PATH" ] && CACHE_PATH=$(ls /tmp/oracle_cache-*)
export POOL_TYPE_TAG="pool_type"
export POOL_TYPE=$(cat $CACHE_PATH | jq -r --arg POOL_TYPE_TAG "$POOL_TYPE_TAG" ".[\"$POOL_TYPE_TAG\"]")
if [[ "$POOL_TYPE" == "null" ]]; then
    export POOL_TYPE=
fi
[ -z "$POOL_TYPE" ] && POOL_TYPE="general"
export HOST_ROLE="nomadp"
export ANSIBLE_VARS="hcv_environment=$ENVIRONMENT cloud_name=$CLOUD_NAME cloud_provider=oracle oracle_region=$ORACLE_REGION region=$ORACLE_REGION nomad_pool_type=$POOL_TYPE"

# A pool created with POOL_USE_EIP=true gets the EIP library in its user-data, a primary VNIC on
# the public subnet and a secondary VNIC on the NAT subnet. Before provisioning, attach to the
# primary VNIC a RESERVED public IP whose jitsi.shard-role tag equals the pool type, the way coturn
# does, so the address (and the DNS record pointing at it) survives instance replacement. When no
# reserved IP is free, eip_assign falls back to an ephemeral one. Nomad's meta.public_ip then
# carries the attached address. Without the EIP library loaded, the pool boots as before.
function nomad_eip_provision() {
  configure_primary_source_routing
  default_provision
}

function nomad_eip_main() {
  [ -z "$CLEAN_CREDENTIALS" ] && CLEAN_CREDENTIALS="true"
  local status_code=0
  eip_assign || status_code=1
  if [ "$CLEAN_CREDENTIALS" == "true" ]; then
    clean_credentials
  fi
  return $status_code
}

if type eip_assign > /dev/null 2>&1; then
  export PUBLIC_IP_ROLE="$POOL_TYPE"
  export PROVISION_COMMAND="nomad_eip_provision"
  export MAIN_COMMAND="nomad_eip_main"
fi
