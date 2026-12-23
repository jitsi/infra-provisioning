#!/bin/bash

# Deploys the publish-only RTMPS receiver (nomad/rtmp-receiver.hcl) to one region of the
# environment that hosts it, e.g.
#   ENVIRONMENT=<env> ORACLE_REGION=<region> scripts/deploy-nomad-rtmp-receiver.sh
#
# Runs on the general pool, behind the TCP listener of its private load balancer
# (NOMAD_PRIVATE_RTMP_PORT in terraform/nomad-pool/create-nomad-pool-stack.sh).
#
# The site's stack-env.sh sets RTMP_RECEIVER_SOURCE_ENVIRONMENTS (the publishing environments) and
# RTMP_RECEIVER_CERTIFICATE_NAME (the certificate under secret/ssl/ in vault).
#
# Each environment in RTMP_RECEIVER_SOURCE_ENVIRONMENTS gets one publish user, named after the
# environment and limited to the "<environment>/" path prefix. Its password lives in one place: the
# live_streaming_url field of the environment's validation-tests entry in vault
# (secret/<environment>/asap/validation-tests), which scripts/validate-shard.sh hands to the
# live-streaming test. The URL must have the form
#   rtmps://<host>:<port>/<environment>/<name>?user=<environment>&pass=<password>
# Only the sha256 hash of the password reaches Nomad.

if [ -z "$ENVIRONMENT" ]; then
    echo "No ENVIRONMENT set, exiting"
    exit 2
fi

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

# The caller's list wins over the site's, so a rollout can start with one source environment.
CALLER_SOURCE_ENVIRONMENTS="$RTMP_RECEIVER_SOURCE_ENVIRONMENTS"
[ -e "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh" ] && . "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh"
[ -n "$CALLER_SOURCE_ENVIRONMENTS" ] && RTMP_RECEIVER_SOURCE_ENVIRONMENTS="$CALLER_SOURCE_ENVIRONMENTS"

[ -e "$LOCAL_PATH/../clouds/all.sh" ] && . "$LOCAL_PATH/../clouds/all.sh"
[ -e "$LOCAL_PATH/../clouds/oracle.sh" ] && . "$LOCAL_PATH/../clouds/oracle.sh"

if [ -z "$ORACLE_REGION" ]; then
    echo "No ORACLE_REGION set, exiting"
    exit 2
fi

[ -z "$LOCAL_REGION" ] && LOCAL_REGION="$OCI_LOCAL_REGION"
[ -z "$LOCAL_REGION" ] && LOCAL_REGION="$ORACLE_REGION"

if [ -z "$NOMAD_ADDR" ]; then
    export NOMAD_ADDR="https://$ENVIRONMENT-$LOCAL_REGION-nomad.$TOP_LEVEL_DNS_ZONE_NAME"
fi

if [ -z "$RTMP_RECEIVER_SOURCE_ENVIRONMENTS" ]; then
    echo "No RTMP_RECEIVER_SOURCE_ENVIRONMENTS set, exiting"
    exit 2
fi

if [ -z "$RTMP_RECEIVER_CERTIFICATE_NAME" ]; then
    echo "No RTMP_RECEIVER_CERTIFICATE_NAME set, exiting"
    exit 2
fi

# A password shorter than this is refused: the hash is unsalted, so only a long random password
# keeps it from being guessed by anyone who can read the job. Letters and digits only, so the URL
# needs no escaping.
MIN_PASSWORD_LENGTH=32

VAR_FILE_DIR="$(mktemp -d)"
trap 'rm -rf "$VAR_FILE_DIR"' EXIT
VAR_FILE="$VAR_FILE_DIR/rtmp-receiver.vars.json"

# no output for the vault contents, and fail if a vault read fails
set +x
. $LOCAL_PATH/vault-login.sh
set -e
set -o pipefail

PUBLISHERS="{}"
for SOURCE_ENVIRONMENT in $RTMP_RECEIVER_SOURCE_ENVIRONMENTS; do
    VAULT_KEY="$SOURCE_ENVIRONMENT/asap/validation-tests"
    URL="$(vault kv get -format=json -mount=secret "$VAULT_KEY" | jq -r '.data.data.live_streaming_url // empty')"
    URL_PATTERN="^rtmps://[^/?]+/${SOURCE_ENVIRONMENT}/[A-Za-z0-9_.-]+\\?user=${SOURCE_ENVIRONMENT}&pass=([A-Za-z0-9]{${MIN_PASSWORD_LENGTH},})\$"
    if [[ ! "$URL" =~ $URL_PATTERN ]]; then
        echo "live_streaming_url in secret/$VAULT_KEY is missing or not rtmps://<host>:<port>/$SOURCE_ENVIRONMENT/<name>?user=$SOURCE_ENVIRONMENT&pass=<at least $MIN_PASSWORD_LENGTH letters and digits>, exiting"
        exit 4
    fi
    PASSWORD="${BASH_REMATCH[1]}"
    # mediamtx's sha256: format is the base64 of the raw digest
    PASS_HASH="sha256:$(printf '%s' "$PASSWORD" | openssl dgst -sha256 -binary | base64)"
    PUBLISHERS="$(echo "$PUBLISHERS" | jq -c --arg env "$SOURCE_ENVIRONMENT" --arg hash "$PASS_HASH" '.[$env] = {pass_hash: $hash}')"
done
unset PASSWORD URL

jq -n --argjson publishers "$PUBLISHERS" '{publishers: $publishers}' > "$VAR_FILE"
set +e
set -x

[ -n "$RTMP_RECEIVER_VERSION" ] && export NOMAD_VAR_mediamtx_version="$RTMP_RECEIVER_VERSION"
export NOMAD_VAR_ssl_cert_name="$RTMP_RECEIVER_CERTIFICATE_NAME"
# mediamtx must listen on the port the load balancer forwards to (terraform/nomad-pool).
[ "${NOMAD_PRIVATE_RTMP_PORT:-0}" -gt 0 ] && export NOMAD_VAR_rtmps_port="$NOMAD_PRIVATE_RTMP_PORT"

NOMAD_JOB_PATH="$LOCAL_PATH/../nomad"
NOMAD_DC="$ENVIRONMENT-$ORACLE_REGION"
JOB_NAME="rtmp-receiver-$ORACLE_REGION"

sed -e "s/\[JOB_NAME\]/$JOB_NAME/" "$NOMAD_JOB_PATH/rtmp-receiver.hcl" | nomad job run -var="dc=$NOMAD_DC" -var-file="$VAR_FILE" -
RET=$?
if [ $RET -ne 0 ]; then
    echo "Failed to run nomad rtmp-receiver job, exiting"
    exit 5
fi
