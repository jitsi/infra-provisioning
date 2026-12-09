#!/bin/bash

# Deploys the publish-only RTMPS receiver (nomad/rtmp-receiver.hcl) to one region of the
# environment that hosts it, e.g.
#   ENVIRONMENT=ops-prod ORACLE_REGION=us-phoenix-1 scripts/deploy-nomad-rtmp-receiver.sh
#
# Needs the rtmp-receiver Nomad pool there (terraform/rtmp-receiver, then
# terraform/nomad-instance-pool/create-nomad-rtmp-receiver-pool-stack.sh).
#
# Each environment in RTMP_RECEIVER_SOURCE_ENVIRONMENTS gets one publish user, named after the
# environment, limited to the "<environment>/" path prefix and to the environment's Jibri NAT
# gateway addresses (scripts/rtmp-receiver-source-ips.sh). Its password lives in one place: the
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

[ -e "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh" ] && . "$LOCAL_PATH/../sites/$ENVIRONMENT/stack-env.sh"

[ -e "$LOCAL_PATH/../clouds/all.sh" ] && . "$LOCAL_PATH/../clouds/all.sh"
[ -e "$LOCAL_PATH/../clouds/oracle.sh" ] && . "$LOCAL_PATH/../clouds/oracle.sh"

if [ -z "$ORACLE_REGION" ]; then
    echo "No ORACLE_REGION set, exiting"
    exit 2
fi

[ -z "$LOCAL_REGION" ] && LOCAL_REGION="$OCI_LOCAL_REGION"
[ -z "$LOCAL_REGION" ] && LOCAL_REGION="us-phoenix-1"

if [ -z "$NOMAD_ADDR" ]; then
    export NOMAD_ADDR="https://$ENVIRONMENT-$LOCAL_REGION-nomad.$TOP_LEVEL_DNS_ZONE_NAME"
fi

[ -z "$RTMP_RECEIVER_SOURCE_ENVIRONMENTS" ] && RTMP_RECEIVER_SOURCE_ENVIRONMENTS="stage-8x8 prod-8x8"

# A password shorter than this is refused: the hash is unsalted, so only a long random password
# keeps it from being guessed by anyone who can read the job. Letters and digits only, so the URL
# needs no escaping.
MIN_PASSWORD_LENGTH=32

SOURCE_IPS="$($LOCAL_PATH/rtmp-receiver-source-ips.sh $RTMP_RECEIVER_SOURCE_ENVIRONMENTS)"
if [ $? -ne 0 ] || [ -z "$SOURCE_IPS" ]; then
    echo "Failed to look up the Jibri egress addresses, exiting"
    exit 3
fi
echo "Publish sources:"
echo "$SOURCE_IPS"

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
    IPS="$(echo "$SOURCE_IPS" | awk -v env="$SOURCE_ENVIRONMENT" '$1 == env {print $3 "/32"}' | sort -u | jq -R . | jq -s -c .)"
    PUBLISHERS="$(echo "$PUBLISHERS" | jq -c --arg env "$SOURCE_ENVIRONMENT" --arg hash "$PASS_HASH" --argjson ips "$IPS" '.[$env] = {pass_hash: $hash, ips: $ips}')"
done
unset PASSWORD URL

jq -n --argjson publishers "$PUBLISHERS" '{publishers: $publishers}' > "$VAR_FILE"
set +e
set -x

[ -n "$RTMP_RECEIVER_VERSION" ] && export NOMAD_VAR_mediamtx_version="$RTMP_RECEIVER_VERSION"
[ -n "$RTMP_RECEIVER_CERTIFICATE_NAME" ] && export NOMAD_VAR_ssl_cert_name="$RTMP_RECEIVER_CERTIFICATE_NAME"

NOMAD_JOB_PATH="$LOCAL_PATH/../nomad"
NOMAD_DC="$ENVIRONMENT-$ORACLE_REGION"
JOB_NAME="rtmp-receiver-$ORACLE_REGION"

sed -e "s/\[JOB_NAME\]/$JOB_NAME/" "$NOMAD_JOB_PATH/rtmp-receiver.hcl" | nomad job run -var="dc=$NOMAD_DC" -var-file="$VAR_FILE" -
RET=$?
if [ $RET -ne 0 ]; then
    echo "Failed to run nomad rtmp-receiver job, exiting"
    exit 5
fi
