#!/bin/bash

set +x

# make sure NVM is setup correctly
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"  # This loads nvm

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

echo "## starting synthetic-dialin-test.sh"

if [ -z "$SELENIUM_HUB_URL" ]; then
    echo "## No SELENIUM_HUB_URL found. Exiting..."
    exit 2
fi

if [ -z "$ENVIRONMENT" ]; then
  echo "## No ENVIRONMENT found. Exiting..."
  exit 2
fi

. $LOCAL_PATH/../clouds/all.sh
. $LOCAL_PATH/../clouds/oracle.sh
[ -e $LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh ] && . $LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh

VAULT_KEY="$ENVIRONMENT/asap/dial-in-tests"

# login to vault to fetch the keypair
. $LOCAL_PATH/vault-login.sh

DATA_PATH="./keypair.json"
# fetch the keypair from vault
set +x
vault kv get -format=json -mount=secret $VAULT_KEY | jq -r '.data.data' > $DATA_PATH

JAAS_JWT_KID="$(jq -r '.key_id // empty' $DATA_PATH 2>/dev/null)"

# Without the keypair the tests cannot authenticate and fail for reasons unrelated to dial-in.
# Exit before the failure metric is emitted, so a vault problem fails the build without paging.
if [ -z "$JAAS_JWT_KID" ]; then
  echo "Failed to fetch the keypair from vault ($VAULT_KEY), see the vault output above. Retry will fix this once vault is healthy. Exiting..."
  rm -f $DATA_PATH
  exit 1
fi

JAAS_SIGNING_KEY_FILE=$(realpath "./jaas.key")

echo "Using JAAS_SIGNING_KEY_FILE: $JAAS_SIGNING_KEY_FILE"

jq -r '.private_key' $DATA_PATH | sed 's/\\n/\n/g' > $JAAS_SIGNING_KEY_FILE

ASAP_TOKEN="$(jq -r '.asap_token' $DATA_PATH)"
ASAP_COOKIE="$(jq -r '.asap_cookie' $DATA_PATH)"
USERNAME="$(jq -r '.username' $DATA_PATH)"
PASSWORD="$(jq -r '.password' $DATA_PATH)"

rm $DATA_PATH

[ -z "$CLOUDWATCH_NAMESPACE" ] && CLOUDWATCH_NAMESPACE="Video"
[ -z "$CLOUDWATCH_DIMENSIONS" ] && CLOUDWATCH_DIMENSIONS="Environment=${ENVIRONMENT}"
[ -z "$CLOUDWATCH_REGION" ] && CLOUDWATCH_REGION="us-west-2"

SUCCESS=0

TEST_OUTPUT_LOG_JAAS_US="test_log_US-jaas.txt"
TEST_OUTPUT_LOG_JAAS_EU="test_log_EU-jaas.txt"
TEST_OUTPUT_LOG_8x8_US="test_log_US-8x8.txt"
TEST_OUTPUT_LOG_8x8_EU="test_log_EU-8x8.txt"
ACCOUNT_ID_US="2916850"
ACCOUNT_ID_EU="2697050"

TOKEN_8X8=$(curl -s --location "${SSO_URL}" \
            --header 'Content-Type: application/x-www-form-urlencoded' \
            --header "Authorization: Basic ${ASAP_TOKEN}" \
            --header "Cookie: ${ASAP_COOKIE}" \
            --data-urlencode 'grant_type=password' \
            --data-urlencode 'scope=any' \
            --data-urlencode "password=${PASSWORD}" \
            --data-urlencode "username=${USERNAME}" | jq -r '.access_token')

JITSI_TOKEN=$(curl -s --location "${JITSI_TOKEN_SERVICE_URL}" \
            --header "Authorization: Bearer ${TOKEN_8X8}" \
            --header 'Content-Type: application/json'| jq -r '.token')

function doTest {
  ACC_ID=$1
  API_KEY=$2
  RULE_ID=$3
  ADDR=$4
  REF_IP=$5
  LOG_FILE=$6
  TEST_VIA_8x8=$7

  # Absolute - TESTS_DIR is set below, once, regardless of whether tests/ ends up being the CWD
  # npm run is invoked from (see the tests/package.json note there).
  TEST_TO_RUN="$TESTS_DIR/specs/jaas/dial/dialin.spec.ts"
  TEST_JAAS_TENANT=$(echo "$JAAS_JWT_KID" | cut -f1 -d"/")

  if [[ "$TEST_VIA_8x8" == "true" ]]; then
    # Let's create the conference mapper entry for this test
    export ROOM_NAME="${DIAL_IN_TEST_ROOM_NAME_PREFIX}$(( (RANDOM % 400) + 1 ))"
    curl -s -o /dev/null -X POST --location "${CONFERENCE_MAPPER_URL}/url/" \
      --header "Authorization: Bearer ${TOKEN_8X8}" \
      --header 'Content-Type: application/json' \
      --data-raw "{\"url\":\"${ROOM_NAME}\"}"
      JWT_ACCESS_TOKEN=$JITSI_TOKEN
      TEST_TO_RUN="$TESTS_DIR/specs/misc/dialIn.spec.ts"
      # The spec skips all its tests, and still passes, when JaaS is configured. Without a tenant it is not.
      TEST_JAAS_TENANT=""
      ADDR="${ADDR}/jitsi"
  fi

  REMOTE_RESOURCE_PATH='/usr/share/jitsi-meet-torture/resources' \
    GRID_HOST_URL=${SELENIUM_HUB_URL} \
    HEADLESS=true \
    DIAL_IN_REST_URL="https://api.voximplant.com/platform_api/StartScenarios/?account_id=${ACC_ID}&api_key=${API_KEY}&reference_ip=${REF_IP}&rule_id=${RULE_ID}&script_custom_data=%7B%22pin%22%3A%22{0}%22%7D" \
    EXPECTATIONS="$EXPECTATIONS_FILE" \
    JWT_PRIVATE_KEY_PATH=$JAAS_SIGNING_KEY_FILE \
    JWT_KID=$JAAS_JWT_KID \
    JAAS_TENANT=$TEST_JAAS_TENANT \
    JWT_ACCESS_TOKEN=$JWT_ACCESS_TOKEN \
    ROOM_NAME_PREFIX="synthetic_" \
    BASE_URL=https://${ADDR}/ \
  npm run test-grid-single -- "${TEST_TO_RUN}" | tee -a ${LOG_FILE}

  return ${PIPESTATUS[0]}
}

function getRegionalIP {
  REGION=$1
  dig +short "$ENVIRONMENT-$REGION-haproxy.$ORACLE_DNS_ZONE_NAME" | tail -1
}

cd ../jitsi-meet
CURRENT_COMMIT=$(git log -1 --format="%H")
echo "jitsi-meet commit is at ${CURRENT_COMMIT}"

# Absolute, and computed once before the conditional cd below - see the tests/package.json note
# there. Everything under tests/ (specs, expectations.json) is addressed via this from here on.
TESTS_DIR="$(pwd)/tests"

rm -rf test-results1 test-results2 test-results3 test-results4 test-results5 test-results6 test-results7 test-results8
rm -f $TEST_OUTPUT_LOG_US
rm -f $TEST_OUTPUT_LOG_EU

nvm install
nvm use

echo "node version:$(node -v)"
echo "npm version:$(npm -v)"

# tests/ has its own package.json (only the wdio-side runtime dependencies) on newer jitsi-meet
# checkouts - installing there instead of at the jitsi-meet root is far smaller/faster than the
# full monorepo install. Fall back to installing at the jitsi-meet root for older checkouts that
# don't have it yet.
UP=""
if [ -f tests/package.json ]; then
  cd tests
  UP="../"
fi

npm install
if [ $? -ne 0 ]; then
	echo "Failure to install dependencies, retry will fix this"
 	exit 1;
fi

# Absolute, since this is read by whatever directory `npm run test-grid-single` happens to be
# invoked from (jitsi-meet/ or jitsi-meet/tests/, depending on which one above) - see the note at
# the top of jitsi-meet's tests/env.example.
EXPECTATIONS_FILE="$TESTS_DIR/expectations.json"
cat << EOF > "$EXPECTATIONS_FILE"
{
  "dialIn": {
    "enabled": true,
    "moreNumbersPage": false
  },
  "moderation": {
    "autoModerator": true
  }
}
EOF

echo "------------------------------------------------------------------------"
echo "--------TESTING in US vox account via JaaS (team-us@jitsi.org)-------------------"
echo "------------------------------------------------------------------------"
echo ""
doTest "$ACCOUNT_ID_US" "${VOX_API_KEY_US}" "400932" "$DOMAIN" "$(getRegionalIP "us-phoenix-1")" $TEST_OUTPUT_LOG_JAAS_US "false"
SUCCESS=$?
mv test-results ${UP}test-results1

# Only actually fail on two consecutive failures
if [[ $SUCCESS -ne 0 ]]; then
  echo "Waiting for 120 seconds..."
  sleep 120
  doTest "$ACCOUNT_ID_US" "${VOX_API_KEY_US}" "400932" "$DOMAIN" "$(getRegionalIP "us-phoenix-1")" $TEST_OUTPUT_LOG_JAAS_US "false"
  SUCCESS=$?
  mv test-results ${UP}test-results2
fi

if [[ $SUCCESS == 0 ]]; then
  FAILED_VALUE=0
else
  FAILED_VALUE=1
  echo "------------------------------------------------------------------------"
  echo "--------FAILURE in US vox account via JaaS (team-us@jitsi.org)-------------------"
  echo "------------------------------------------------------------------------"
  echo ""
fi

# Now let's test EU if US is successful
if [[ $FAILED_VALUE == 0 ]]; then
    echo "------------------------------------------------------------------------"
    echo "-----------TESTING in EU vox account via JaaS (team@jitsi.org)-------------------"
    echo "------------------------------------------------------------------------"
    echo ""
    doTest "$ACCOUNT_ID_EU" "${VOX_API_KEY_EU}" "3460923" "frankfurt.$DOMAIN" "$(getRegionalIP "eu-frankfurt-1")" $TEST_OUTPUT_LOG_JAAS_EU "false"
    SUCCESS=$?
    mv test-results ${UP}test-results3

    # Only actually fail on two consecutive failures
    if [[ $SUCCESS -ne 0 ]]; then
	    echo "Waiting for 90 seconds..."
        sleep 90
        doTest "$ACCOUNT_ID_EU" "${VOX_API_KEY_EU}" "3460923" "frankfurt.$DOMAIN" "$(getRegionalIP "eu-frankfurt-1")" $TEST_OUTPUT_LOG_JAAS_EU "false"
        SUCCESS=$?
        mv test-results ${UP}test-results4
    fi

    if [[ $SUCCESS == 0 ]]; then
        FAILED_VALUE=0
    else
        FAILED_VALUE=1

        echo "------------------------------------------------------------------------"
        echo "-----------FAILURE in EU vox account via JaaS (team@jitsi.org)-------------------"
        echo "------------------------------------------------------------------------"
        echo ""
    fi
fi

JAAS_FAILED_VALUE=$FAILED_VALUE

echo "------------------------------------------------------------------------"
echo "--------TESTING in US vox account via 8x8 (team-us@jitsi.org)-------------------"
echo "------------------------------------------------------------------------"
echo ""

doTest "$ACCOUNT_ID_US" "${VOX_API_KEY_US}" "400932" "$DOMAIN" "$(getRegionalIP "us-phoenix-1")" $TEST_OUTPUT_LOG_8x8_US "true"
SUCCESS=$?
mv test-results ${UP}test-results5

# Only actually fail on two consecutive failures
if [[ $SUCCESS -ne 0 ]]; then
  echo "Waiting for 120 seconds..."
  sleep 120
  doTest "$ACCOUNT_ID_US" "${VOX_API_KEY_US}" "400932" "$DOMAIN" "$(getRegionalIP "us-phoenix-1")" $TEST_OUTPUT_LOG_8x8_US "true"
  SUCCESS=$?
  mv test-results ${UP}test-results6
fi

if [[ $SUCCESS == 0 ]]; then
  FAILED_VALUE=0
else
  FAILED_VALUE=1
  echo "------------------------------------------------------------------------"
  echo "--------FAILURE in US vox account via 8x8 (team-us@jitsi.org)-------------------"
  echo "------------------------------------------------------------------------"
  echo ""
fi

# Now let's test EU if US is successful
if [[ $FAILED_VALUE == 0 ]]; then
    echo "------------------------------------------------------------------------"
    echo "-----------TESTING in EU vox account via 8x8 (team@jitsi.org)-------------------"
    echo "------------------------------------------------------------------------"
    echo ""
    doTest "$ACCOUNT_ID_EU" "${VOX_API_KEY_EU}" "3460923" "frankfurt.$DOMAIN" "$(getRegionalIP "eu-frankfurt-1")" $TEST_OUTPUT_LOG_8x8_EU "true"
    SUCCESS=$?
    mv test-results ${UP}test-results7

    # Only actually fail on two consecutive failures
    if [[ $SUCCESS -ne 0 ]]; then
	    echo "Waiting for 90 seconds..."
        sleep 90
        doTest "$ACCOUNT_ID_EU" "${VOX_API_KEY_EU}" "3460923" "frankfurt.$DOMAIN" "$(getRegionalIP "eu-frankfurt-1")" $TEST_OUTPUT_LOG_8x8_EU "true"
        SUCCESS=$?
        mv test-results ${UP}test-results8
    fi

    if [[ $SUCCESS == 0 ]]; then
        FAILED_VALUE=0
    else
        FAILED_VALUE=1

        echo "------------------------------------------------------------------------"
        echo "-----------FAILURE in EU vox account via 8x8 (team@jitsi.org)-------------------"
        echo "------------------------------------------------------------------------"
        echo ""
    fi
fi

# a failure on either path pages and fails the build
if [[ $JAAS_FAILED_VALUE == 1 ]]; then
  FAILED_VALUE=1
fi
SUCCESS=$FAILED_VALUE

rm $JAAS_SIGNING_KEY_FILE

# When tests ran from tests/ (one directory deeper than jitsi-meet/, see UP above), copy the logs
# up to jitsi-meet/ (checkLogs below still reads its own copy from here) so the Jenkinsfile's
# archiveArtifacts still finds them at the jitsi-meet/test_log_*.txt paths it expects. Done
# unconditionally, before the early `exit 0` on success below, since archiveArtifacts runs on
# every build regardless of outcome.
[ -n "$UP" ] && cp test_log_*.txt ${UP} 2>/dev/null || true

# uncomment to disable paging; or set ENABLE_PAGE to default to "false" in the jenkins job configuraiton
# ENABLE_PAGE="false"

# emit metrics to statsd on telegraf to send to prometheus
if [[ "$ENABLE_PAGE" != "true" ]]; then
  echo "PAGING DISABLED - emitting negative 1"
  echo -n "jitsi.jigasi.dialin.test.failure:-1|g|#test_env:prod-8x8" | nc -4u -w1 ops-prod-jenkins-internal.oracle.infra.jitsi.net 8125
else
  echo "here we page"
  echo -n "jitsi.jigasi.dialin.test.failure:${FAILED_VALUE}|g|#test_env:prod-8x8" | nc -4u -w1 ops-prod-jenkins-internal.oracle.infra.jitsi.net 8125
fi

if [[ $SUCCESS == 0 ]]; then
  exit 0
fi

echo "------------------------------------------------------------------------"
echo "-----------------------FAILURE CAUSE------------------------------------"
echo "------------------------------------------------------------------------"
echo ""

function print_shutdown_instructions() {
  echo "Check the voximplant log which is that jigasi (search for 'username = ') and ssh and check its logs."
  echo "You can also check the calls of that jigasi here https://manage.voximplant.com/application/4252352/calls"
  echo "by selecting for rules 'confmap-prod' and for a number like 'prod-8x8_us-west-2_19_102' and if all"
  echo "latest calls or most of them you see had Failed, then put that jigasi in graceful shutdown so it is"
  echo "not used anymore by executing /usr/share/jigasi/graceful_shutdown.sh as root."
  echo "The script will continue its execution till there are no conferences (can be few hours) and there will"
  echo "be a dump so we can check it later."
  echo ""
  echo "If anything goes wrong with the steps above page damencho."
}

function print_vox_log() {
  LOG_FILE=$1

  if [ ! -f $LOG_FILE ]; then
      return;
  fi

  ACC_ID=$2
  API_KEY=$3

  echo ""
  HISTORY_ID=`cat ${LOG_FILE} | grep dial-in.test.call_session_history_id | cut -d ":" -f2-`
  for id in $HISTORY_ID; do
    echo "Voximplant log START ********* $id"
      LOG_FILE_URL=`curl --silent "https://api.voximplant.com/platform_api/GetCallHistory/?account_id=${ACC_ID}&call_session_history_id=${id}&api_key=${API_KEY}" | jq --raw-output '.result[0].log_file_url'`
      curl -s $LOG_FILE_URL;
      echo "Voximplant log END *************************************************************"
  done
}

function checkLogs() {
  LOG_FILE=$1

  if [ ! -f $LOG_FILE ]; then
      return;
  fi

  ACC_ID=$2
  API_KEY=$3

  if grep -q dial-in.test.no-pin ${LOG_FILE}; then
    echo "No pin was found for the conference."
      echo "Page Cluj or ask in meeting HQ room in VOD - it can be a deployment of the conference mapper at this moment".
  elif grep -q dial-in.test.restAPI.request.fail ${LOG_FILE}; then
    echo "Executing voximplant REST API fails, the failure code is visible in the console log above."
      echo "Check voximplant status page https://status.voximplant.com/ for outage of the API."
      echo "If problem persists after retrying in few minutes - send an email to support@voximplant.com and notify NOC they have a direct contact to page vox."
  elif grep -q dial-in.test.jigasi.participant.no.join.for ${LOG_FILE}; then
    echo "Jigasi did not join the call for some reason look at the voximplant log below:"
    echo "- it can be conference mapper returning error, then page Cluj"
      echo "- it can be the password service/(conference check url), then page Cluj ^"
      echo "- it can be the jigasi selector. If jigasi selector is returning 504 or other error means there is no healthy jigasi or we cannot choose any, page Aaron."
    echo ""
    echo "- or it can be that jigasi instance having problems"
    print_shutdown_instructions
  elif grep -q dial-in.test.jigasi.participant.no.audio.after.join.for ${LOG_FILE}; then
    echo "Problem establishing the jingle call media path."
      print_shutdown_instructions
  else
    echo "We haven't seen this, if retry is not fixing the problem and you cannot figure it out, page damencho."
  fi

  print_vox_log $LOG_FILE $ACC_ID $API_KEY
}

checkLogs $TEST_OUTPUT_LOG_JAAS_US $ACCOUNT_ID_US $VOX_API_KEY_US
checkLogs $TEST_OUTPUT_LOG_JAAS_EU $ACCOUNT_ID_EU $VOX_API_KEY_EU
checkLogs $TEST_OUTPUT_LOG_8x8_US $ACCOUNT_ID_US $VOX_API_KEY_US
checkLogs $TEST_OUTPUT_LOG_8x8_EU $ACCOUNT_ID_EU $VOX_API_KEY_EU

echo ""
echo "------------------------------------------------------------------------"
echo "------------------------------------------------------------------------"

exit $SUCCESS

