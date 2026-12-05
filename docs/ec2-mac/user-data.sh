#!/bin/zsh
# User data is readable by anything on the instance. This file holds pointers and checksums only, never a secret.
set -euo pipefail

REPO=sebdroid/sand
FILES_REF=REPLACE_ME
FILES_SHA256=REPLACE_ME
SAND_TAG=REPLACE_ME
SAND_SHA256=REPLACE_ME
REGION=REPLACE_ME
RUNNER_PREFIX=REPLACE_ME

# Where the config and the key are stored. Uncomment exactly one of the next three choices and set its names.
# Parameter Store holds PREFIX/sand.yml and PREFIX/github-app-private-key, and the instance role needs to read both.
#SSM_PREFIX=/sand/prod
# Secrets Manager holds the same two names under a prefix, and the instance role needs to read both.
#SECRETS_PREFIX=sand/prod
# Secrets Manager holds each secret under a name of its own. A line left commented means the AMI already has that
# file, and with KEY_COMMAND the KEY_SECRET line stays commented.
#KEY_SECRET=sand/prod/github-app-private-key
#CONFIG_SECRET=sand/prod/sand.yml

# How sand gets the GitHub App key. Leave exactly one of the next two lines uncommented.
# Setup writes the key to ~/.config/sand/github-app.pem, which the config names with privateKeyPath.
KEY_FILE=1
# Setup writes no key file and sand fetches the key with the config's privateKeyCommand, which needs the instance
# role and its metadata service for as long as sand runs, so keep BLOCK_IMDS=1. Leave KEY_SECRET commented and name
# that secret in the config's privateKeyCommand.
#KEY_COMMAND=1

# Installs Softnet for runners that set vm.run.softnet, which needs macOS 26 or later.
#SOFTNET=1
# Installs the pf rules that keep guests away from instance metadata, and sand will not start without them.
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
stores=(${SSM_PREFIX:+ssm} ${SECRETS_PREFIX:+prefix} ${${KEY_SECRET:-${CONFIG_SECRET:-}}:+secrets})
if (( ${#stores} != 1 )); then
  print -r -- "user-data: uncomment exactly one of the SSM_PREFIX line, the SECRETS_PREFIX line, or the KEY_SECRET and CONFIG_SECRET lines before launching"
  exit 1
fi
routes=()
[[ ${KEY_FILE:-0} != 1 ]] || routes+=(file)
[[ ${KEY_COMMAND:-0} != 1 ]] || routes+=(command)
if (( ${#routes} != 1 )); then
  print -r -- "user-data: leave exactly one of the KEY_FILE and KEY_COMMAND lines uncommented before launching"
  exit 1
fi
if [[ $routes == command && -n ${KEY_SECRET:-} ]]; then
  print -r -- "user-data: KEY_COMMAND fetches no key at setup, so comment out the KEY_SECRET line and name that secret in the config's privateKeyCommand"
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
if [[ -n ${SSM_PREFIX:-} ]]; then
  args+=(--ssm-prefix "$SSM_PREFIX")
elif [[ -n ${SECRETS_PREFIX:-} ]]; then
  args+=(--secrets-prefix "$SECRETS_PREFIX")
fi
if [[ -n ${KEY_SECRET:-} ]]; then
  args+=(--key-secret "$KEY_SECRET")
fi
if [[ -n ${CONFIG_SECRET:-} ]]; then
  args+=(--config-secret "$CONFIG_SECRET")
fi
if [[ $routes == command ]]; then
  args+=(--key-route command)
fi
if [[ ${BLOCK_IMDS:-0} == 1 ]]; then
  args+=(--block-imds)
fi
if [[ ${SOFTNET:-0} == 1 ]]; then
  args+=(--softnet)
fi
exec "$dir/sand-host-bootstrap.sh" "${args[@]}"
