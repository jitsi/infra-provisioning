#!/bin/bash

# Prints the clouds from CLOUDS that are in ORACLE_REGION, separated by spaces.
# Prints an empty line when none is.
#
# The region comes from the cloud file, not from the cloud name: some clouds are
# named after a short region alias, for example ap-se-2-peer1 for ap-southeast-2.

if [ -z "$ORACLE_REGION" ]; then
    echo "No ORACLE_REGION found. Exiting..." >&2
    exit 1
fi

if [ -z "$CLOUDS" ]; then
    echo "No CLOUDS found. Exiting..." >&2
    exit 1
fi

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

MATCHING_CLOUDS=()
for CLOUD in $CLOUDS; do
    CLOUD_FILE="$LOCAL_PATH/../clouds/$CLOUD.sh"
    if [ ! -f "$CLOUD_FILE" ]; then
        echo "No cloud file $CLOUD_FILE found. Exiting..." >&2
        exit 1
    fi
    # unset first, so a cloud file that sets no region does not match by inheriting ours
    CLOUD_ORACLE_REGION=$(unset ORACLE_REGION; . "$CLOUD_FILE" >&2; echo "$ORACLE_REGION")
    [ "$CLOUD_ORACLE_REGION" == "$ORACLE_REGION" ] && MATCHING_CLOUDS+=("$CLOUD")
done

echo "${MATCHING_CLOUDS[*]}"
