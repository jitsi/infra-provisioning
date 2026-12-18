#!/bin/bash

# run on an oracle instance: the metadata service lags a tag update

EXPECTED_GIT_BRANCH="$1"
TRIES="${2:-60}"
DELAY="${3:-5}"

if [ -z "$EXPECTED_GIT_BRANCH" ]; then
  echo "usage: $0 <git_branch> [tries] [delay]"
  exit 2
fi

for i in $(seq 1 "$TRIES"); do
  GIT_BRANCH=$(curl -s http://169.254.169.254/opc/v1/instance/ | jq -r '.definedTags.jitsi.git_branch // empty')
  if [ "$GIT_BRANCH" == "$EXPECTED_GIT_BRANCH" ]; then
    echo "$(hostname): instance metadata git_branch is $GIT_BRANCH after $i checks"
    exit 0
  fi
  sleep "$DELAY"
done

echo "$(hostname): instance metadata git_branch is ${GIT_BRANCH:-unset}, expected $EXPECTED_GIT_BRANCH"
exit 1
