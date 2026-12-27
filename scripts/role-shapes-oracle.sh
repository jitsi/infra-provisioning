#!/bin/bash
#
# The OCI shape, OCPU count and memory each role's create/rotate script launches
# by default. Source this after the site's stack-env.sh and clouds/oracle.sh:
#
#   . scripts/role-shapes-oracle.sh
#   role_shape haproxy && echo "$SHAPE $OCPUS $MEMORY_IN_GBS"
#   role_shapes_json                  # every role in ROLE_SHAPE_ROLES, as a json list
#   role_shapes_json haproxy consul   # only these
#
# This is the one definition of those defaults outside the create/rotate scripts
# themselves. check-capacity-oracle.sh and deploy-nomad-ocular.sh both use it, so
# a capacity check by hand and the capacity metrics ask about the same shapes.

# roles role_shapes_json reports on; role_shape also accepts the aliases
# signal and core (shard) and nomad (nomad-pool)
ROLE_SHAPE_ROLES="consul shard haproxy nomad-pool coturn jvb jibri sip-jibri"

# set SHAPE, OCPUS and MEMORY_IN_GBS to the defaults for role $1, the way the
# role's create/rotate script does. Any of the three that is already set is
# kept, so the caller can override it. Returns 1 for an unknown role.
function role_shape() {
  case "$1" in
    consul)
      # terraform/consul-server/create-consul-server-oracle.sh
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_CONSUL_SHAPE"
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$OCPUS" ] && OCPUS=4
      else
        [ -z "$OCPUS" ] && OCPUS=2
      fi
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=16
      ;;
    shard|signal|core)
      # terraform/shard-core/create-shard-core-oracle.sh (VISITORS_FACTOR not applied)
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_SIGNAL_SHAPE"
      [ -z "$SHAPE" ] && SHAPE="$SHAPE_A_1"
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS="$SIGNAL_MEMORY_IN_GBS"
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=16
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$OCPUS" ] && OCPUS="$SIGNAL_OCPUS"
        [ -z "$OCPUS" ] && OCPUS=8
      elif [[ "$SHAPE" == "$SHAPE_A_2" ]]; then
        [ -z "$OCPUS" ] && [ -n "$SIGNAL_OCPUS" ] && OCPUS="$((SIGNAL_OCPUS/2))"
        [ -z "$OCPUS" ] && OCPUS=4
      else
        [ -z "$OCPUS" ] && OCPUS="$SIGNAL_OCPUS"
        [ -z "$OCPUS" ] && OCPUS=4
      fi
      ;;
    haproxy)
      # terraform/haproxy-shards/create-haproxy-stack-oracle.sh
      [ -z "$SHAPE" ] && SHAPE="$HAPROXY_SHAPE"
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_HAPROXY_SHAPE"
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$OCPUS" ] && OCPUS=4
      else
        [ -z "$OCPUS" ] && OCPUS=2
      fi
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=16
      ;;
    nomad-pool|nomad)
      # terraform/nomad-pool/create-nomad-pool-stack.sh
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_NOMAD_POOL_SHAPE"
      [ -z "$SHAPE" ] && SHAPE="$SHAPE_A_1"
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$OCPUS" ] && OCPUS=12
      else
        [ -z "$OCPUS" ] && OCPUS=6
      fi
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=64
      ;;
    coturn)
      # terraform/create-coturn-stack/create-coturn-stack-oracle.sh
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_COTURN_SHAPE"
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$OCPUS" ] && OCPUS=8
      else
        [ -z "$OCPUS" ] && OCPUS=4
      fi
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=16
      ;;
    jvb)
      # scripts/create-or-rotate-custom-jvb-oracle.sh
      [ -z "$SHAPE" ] && SHAPE="$JVB_SHAPE"
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_SHAPE"
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$OCPUS" ] && OCPUS=8
      else
        [ -z "$OCPUS" ] && OCPUS=4
      fi
      [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=12
      ;;
    jibri)
      # scripts/create-or-rotate-jibri-oracle.sh (java-jibri)
      [ -z "$SHAPE" ] && SHAPE="$JIBRI_SHAPE"
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_JIBRI_SHAPE"
      case "$SHAPE" in
        "$SHAPE_E_3") [ -z "$OCPUS" ] && OCPUS=4; [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=16 ;;
        "$SHAPE_E_6") [ -z "$OCPUS" ] && OCPUS=1; [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=8 ;;
        "$SHAPE_A_1") [ -z "$OCPUS" ] && OCPUS=4; [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=8 ;;
        *) [ -z "$OCPUS" ] && OCPUS=2; [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=8 ;;
      esac
      ;;
    sip-jibri)
      # scripts/create-or-rotate-jibri-oracle.sh (sip-jibri)
      [ -z "$SHAPE" ] && SHAPE="$SIP_JIBRI_SHAPE"
      [ -z "$SHAPE" ] && SHAPE="$DEFAULT_SIP_JIBRI_SHAPE"
      [ -z "$OCPUS" ] && OCPUS=8
      if [[ "$SHAPE" == "$SHAPE_A_1" ]]; then
        [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=8
      else
        [ -z "$MEMORY_IN_GBS" ] && MEMORY_IN_GBS=16
      fi
      ;;
    *)
      return 1
      ;;
  esac
  # the tests above leave a non-zero status behind whenever a value was already
  # set, which would end a caller running under set -e
  return 0
}

# print a json list with one {"role", "shape", "ocpus", "memory_gbs"} object for
# each role given, or for each role in ROLE_SHAPE_ROLES when none is given.
# Overrides in the caller's SHAPE, OCPUS and MEMORY_IN_GBS are ignored: each
# role gets its own defaults. An unknown role, or one with no shape in this
# environment, is left out.
function role_shapes_json() {
  local role roles="$*"
  [ -z "$roles" ] && roles="$ROLE_SHAPE_ROLES"
  for role in $roles; do
    (
      SHAPE=""
      OCPUS=""
      MEMORY_IN_GBS=""
      role_shape "$role" || exit 0
      [ -z "$SHAPE" ] && exit 0
      jq -nc --arg role "$role" --arg shape "$SHAPE" --arg ocpus "$OCPUS" --arg memory "$MEMORY_IN_GBS" \
        '{role: $role, shape: $shape,
          ocpus: (if $ocpus == "" then null else ($ocpus | tonumber) end),
          memory_gbs: (if $memory == "" then null else ($memory | tonumber) end)}'
    )
  done | jq -sc .
}
