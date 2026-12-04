#!/bin/zsh
# User data is readable by anything on the instance. This file holds pointers and checksums only, never a secret.
set -euo pipefail

REPO=sebdroid/sand
FILES_REF=REPLACE_ME
FILES_SHA256=REPLACE_ME
SAND_TAG=REPLACE_ME
SAND_SHA256=REPLACE_ME
REGION=REPLACE_ME
SSM_PREFIX=
SECRETS_PREFIX=
RUNNER_PREFIX=REPLACE_ME
SOFTNET=0
BLOCK_IMDS=1

export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
export HOME=/var/root
umask 077
exec >>/var/log/sand-bootstrap.log 2>&1

for name in FILES_REF FILES_SHA256 SAND_TAG SAND_SHA256 REGION RUNNER_PREFIX; do
  if [[ ${(P)name} == REPLACE_ME ]]; then
    print -r -- "user-data: set $name before launching"
    exit 1
  fi
done
if [[ -z $SSM_PREFIX && -z $SECRETS_PREFIX ]] || [[ -n $SSM_PREFIX && -n $SECRETS_PREFIX ]]; then
  print -r -- "user-data: set exactly one of SSM_PREFIX and SECRETS_PREFIX before launching"
  exit 1
fi

dir=/var/db/sand-bootstrap/files
base=https://raw.githubusercontent.com/$REPO/$FILES_REF/docs/ec2-mac
curl_opts=(-fsSL --retry 10 --retry-all-errors --retry-delay 5 --connect-timeout 20)

mkdir -p "$dir"
cd "$dir"
curl $curl_opts -o SHA256SUMS "$base/SHA256SUMS"
print -r -- "$FILES_SHA256  SHA256SUMS" | shasum -a 256 -c -
for file in $(awk '{ print $2 }' SHA256SUMS); do
  curl $curl_opts -o "$file" "$base/$file"
done
shasum -a 256 -c SHA256SUMS
chmod 755 sand-host-bootstrap.sh sand-launch.sh sand-pf-load.sh

args=(--phase all --files-dir "$dir" --repo "$REPO" --sand-tag "$SAND_TAG" --sand-sha256 "$SAND_SHA256"
      --region "$REGION" --runner-prefix "$RUNNER_PREFIX")
if [[ -n $SSM_PREFIX ]]; then
  args+=(--ssm-prefix "$SSM_PREFIX")
else
  args+=(--secrets-prefix "$SECRETS_PREFIX")
fi
if [[ $BLOCK_IMDS == 1 ]]; then
  args+=(--block-imds)
fi
if [[ $SOFTNET == 1 ]]; then
  args+=(--softnet)
fi
exec "$dir/sand-host-bootstrap.sh" "${args[@]}"
