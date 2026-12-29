#!/bin/bash

# publish_meet_cdn.sh

set -x
set -e

LOCAL_PATH=$(dirname "${BASH_SOURCE[0]}")

CONFIG_VARS_PATH="$LOCAL_PATH/../config/vars.yml"


[ -z "$JITSI_MEET_VERSION" ] && JITSI_MEET_VERSION="$1"
[ -z "$BRANDING_VERSION" ] && JITSI_MEET_VERSION="$2"
[ -z "$BRANDING_NAME" ] && BRANDING_NAME="$3"

if [ -z "$JITSI_MEET_VERSION" ]; then
    echo "No JITSI_MEET_VERSION specified, exiting..."
    exit 1
fi

if [ -z "$BRANDING_VERSION" ]; then
    echo "No BRANDING_VERSION specified, exiting..."
    exit 1
fi

[ -z "$CDN_S3_BUCKET" ] && CDN_S3_BUCKET="$(yq '.cdn_s3_bucket // ""' < $CONFIG_VARS_PATH)"

[ -z "$CDN_R2_BUCKET" ] && CDN_R2_BUCKET="$(yq '.cdn_r2_bucket // ""' < $CONFIG_VARS_PATH)"

if [ -z "$CDN_S3_BUCKET" ] && [ -z "$CDN_R2_BUCKET" ]; then
    echo "No CDN_S3_BUCKET or CDN_R2_BUCKET specified, exiting..."
    exit 1
fi

[ -z "$RCLONE_CONFIG_PATH" ] && RCLONE_CONFIG_PATH="$HOME/.config/rclone/rclone.conf"

if [ -n "$CDN_R2_BUCKET" ]; then
    R2_SECRETS_PATH="$LOCAL_PATH/../ansible/secrets/r2-bucket.yml"
    [ -z "$VAULT_PASSWORD_FILE" ] && VAULT_PASSWORD_FILE="$LOCAL_PATH/../.vault-password.txt"
    set +x
    R2_ACCESS_KEY_ID="$(ansible-vault view $R2_SECRETS_PATH --vault-password $VAULT_PASSWORD_FILE | yq eval ".r2_access_key_id" -)"
    R2_SECRET_ACCESS_KEY="$(ansible-vault view $R2_SECRETS_PATH --vault-password $VAULT_PASSWORD_FILE | yq eval ".r2_secret_access_key" -)"
    R2_ENDPOINT_URL="$(ansible-vault view $R2_SECRETS_PATH --vault-password $VAULT_PASSWORD_FILE | yq eval ".r2_endpoint_url" -)"
    mkdir -p "$(dirname $RCLONE_CONFIG_PATH)"
    trap 'rm -f "$RCLONE_CONFIG_PATH"' EXIT
    cat > "$RCLONE_CONFIG_PATH" <<EOF
[default]
type = s3
provider = Cloudflare
access_key_id = $R2_ACCESS_KEY_ID
secret_access_key = $R2_SECRET_ACCESS_KEY
endpoint = $R2_ENDPOINT_URL
bucket_acl = private
no_check_bucket = true
# R2 returns a version id on upload and answers the versioned HEAD rclone then sends with 501;
# the upload's ETag is still checked against the MD5
no_head = true
EOF
    set -x
fi

# REPO_URL and DEB_URL hold the repository password, so do not trace the lines that use them
set +x
if [ -z "$REPO_URL" ]; then
    REPO_SECRETS_PATH="$LOCAL_PATH/../ansible/secrets/repo.yml"
    [ -z "$VAULT_PASSWORD_FILE" ] && VAULT_PASSWORD_FILE="$LOCAL_PATH/../.vault-password.txt"

    REPO_HOST="$(ansible-vault view $REPO_SECRETS_PATH --vault-password $VAULT_PASSWORD_FILE | yq eval ".jitsi_repo_host" -)"
    REPO_USER="$(ansible-vault view $REPO_SECRETS_PATH --vault-password $VAULT_PASSWORD_FILE | yq eval ".jitsi_repo_username" -)"
    REPO_PASSWORD="$(ansible-vault view $REPO_SECRETS_PATH --vault-password $VAULT_PASSWORD_FILE | yq eval ".jitsi_repo_password" -)"
    REPO_URL="https://${REPO_USER}:${REPO_PASSWORD}@${REPO_HOST}/debian/unstable"
fi
set -x

#make sure JITSI_MEET_VERSION is the short version
echo $JITSI_MEET_VERSION | grep -q "1\.0" && JITSI_MEET_VERSION=$(echo $JITSI_MEET_VERSION | cut -d'.' -f3 | cut -d'-' -f1)

BRANDING_COMPLETE_VERSION="${JITSI_MEET_VERSION}.${BRANDING_VERSION}"

#build up full version for debian filename
BRANDING_FULL_VERSION="1.0.${BRANDING_COMPLETE_VERSION}-1"

#now do the branding
VERSION_PREFIX=`echo "${BRANDING_NAME}_" | sed -r 's/-+//g'`
DEB_FILENAME="${BRANDING_NAME}_${BRANDING_FULL_VERSION}_all.deb"
set +x
DEB_URL="$REPO_URL/$DEB_FILENAME"
set -x

#temp folder to extract to
DEB_PATH="./publish_branding_cdn/$BRANDING_COMPLETE_VERSION"

#clear existing directory
[ -e "$DEB_PATH" ] && rm -rf $DEB_PATH/*
[ ! -e "$DEB_PATH" ] && mkdir -p $DEB_PATH

pushd $DEB_PATH

set +x
curl -fsS --retry 5 --retry-delay 10 --retry-all-errors -O $DEB_URL
set -x

dpkg -x $DEB_FILENAME .

UPLOAD_PIDS=()

if [ -n "$CDN_R2_BUCKET" ]; then
    rclone copy usr/share/${BRANDING_NAME} default:$CDN_R2_BUCKET/v1/_cdn/${VERSION_PREFIX}${BRANDING_COMPLETE_VERSION} &
    UPLOAD_PIDS+=($!)
fi

if [ -n "$CDN_S3_BUCKET" ]; then
    # web-cdn adds Access-Control-Allow-Origin and Cross-Origin-Resource-Policy to every response,
    # so only Cache-Control needs to be set on the objects
    aws s3 cp --recursive --cache-control "public, max-age=31536000" usr/share/${BRANDING_NAME} s3://$CDN_S3_BUCKET/${VERSION_PREFIX}${BRANDING_COMPLETE_VERSION}/ &
    UPLOAD_PIDS+=($!)
fi

# a wait without a pid returns 0 even when an upload failed
UPLOAD_FAILED=0
for PID in "${UPLOAD_PIDS[@]}"; do
    wait "$PID" || UPLOAD_FAILED=1
done
if [ "$UPLOAD_FAILED" -ne 0 ]; then
    echo "An upload to the CDN failed, exiting..."
    exit 1
fi

if [ -n "$CDN_S3_BUCKET" ]; then
    # Default mime type mapping doesn't identify wasm files correctly
    s3cmd --recursive modify --exclude='*' --include='*.wasm' --add-header="Content-Type: application/wasm" s3://$CDN_S3_BUCKET/${VERSION_PREFIX}${BRANDING_COMPLETE_VERSION}/
fi

popd

rm -rf $DEB_PATH
