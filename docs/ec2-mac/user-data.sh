#!/bin/zsh
# Sets up sand on an EC2 Mac at first boot. It downloads the host files at FILES_REF, checks them against FILES_SHA256
# and runs sand-host-bootstrap.sh --phase all. User data is readable by anything on the instance, so this file holds
# names and checksums only, never a secret.
#
# Edit the settings below: replace each REPLACE_ME, and where a setting offers several lines, leave exactly one in.
# A template can instead put plain assignments, such as FILES_REF=..., between the first line and this script. An
# assignment there wins over every line below, and an empty one turns that setting off. Start them with set -e, so
# that an assignment the shell cannot run stops the script instead of leaving that setting at its default.
set -euo pipefail

# The repository that holds the host files.
REPO=${REPO-sebdroid/sand}
# A full commit SHA of REPO that contains docs/ec2-mac/.
FILES_REF=${FILES_REF-REPLACE_ME}
# The SHA-256 of docs/ec2-mac/SHA256SUMS at FILES_REF.
FILES_SHA256=${FILES_SHA256-REPLACE_ME}
# The Homebrew tap whose sand formula installs sand, Tart and Softnet.
TAP=${TAP-sebdroid/tap}
# One exact sand release, such as 1.2.3, from the tap's sand@1.2.3. Left out or empty, the newest release.
#SAND_VERSION=${SAND_VERSION-1.2.3}
# The region of the parameters or secrets.
REGION=${REGION-REPLACE_ME}
# A name unique to this host, which replaces @RUNNER_PREFIX@ in the config.
RUNNER_PREFIX=${RUNNER_PREFIX-REPLACE_ME}

# Where the config and the key are stored. Leave exactly one of the three choices in and change its names if yours
# differ. Any of these four assigned above the script replaces all of them.
if [[ -z ${SSM_PREFIX+set}${SECRETS_PREFIX+set}${KEY_SECRET+set}${CONFIG_SECRET+set} ]]; then
  # Parameter Store holds PREFIX/sand.yml and PREFIX/github-app-private-key, and the instance role reads both.
  SSM_PREFIX=/sand/prod
  # Secrets Manager holds the same two names under a prefix, and the instance role reads both.
  #SECRETS_PREFIX=sand/prod
  # Secrets Manager holds each one under a name of its own. Leave a line commented when the AMI already has that
  # file, and leave KEY_SECRET commented with KEY_COMMAND.
  #KEY_SECRET=sand/prod/github-app-private-key
  #CONFIG_SECRET=sand/prod/sand.yml
fi

# How sand gets the GitHub App key. Leave exactly one of the two lines in. Either one assigned above the script
# replaces both.
if [[ -z ${KEY_FILE+set}${KEY_COMMAND+set} ]]; then
  # Setup writes the key to ~/.config/sand/github-app.pem, which the config names with privateKeyPath.
  KEY_FILE=1
  # Setup writes no key file, and sand fetches the key with the config's privateKeyCommand. That needs the instance
  # role and its metadata service for as long as sand runs, so keep BLOCK_IMDS on.
  #KEY_COMMAND=1
fi

# For runners that set vm.run.softnet: makes Homebrew's softnet owned by root with the setuid bit, which Tart needs.
# ec2-user owns Homebrew and so also decides what that file holds.
#SOFTNET=${SOFTNET-1}
# Installs the pf rules that keep guests away from instance metadata, and sand will not start without them.
BLOCK_IMDS=${BLOCK_IMDS-1}

export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
export HOME=/var/root
umask 077
exec >>/var/log/sand-bootstrap.log 2>&1

fail() {
  print -r -- "user-data: $*"
  exit 1
}

for name in REPO FILES_REF FILES_SHA256 TAP REGION RUNNER_PREFIX; do
  [[ -n ${(P)name} && ${(P)name} != REPLACE_ME ]] || fail "set $name before launching"
done
for name in KEY_FILE KEY_COMMAND SOFTNET BLOCK_IMDS; do
  [[ ${(P)name:-0} == [01] ]] || fail "set $name to 1 to turn it on, or to 0 or nothing to turn it off, not ${(P)name}"
done
stores=(${SSM_PREFIX:+ssm} ${SECRETS_PREFIX:+prefix} ${${KEY_SECRET:-${CONFIG_SECRET:-}}:+secrets})
(( ${#stores} == 1 )) || fail "set exactly one of SSM_PREFIX, SECRETS_PREFIX, or KEY_SECRET and CONFIG_SECRET before launching"
routes=()
[[ ${KEY_FILE:-0} != 1 ]] || routes+=(file)
[[ ${KEY_COMMAND:-0} != 1 ]] || routes+=(command)
(( ${#routes} == 1 )) || fail "set exactly one of KEY_FILE and KEY_COMMAND to 1 before launching"
[[ $routes == file || -z ${KEY_SECRET:-} ]] || fail "KEY_COMMAND fetches no key at setup, so leave KEY_SECRET out and name that secret in the config's privateKeyCommand"

dir=/var/db/sand-bootstrap/files
base=https://raw.githubusercontent.com/$REPO/$FILES_REF/docs/ec2-mac
curl_opts=(-fsSL --retry 10 --retry-all-errors --retry-delay 5 --connect-timeout 20)

mkdir -p "$dir"
cd "$dir"
curl $curl_opts -o SHA256SUMS "$base/SHA256SUMS" || fail "could not download $base/SHA256SUMS; check REPO and FILES_REF, and that the instance reaches raw.githubusercontent.com on port 443"
print -r -- "$FILES_SHA256  SHA256SUMS" | shasum -a 256 -c - || fail "SHA256SUMS at FILES_REF does not match FILES_SHA256; set FILES_SHA256 to the SHA-256 of docs/ec2-mac/SHA256SUMS at FILES_REF"
for file in $(awk '{ print $2 }' SHA256SUMS); do
  curl $curl_opts -o "$file" "$base/$file" || fail "could not download $base/$file; check that the instance reaches raw.githubusercontent.com on port 443"
done
shasum -a 256 -c SHA256SUMS || fail "the files at FILES_REF do not match its SHA256SUMS; set FILES_REF to a commit of REPO whose docs/ec2-mac files pass shasum -a 256 -c SHA256SUMS"
chmod 755 sand-host-bootstrap.sh sand-launch.sh sand-pf-load.sh

args=(--phase all --files-dir "$dir" --tap "$TAP" --region "$REGION" --runner-prefix "$RUNNER_PREFIX")
if [[ -n ${SAND_VERSION:-} ]]; then
  args+=(--sand-version "$SAND_VERSION")
fi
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
