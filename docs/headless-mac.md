# Running sand on a headless Mac

This guide sets sand up to start at boot on a Mac that nobody signs in to. sand runs as a launchd job in the system domain, under a standard user of its own called the run user. Unlike a launch agent, the job needs nobody to approve local network access. For an EC2 Mac, also read [ec2-mac.md](ec2-mac.md).

A CI job in a VM can reach services that listen on the Mac itself, such as a dev server or file sharing. [Keeping jobs away from the Mac](guest-host-isolation.md) explains how to prevent that.

## Before you start

- Run every command as an admin, from a checkout of this repository. The job's files are in `docs/ec2-mac/` because the EC2 setup uses them too.
- Install Homebrew, which step 2 uses for Tart.
- Have a config and your GitHub App's private key ready, as the README's [GitHub Actions setup](../README.md#github-actions-setup) describes.
- Pick a release on the [releases page](https://github.com/sebdroid/sand/releases) and note its tag and the SHA-256 of `sand-macos-arm64.tar.gz`.

Set these once, in the shell you use for every step:

```sh
SAND_USER=runner
SAND_TAG=<tag>
SAND_SHA256=<sha-256 of sand-macos-arm64.tar.gz>
```

## Files

All but the last three files are in the run user's home, not yours. The paths assume a run user called `runner`.

| File | Path |
| --- | --- |
| Config | `/Users/runner/sand.yml` |
| GitHub App key | `/Users/runner/.config/sand/github-app.pem` |
| Environment file, if you make one | `/Users/runner/.config/sand/env` |
| sand's log | `/Users/runner/Library/Logs/sand.log` |
| Log of the wrapper and launchd | `/Users/runner/Library/Logs/sand-launchd.log` |
| Login keychain, which the wrapper creates | `/Users/runner/Library/Keychains/login.keychain-db` |
| Record of on-demand runners | `/Users/runner/.local/state/sand` |
| VMs and images | `/Users/runner/.tart` |
| launchd job | `/Library/LaunchDaemons/dev.sand.runner.plist` |
| Wrapper | `/usr/local/libexec/sand/sand-launch.sh` |
| sand | `/usr/local/libexec/sand/<tag>/sand`, linked from `/usr/local/bin/sand` |

## 1. Create the run user

> [!WARNING]
> Do not sign in as the run user before the launchd job has run once. The wrapper in step 5 creates the user's login keychain with an empty password, so that it can unlock it at every start. If the user signs in first, macOS creates that keychain with the user's password, and the wrapper cannot unlock it.

Create the run user as a standard user, not an admin, and look up its home folder. `sysadminctl` asks for a password, and `createhomedir` makes the home folder:

```sh
sudo sysadminctl -addUser "$SAND_USER" -password -
sudo createhomedir -c -u "$SAND_USER"
SAND_HOME=$(dscl . -read "/Users/$SAND_USER" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
```

If the user exists already, run only the last line.

## 2. Install Tart and shorten the DHCP lease

Install Tart as [its quick start](https://tart.run/quick-start/) describes. Then shorten the DHCP lease that the Mac gives each VM from a day to 10 minutes, so that the Mac does not run out of addresses for its VMs:

```sh
brew trust openai/tools
brew install openai/tools/tart
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 600
```

The run user finds this Tart too, because the launchd job puts `/opt/homebrew/bin` on its `PATH`.

## 3. Install sand

Download the release, check it against its SHA-256, and install it in a folder named after its tag, with `/usr/local/bin/sand` linked to it:

```sh
(
  cd "$(mktemp -d)" &&
  curl -fsSLO "https://github.com/sebdroid/sand/releases/download/$SAND_TAG/sand-macos-arm64.tar.gz" &&
  echo "$SAND_SHA256  sand-macos-arm64.tar.gz" | shasum -a 256 -c - &&
  tar -xzf sand-macos-arm64.tar.gz sand &&
  sudo install -d -m 755 /usr/local/bin "/usr/local/libexec/sand/$SAND_TAG" &&
  sudo install -m 755 sand "/usr/local/libexec/sand/$SAND_TAG/sand" &&
  sudo ln -s "/usr/local/libexec/sand/$SAND_TAG/sand" /usr/local/bin/sand.new &&
  sudo mv -fh /usr/local/bin/sand.new /usr/local/bin/sand
)
```

Each command runs only when the one before it worked, so a download that fails the check installs nothing. The last two commands replace the link in one rename, so a running sand never finds `/usr/local/bin/sand` missing.

## 4. Put the config and key in place

Copy your config and key into the run user's home, then check the config as that user. Give the paths of your own `sand.yml` and `github-app.private-key.pem` if they are in another folder. The config names the key as `privateKeyPath: ~/.config/sand/github-app.pem`, and sand reads `~` as the run user's home.

```sh
SAND_GROUP=$(id -gn "$SAND_USER")
sudo -u "$SAND_USER" mkdir -p "$SAND_HOME/.config/sand" "$SAND_HOME/Library/Logs"
sudo chmod 700 "$SAND_HOME/.config/sand"
sudo install -m 600 -o "$SAND_USER" -g "$SAND_GROUP" sand.yml "$SAND_HOME/sand.yml" &&
  sudo install -m 400 -o "$SAND_USER" -g "$SAND_GROUP" github-app.private-key.pem "$SAND_HOME/.config/sand/github-app.pem" &&
  sudo -u "$SAND_USER" -H sand validate --config "$SAND_HOME/sand.yml"
```

Go on to step 5 only when `sand validate` reports no errors.

To keep the key in a key store instead, set `privateKeyCommand` as [key-stores.md](key-stores.md) describes and leave out the second `install` command.

Environment variables for sand and Tart, such as `TART_REGISTRY_PASSWORD` or `TART_HOME`, go in `$SAND_HOME/.config/sand/env`, which the wrapper reads at every start. The wrapper refuses to start unless the run user owns that file with mode 600 or 400. A `SAND_CONFIG` set there replaces `~/sand.yml` as the config.

## 5. The launchd job

The job starts the wrapper as the run user at every boot. This is its template, `docs/ec2-mac/dev.sand.runner.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.sand.runner</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/local/libexec/sand/sand-launch.sh</string>
	</array>
	<key>UserName</key>
	<string>@USER@</string>
	<key>WorkingDirectory</key>
	<string>@HOME@</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>@HOME@</string>
		<key>PATH</key>
		<string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>SAND_LOG_FILE</key>
		<string>@HOME@/Library/Logs/sand.log</string>
		<key>SAND_REQUIRE_GUEST_IMDS_BLOCK</key>
		<string>@REQUIRE_GUEST_IMDS_BLOCK@</string>
	</dict>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>ExitTimeOut</key>
	<integer>60</integer>
	<key>StandardOutPath</key>
	<string>@HOME@/Library/Logs/sand-launchd.log</string>
	<key>StandardErrorPath</key>
	<string>@HOME@/Library/Logs/sand-launchd.log</string>
</dict>
</plist>
```

`@USER@` is the run user and `@HOME@` its home. `@REQUIRE_GUEST_IMDS_BLOCK@` is `1` only on an EC2 Mac that blocks its VMs from instance metadata, so leave it at `0`. launchd starts the wrapper again whenever it exits, at most once every 30 seconds.

This is the wrapper, `docs/ec2-mac/sand-launch.sh`:

```sh
#!/bin/zsh
set -euo pipefail

guest_imds_marker=/private/var/db/sand/guest-imds-blocked
guest_imds_max_age=180
guest_imds_wait=120

guest_imds_blocked() {
  local -a st
  [[ -f $guest_imds_marker && ! -L $guest_imds_marker ]] || return 1
  st=($(stat -f '%u %m' "$guest_imds_marker")) || return 1
  (( st[1] == 0 )) || return 1
  local age=$(( $(date +%s) - st[2] ))
  (( age >= 0 && age <= guest_imds_max_age )) || return 1
  [[ $(<"$guest_imds_marker") == "$(sysctl -n kern.bootsessionuuid)" ]]
}

case ${SAND_REQUIRE_GUEST_IMDS_BLOCK:-0} in
  0) ;;
  1)
    waited=0
    until guest_imds_blocked; do
      if (( waited >= guest_imds_wait )); then
        print -u2 "refusing to start sand: SAND_REQUIRE_GUEST_IMDS_BLOCK is 1 and $guest_imds_marker is missing, stale or not from this boot, so guests may be able to reach instance metadata; see /var/log/sand-pf-guest-imds.log"
        exit 75
      fi
      (( waited > 0 )) || print -u2 "waiting up to ${guest_imds_wait}s for $guest_imds_marker"
      sleep 5
      (( waited += 5 ))
    done
    ;;
  *)
    print -u2 "refusing to start sand: SAND_REQUIRE_GUEST_IMDS_BLOCK must be 0 or 1, not '$SAND_REQUIRE_GUEST_IMDS_BLOCK'"
    exit 78
    ;;
esac

env_file="$HOME/.config/sand/env"
if [[ -e $env_file ]]; then
  if [[ $(stat -f '%Lp %u' "$env_file") != (600|400)" "$(id -u) ]]; then
    print -u2 "refusing to read $env_file: it must be owned by $(id -un) with mode 600 or 400"
    exit 78
  fi
  set -a
  source "$env_file"
  set +a
fi

# A launchd daemon has no user session, so a keychain named without its path is looked for among the system's
# keychains and not found. Every command here names the file.
keychain=$HOME/Library/Keychains/login.keychain-db
step="making the folder for the login keychain"
trap 'st=$?; (( st == 0 )) || print -u2 "sand-launch: stopped with status $st while $step"' EXIT
(umask 077; mkdir -p "${keychain:h}")
if [[ ! -e $keychain ]]; then
  step="creating the login keychain"
  security create-keychain -p '' "$keychain"
fi
step="unlocking the login keychain"
security unlock-keychain -p '' "$keychain"
# A new keychain locks itself after five minutes and on sleep, and tart needs it unlocked for every VM it starts.
security set-keychain-settings "$keychain" || print -u2 "sand-launch: could not turn off the lock timeout of $keychain (status $?); VMs may fail to start once it locks"
trap - EXIT

# A sand from before --watch-config would refuse the flag and exit, and launchd would start it again every 30 seconds.
watch=()
[[ $(/usr/local/bin/sand run --help 2>/dev/null) != *--watch-config* ]] || watch=(--watch-config)
exec /usr/local/bin/sand run $watch --config "${SAND_CONFIG:-$HOME/sand.yml}" "$@"
```

The wrapper unlocks the run user's login keychain, which Tart needs to start a VM even when nobody is signed in. It then starts `sand run`, with `--watch-config` when the installed sand has that option, so sand reloads a changed config by itself.

Install both and start the job:

```sh
sudo install -m 755 -o root -g wheel docs/ec2-mac/sand-launch.sh /usr/local/libexec/sand/sand-launch.sh
sed -e "s|@USER@|$SAND_USER|g" -e "s|@HOME@|$SAND_HOME|g" -e "s|@REQUIRE_GUEST_IMDS_BLOCK@|0|g" docs/ec2-mac/dev.sand.runner.plist \
  | sudo tee /Library/LaunchDaemons/dev.sand.runner.plist >/dev/null
sudo chown root:wheel /Library/LaunchDaemons/dev.sand.runner.plist
sudo chmod 644 /Library/LaunchDaemons/dev.sand.runner.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

Then check the host as the run user, with the `SAND_CONFIG` path if you set one:

```sh
sudo -u "$SAND_USER" -H sand doctor --config "$SAND_HOME/sand.yml"
```

## Using the bootstrap script instead

If you would rather have a script do steps 2, 3 and 5, use the EC2 setup's bootstrap script. It installs Tart from its GitHub release into `/Applications` rather than with Homebrew, and refuses a first install with less than 50 GB of free disk. After step 1, run its install phase:

```sh
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase install --user "$SAND_USER" --sand-tag "$SAND_TAG" --sand-sha256 "$SAND_SHA256"
```

Then do step 4, and start the job with the start phase:

```sh
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase start --user "$SAND_USER"
```

## Stop and restart

```sh
sudo launchctl bootout system/dev.sand.runner
while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

`bootout` sends SIGTERM, and sand stops its VMs before it exits. `bootout` can return before that, so the second line waits until launchd has unloaded the job. A restart ends any running jobs, so do it while the host is idle. A changed plist, wrapper or environment file needs a restart, because a reload keeps the arguments and environment sand started with.

If sand was killed hard, run the first two lines to stop the job, then run `sudo -u "$SAND_USER" -H sand destroy --config "$SAND_HOME/sand.yml"` to remove the VMs and on-demand runners it left behind, and start the job again with the last line. The job has to be stopped first. While it runs, it holds the record of on-demand runners, so `sand destroy` leaves them alone and exits 1, as [On-demand runners](../README.md#on-demand-runners) describes.

## Reload

> [!WARNING]
> Before you send SIGHUP, run `pgrep -lf -u "$SAND_USER" 'sand run'` and check that the running sand was started with `--watch-config`. An older sand cannot reload, so SIGHUP stops it at once and the jobs it was running are lost. If the option is missing, restart while the host is idle instead.

To apply a new sand version or a rotated key without losing a job, send sand SIGHUP:

```sh
sudo launchctl kill SIGHUP system/dev.sand.runner
```

sand takes no new jobs, lets the running ones finish and restarts itself, as [Reloading the config](../README.md#reloading-the-config) describes. A sand started with `--watch-config` also reloads a changed config without a signal.

## Upgrade

To upgrade or roll back, set `SAND_TAG` and `SAND_SHA256` to the other release and run step 3 again. Then reload, which lets running jobs finish on the old version, or restart while the host is idle if the warning under Reload applies.

## Uninstall

```sh
sudo launchctl bootout system/dev.sand.runner
sudo rm /Library/LaunchDaemons/dev.sand.runner.plist
sudo rm -r /usr/local/libexec/sand /usr/local/bin/sand
```

The run user's home keeps the config, the key, the logs and the VM images, and the shorter DHCP lease from step 2 stays in place. A host set up with the bootstrap script also has Tart in `/Applications/tart.app` and `/usr/local/bin/tart`, and the script's records in `/var/db/sand-bootstrap`, which a later run of the script reads. Remove them with `sudo rm -r /Applications/tart.app /usr/local/bin/tart /var/db/sand-bootstrap`.

## Logs

```sh
tail -f "$SAND_HOME/Library/Logs/sand.log"
tail -f "$SAND_HOME/Library/Logs/sand-launchd.log"
sudo launchctl print system/dev.sand.runner
```

`sand-launchd.log` holds the wrapper's messages and failures at startup. Neither file is rotated.

## If the launchd job does not work

If sand cannot reach its VMs, allow local network access to the private address ranges (macOS 15.5 or later) and restart the Mac:

```sh
sudo defaults write com.apple.network.local-network AllowedEthernetLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
sudo defaults write com.apple.network.local-network AllowedWiFiLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
```

If VMs will not start from the launchd job, remove it with the first two commands under Uninstall, and run sand as a launch agent in the run user's login session instead, as [signed-in-mac.md](signed-in-mac.md) describes. The agent starts when that user signs in, so turn on automatic login for them if the Mac has to start sand by itself. Launch agents need local network access to reach the VMs, so on a Mac where nobody is at the screen to answer the alert, apply the setting above instead, as [The local network question](signed-in-mac.md#the-local-network-question) explains.

## References

| What it shows | Source |
| --- | --- |
| A launchd daemon, such as this job, is exempt from local network privacy, so it reaches its VMs without an approval prompt | [Apple TN3179, Understanding local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) |
| Tart needs an unlocked login keychain to start a VM, even on a Mac where nobody is signed in | [Tart FAQ, headless machines](https://tart.run/faq/#headless-machines) |
