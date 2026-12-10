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
# primary VNIC the RESERVED public IP whose jitsi.shard-role tag equals the pool type, the way coturn
# does, so the address (and the DNS record pointing at it) survives instance replacement. Nomad's
# meta.public_ip then carries the attached address. Without the EIP library loaded, the pool boots
# as before.
#
# Unlike coturn's eip_assign, there is no fallback to an ephemeral IP. A pool like this exists to be
# reached at one fixed address: a node on any other address would take the service while DNS still
# points at the reserved IP. So a node that finds the reserved IP still held, by a node that has not
# gone yet, keeps retrying for NOMAD_EIP_RESERVED_IP_RETRIES attempts (10 s apart, about 15 minutes
# by default) and then fails its boot; the footer then terminates it and the pool starts another.
function nomad_eip_provision() {
  configure_primary_source_routing
  default_provision
}

function nomad_eip_assign_reserved() {
  [ -z "$NOMAD_EIP_RESERVED_IP_RETRIES" ] && NOMAD_EIP_RESERVED_IP_RETRIES=90
  [ -z "$EIP_SECONDARY_IP_RETRIES" ] && EIP_SECONDARY_IP_RETRIES=30
  local status_code=0
  (retry check_secondary_ip $EIP_SECONDARY_IP_RETRIES) || return 1
  # the OCI API is only reachable through the NAT subnet until the public IP is attached
  switch_to_secondary_vnic || status_code=1
  if [ $status_code -eq 0 ]; then
    retry assign_reserved_public_ip $NOMAD_EIP_RESERVED_IP_RETRIES || status_code=1
  fi
  switch_to_primary_vnic || status_code=1
  if [ $status_code -ne 0 ]; then
    echo "No reserved public IP with shard-role $PUBLIC_IP_ROLE could be attached" > $tmp_msg_file
  fi
  return $status_code
}

function nomad_eip_main() {
  [ -z "$CLEAN_CREDENTIALS" ] && CLEAN_CREDENTIALS="true"
  local status_code=0
  nomad_eip_assign_reserved || status_code=1
  if [ $status_code -eq 0 ]; then
    (retry add_ip_tags && retry $PROVISION_COMMAND) || status_code=1
  fi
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
