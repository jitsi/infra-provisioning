#!/bin/bash
#
# Show OCI compute capacity for a role's default shape across every region in
# an environment, per availability domain and fault domain.
#
#   ENVIRONMENT=prod-8x8 scripts/check-capacity-oracle.sh consul
#   ENVIRONMENT=prod-8x8 ORACLE_REGION=sa-saopaulo-1 scripts/check-capacity-oracle.sh shard
#   ENVIRONMENT=prod-8x8 scripts/check-capacity-oracle.sh shard --watch 300
#
# The role picks SHAPE, OCPUS and MEMORY_IN_GBS exactly as the matching
# create/rotate script would, from the site's stack-env.sh and clouds/oracle.sh.
# Any of SHAPE, OCPUS or MEMORY_IN_GBS set in the environment overrides the
# role default, so a hypothetical shape can be checked without a role:
#
#   ENVIRONMENT=prod-8x8 SHAPE=VM.Standard.E5.Flex OCPUS=4 MEMORY_IN_GBS=16 scripts/check-capacity-oracle.sh
#
# Options:
#   --watch SECONDS   repeat until interrupted, printing a timestamp each pass
#   --json            raw per-fault-domain json instead of the compact table
#   --full            one line per fault domain instead of one per AD

for arg in "$@"; do
  if [ "$arg" == "-h" ] || [ "$arg" == "--help" ]; then
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
  fi
done

# IF THE CURRENT DIRECTORY HAS stack-env.sh THEN INCLUDE IT
[ -e ./stack-env.sh ] && . ./stack-env.sh

if [ -z "$ENVIRONMENT" ]; then
  echo "## ERROR: check-capacity-oracle must have ENVIRONMENT set; exiting..."
  exit 2
fi

LOCAL_PATH=$(realpath $(dirname "${BASH_SOURCE[0]}"))

[ -e "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh" ] && . "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh"
[ -e "$LOCAL_PATH/../clouds/all.sh" ] && . "$LOCAL_PATH/../clouds/all.sh"
[ -e "$LOCAL_PATH/../clouds/oracle.sh" ] && . "$LOCAL_PATH/../clouds/oracle.sh"

ROLE=""
WATCH=""
OUTPUT_ARGS=(--compact)
while [ $# -gt 0 ]; do
  case "$1" in
    --watch) WATCH="$2"; shift 2 ;;
    --json) OUTPUT_ARGS=(--json); shift ;;
    --full) OUTPUT_ARGS=(); shift ;;
    *) ROLE="$1"; shift ;;
  esac
done

# resolve the role's default shape and size the way its create/rotate script does;
# explicit SHAPE/OCPUS/MEMORY_IN_GBS from the caller always win
. "$LOCAL_PATH/role-shapes-oracle.sh"

if [ -z "$ROLE" ]; then
  if [ -z "$SHAPE" ]; then
    echo "## ERROR: give a role (consul, shard, haproxy, nomad-pool, coturn, jvb, jibri, sip-jibri) or set SHAPE; exiting..."
    exit 2
  fi
elif ! role_shape "$ROLE"; then
  echo "## ERROR: unknown role '$ROLE'; known roles: consul, shard, haproxy, nomad-pool, coturn, jvb, jibri, sip-jibri"
  exit 2
fi

if [ -z "$SHAPE" ]; then
  echo "## ERROR: no default shape resolved for role '$ROLE' in $ENVIRONMENT; set SHAPE explicitly"
  exit 2
fi

SHAPE_CONFIG_ARGS=()
[ -n "$OCPUS" ] && SHAPE_CONFIG_ARGS+=(--ocpus "$OCPUS")
[ -n "$MEMORY_IN_GBS" ] && SHAPE_CONFIG_ARGS+=(--memory-in-gbs "$MEMORY_IN_GBS")

REGION_ARGS=()
for r in $ORACLE_REGION $ORACLE_REGIONS_OVERRIDE; do
  REGION_ARGS+=(--region "$r")
done

# oci_capacity.py resolves the environment's regions from sites/$ENVIRONMENT/stack-env.sh
# relative to the working directory, so run it from the repo root
cd "$LOCAL_PATH/.." || exit 1

run_once() {
  echo "# $ENVIRONMENT ${ROLE:-shape} $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  "$LOCAL_PATH/oci_capacity.py" --environment "$ENVIRONMENT" list_compute_capacity \
    "${REGION_ARGS[@]}" --shape "$SHAPE" "${SHAPE_CONFIG_ARGS[@]}" "${OUTPUT_ARGS[@]}"
}

if [ -z "$WATCH" ]; then
  run_once
  exit $?
fi

while true; do
  run_once
  echo
  sleep "$WATCH"
done
