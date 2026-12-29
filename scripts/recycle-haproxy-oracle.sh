#!/bin/bash

# recycle-haproxy-oracle.sh
# replace haproxies in an Oracle environment with fresh instances via scaling up
# the instance pool, reconfiguring to allow a remesh, then scaling back down
#
# Every haproxy pool in the environment is doubled in one step, so the scale up
# first checks that each of them is RUNNING at its full size and that OCI
# reports no shortage of host capacity for any of them (pool.py check_capacity;
# a report that cannot be read does not count), and resizes none if any check
# fails. A region with no capacity would otherwise leave the other
# regions doubled, with new haproxies in service, for as long as the shortage
# lasts. The waits on the pools time out for the same reason.
#   SKIP_CAPACITY_CHECK=true   scale up without the capacity check
#   CAPACITY_HEADROOM=<n>      spare instances of capacity each pool needs (default 2)
#   POOL_WAIT_TIMEOUT=<min>    minutes to wait for the pools to resize (default 20)

#IF THE CURRENT DIRECTORY HAS stack-env.sh THEN INCLUDE IT
[ -e ./stack-env.sh ] && . ./stack-env.sh

if [ -z "$ENVIRONMENT" ]; then
  echo "No ENVIRONMENT found. Exiting..."
  exit 203
fi

[ -e ./sites/$ENVIRONMENT/stack-env.sh ] && . ./sites/$ENVIRONMENT/stack-env.sh

LOCAL_PATH=$(realpath $(dirname "${BASH_SOURCE[0]}"))

# get ORACLE_REGIONS
. $LOCAL_PATH/../clouds/all.sh

echo "## recycle-haproxy-oracle: beginning"

if [  -z "$1" ]; then
  ANSIBLE_SSH_USER=$(whoami)
  echo "## recycle-haproxy-oracle: ansible SSH user is not defined. We use current user: $ANSIBLE_SSH_USER"
else
  ANSIBLE_SSH_USER=$1
  echo "## recycle-haproxy-oracle: run ansible as $ANSIBLE_SSH_USER"
fi

[ -z "$SHARD_ROLE" ] && SHARD_ROLE="haproxy"

[ -z "$BARON_URL" ] && BARON_URL="https://${ENVIRONMENT}-baron.${TOP_LEVEL_DNS_ZONE_NAME}"
[ -z "$BARON_TIMEOUT" ] && BARON_TIMEOUT=900
# a new haproxy starts with an empty stick table and fills it from its peers over several minutes
[ -z "$BARON_MAX_MISSING_ENTRIES" ] && BARON_MAX_MISSING_ENTRIES=5
BARON_HAPROXIES=0

# print "<haproxies configured> <haproxies compared> <split brains> <scrape time> <scrape interval>
# <shard/haproxy mismatches> <stick table entries missing> <conferences on multiple shards>
# <conferences on prosody but not on haproxies>"
function baron_status() {
  local health inconsistencies
  health=$(curl -s -m 10 "$BARON_URL/health") || return 1
  inconsistencies=$(curl -s -m 10 "$BARON_URL/inconsistencies") || return 1
  printf '%s\n%s\n' "$health" "$inconsistencies" | jq -r -s '
    .[0] as $h | .[1] as $i
    | def shard_issues(t): [$i.shard_inconsistencies[]? | select(.type == t)] | length;
    "\($h.configured_haproxies|length) \($i.summary.total_haproxies) \($i.summary.split_brain_count) \($i.timestamp|floor) \($i.summary.refresh_interval) \(shard_issues("shard_mismatch")) \($i.summary.missing_entry_count) \(shard_issues("duplicate_in_shards")) \(shard_issues("missing_from_stick_table"))"' 2>/dev/null
}

# wait up to $3 seconds for a baron scrape that started after $2 (epoch seconds), reached every
# haproxy, saw $1 haproxies (0 for any number) and found no split brains and at most
# $BARON_MAX_MISSING_ENTRIES stick table entries missing
function wait_for_baron() {
  local expected=$1 not_before=$2 deadline=$(( $(date +%s) + $3 ))
  local status configured responding split_brains scraped interval waiting=""
  local shard_mismatches missing_entries multiple_shards prosody_only
  [ "$expected" -gt 0 ] && waiting=" (waiting for $expected)"
  while true; do
    status=$(baron_status)
    if [[ "$status" =~ ^[0-9]+(\ [0-9]+){8}$ ]]; then
      read -r configured responding split_brains scraped interval shard_mismatches missing_entries multiple_shards prosody_only <<< "$status"
      echo "## baron: $responding of $configured haproxies responding$waiting, scraped $(( $(date +%s) - scraped ))s ago"
      echo "## baron: $split_brains split brains, $shard_mismatches shard/haproxy mismatches, $missing_entries stick table entries missing (at most $BARON_MAX_MISSING_ENTRIES allowed), $multiple_shards conferences on multiple shards, $prosody_only conferences on prosody but not on haproxies"
      if [ $(( scraped - interval )) -ge "$not_before" ] && [ "$responding" -eq "$configured" ] && [ "$split_brains" -eq 0 ] \
          && [ "$missing_entries" -le "$BARON_MAX_MISSING_ENTRIES" ] \
          && { [ "$expected" -eq 0 ] || [ "$configured" -eq "$expected" ]; }; then
        BARON_HAPROXIES=$configured
        return 0
      fi
    else
      echo "## baron: no usable answer from $BARON_URL"
    fi
    [ $(date +%s) -ge $deadline ] && return 1
    sleep 10
  done
}

# check the stick tables through baron; $1 is the number of haproxies it must see (0 for any)
function check_baron() {
  if [ "$SKIP_BARON_CHECK" == "true" ]; then
    echo "## recycle-haproxy-oracle: SKIP_BARON_CHECK is set, not checking the stick tables"
    return 0
  fi
  wait_for_baron "$1" "$2" "$3"
  if [ $? -gt 0 ]; then
    echo "## ERROR: baron at $BARON_URL does not show every haproxy responding with no split brains and at most $BARON_MAX_MISSING_ENTRIES stick table entries missing; set SKIP_BARON_CHECK=true to recycle without this check"
    return 1
  fi
}

function scale_up_haproxy_oracle() {
  echo -e "\n## recycle-haproxy-oracle: check the stick tables before scaling up"
  check_baron 0 $(( $(date +%s) - 60 )) 60 || return 1
  local haproxies_before=$BARON_HAPROXIES

  echo -e "\n## recycle-haproxy-oracle: double the size of all haproxy instance pools"
  ENVIRONMENT=$ENVIRONMENT ROLE=haproxy $LOCAL_PATH/pool.py double --wait
  if [ $? -gt 0 ]; then
    echo "## ERROR: the haproxy pools did not all double, see the pool.py lines above for which and why"
    return 1
  fi

  echo -e "\n## wait 90 seconds for ssh keys to get installed on new instances"
  sleep 90

  echo "## wait for all haproxy load balancers to report healthy"
  ENVIRONMENT=$ENVIRONMENT ROLE=haproxy $LOCAL_PATH/pool.py lb_health --timeout 20
  POOL_RET=$?
  if [ $POOL_RET -gt 0 ]; then
    echo "## reload-haproxy: at least one haproxy load balancer failed to go healthy, EXITING WITHOUT SETTING HEALTHY"
    exit 1
  fi

  echo -e "\n## recycle-haproxy-oracle: wait for baron to scrape the new haproxies and for their stick tables to fill"
  check_baron $(( 2 * haproxies_before )) $(date +%s) $BARON_TIMEOUT || return 1
}

function scale_down_haproxy_oracle() {
  echo -e "\n## recycle-haproxy-oracle: get list of IPs of instances to detach"
  DETACHABLE_IPS=$(ENVIRONMENT=$ENVIRONMENT MINIMUM_POOL_SIZE=2 ROLE=haproxy $LOCAL_PATH/pool.py halve --onlyip | grep -Ewo '([0-9]{1,3}\.){3}[0-9]{1,3}' | paste -sd' ' -)
  if [ -z "$DETACHABLE_IPS" ]; then
    echo "## ERROR: No IPs found to detach, something went wrong..."
    return 2
  fi

  echo -e "\n## recycle-haproxy-oracle: shelling into detachable instances at ${DETACHABLE_IPS} and setting them unhealthy"
  for IP in $DETACHABLE_IPS; do
    timeout 20 ssh -n -o StrictHostKeyChecking=no -F $LOCAL_PATH/../config/ssh.config $ANSIBLE_SSH_USER@$IP 'echo "up false" | sudo tee /etc/haproxy/maps/up.map;echo "clear map /etc/haproxy/maps/up.map" | sudo socat /var/run/haproxy/admin.sock stdio'
  done

  echo -e "\n## recycle-haproxy-oracle: wait for load balancers health checks to see old haproxies as unhealthy"
  sleep 60

  echo -e "\n## recycle-haproxy-oracle: shelling into detachable instances at ${DETACHABLE_IPS} and shutting down consul cleanly"
  for IP in $DETACHABLE_IPS; do
    timeout 20 ssh -n -o StrictHostKeyChecking=no -F $LOCAL_PATH/../config/ssh.config $ANSIBLE_SSH_USER@$IP "sudo service consul stop"
  done

  echo -e "\n## recycle-haproxy-oracle: halve the size of all haproxy instance pools"
  ENVIRONMENT=$ENVIRONMENT MINIMUM_POOL_SIZE=2 ROLE=haproxy $LOCAL_PATH/pool.py halve --wait
  if [ $? -gt 0 ]; then
    echo "## ERROR: the haproxy pools did not all settle after the scale down, see the pool.py lines above"
    return 1
  fi

}

echo -e "\n## recycle-haproxy-oracle: recycling pools in ${ENVIRONMENT}. current inventory:"
ENVIRONMENT=$ENVIRONMENT ROLE=haproxy $LOCAL_PATH/pool.py inventory

RET_SCALE_UP=0
RET_SCALE_DOWN=0

if [ "$SCALE_DOWN_ONLY" == "true" ]; then
  echo "## recycle-haproxy-oracle: skipping scale up"
  echo -e "\n## recycle-haproxy-oracle: check the stick tables before scaling down"
  check_baron 0 $(( $(date +%s) - 60 )) 60
  RET_SCALE_UP=$?
  BARON_HAPROXIES=0
else
  echo "## recycle-haproxy-oracle: scaling up"
  scale_up_haproxy_oracle
  RET_SCALE_UP=$?
  if [ $RET_SCALE_UP -gt 0 ]; then
    echo -e "\n## ERROR: RECYCLE FAILED TO SCALE UP"
  fi
fi

if [ "$SCALE_UP_ONLY" != "true" ] && [ $RET_SCALE_UP -eq 0 ]; then
  echo -e "\n## recycle-haproxy-oracle: scaling down"
  HAPROXIES_AFTER=$(( BARON_HAPROXIES / 2 ))
  scale_down_haproxy_oracle
  RET_SCALE_DOWN=$?
  if [ $RET_SCALE_DOWN -gt 0 ]; then
    echo -e "## ERROR: RECYCLE FAILED TO SCALE DOWN"
  else
    echo -e "\n## recycle-haproxy-oracle: wait for baron to scrape the remaining haproxies"
    if [ "$SKIP_BARON_CHECK" != "true" ] && ! wait_for_baron $HAPROXIES_AFTER $(date +%s) $BARON_TIMEOUT; then
      echo "## WARNING: the recycle completed, but baron at $BARON_URL does not show every haproxy responding with no split brains and at most $BARON_MAX_MISSING_ENTRIES stick table entries missing"
    fi
  fi
fi

if [ "$SCALE_UP_ONLY" == "true" ]; then
  echo -e "\n## recycle-haproxy-oracle: skipped scale down - complete with SCALE_DOWN_ONLY=true"
fi

echo "## recycle-haproxy-oracle: finished scaling, pool inventory is now:"
ENVIRONMENT=$ENVIRONMENT ROLE=haproxy $LOCAL_PATH/pool.py inventory

echo "## recycle-haproxy-oracle completed"

if [ $RET_SCALE_UP -gt 0 ] || [ $RET_SCALE_DOWN -gt 0 ]; then
  echo "## recycle-haproxy-oracle encountered one or more ERROR conditions"
  exit 5 
fi
