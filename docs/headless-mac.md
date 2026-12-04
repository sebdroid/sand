# Running sand on a headless Mac

For a Mac nobody logs in to. sand runs as a launchd daemon from boot, as a named user, with no GUI session. Daemons are exempt from macOS local network privacy (Apple TN3179), so sand can reach its VMs without an approval prompt. For EC2, see [ec2-mac.md](ec2-mac.md).

Run everything as an admin user. The run user owns the VMs:

```
SAND_USER=runner
SAND_HOME=$(dscl . -read /Users/$SAND_USER NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
```

The files below are in `docs/ec2-mac/`; run the commands from a checkout. The bootstrap script can do steps 1, 2, 3 and 5 for you and then load the job, with `SAND_TAG` and `SAND_SHA256` from step 2:

```
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase install --user "$SAND_USER" --sand-tag "$SAND_TAG" --sand-sha256 "$SAND_SHA256"
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase start --user "$SAND_USER"
```

`--phase start` needs the config from step 4 in place.

## 1. Tart

Install from the release tarball. Run it as `tart.app/Contents/MacOS/tart`, not a copy of the binary, so macOS picks up its provisioning profile.

```
TART_VERSION=2.42.0
TART_SHA256=a95dda214b5f676298430d665a8174992e6b300dd20c653385b60481ae819ddf
cd "$(mktemp -d)"
curl -fsSLO "https://github.com/openai/tart/releases/download/$TART_VERSION/tart.tar.gz"
echo "$TART_SHA256  tart.tar.gz" | shasum -a 256 -c -
tar -xzf tart.tar.gz
sudo rm -rf /Applications/tart.app
sudo mv tart.app /Applications/tart.app
sudo install -d -m 755 /usr/local/bin
printf '#!/bin/sh\nexec /Applications/tart.app/Contents/MacOS/tart "$@"\n' | sudo tee /usr/local/bin/tart >/dev/null
sudo chmod 755 /usr/local/bin/tart
```

## 2. sand

Take the tag and the SHA-256 of `sand-macos-arm64.tar.gz` from the release page.

```
SAND_TAG=<tag>
SAND_SHA256=<sha-256 of sand-macos-arm64.tar.gz>
cd "$(mktemp -d)"
curl -fsSLO "https://github.com/sebdroid/sand/releases/download/$SAND_TAG/sand-macos-arm64.tar.gz"
echo "$SAND_SHA256  sand-macos-arm64.tar.gz" | shasum -a 256 -c -
tar -xzf sand-macos-arm64.tar.gz sand
sudo install -d -m 755 "/usr/local/libexec/sand/$SAND_TAG"
sudo install -m 755 sand "/usr/local/libexec/sand/$SAND_TAG/sand"
sudo ln -sfn "/usr/local/libexec/sand/$SAND_TAG/sand" /usr/local/bin/sand
```

To upgrade or roll back, install the other tag and point the symlink at it.

## 3. DHCP lease time

```
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict DHCPLeaseTimeSecs -int 600
```

## 4. Config and GitHub App key

The config goes at `~/sand.yml` (mode 600) and the key at `~/.config/sand/github-app.pem` (mode 400), both owned by the run user. Set `privateKeyPath: ~/.config/sand/github-app.pem` in the config.

```
SAND_GROUP=$(id -gn "$SAND_USER")
sudo -u "$SAND_USER" mkdir -p "$SAND_HOME/.config/sand" "$SAND_HOME/Library/Logs"
sudo chmod 700 "$SAND_HOME/.config/sand"
sudo install -m 600 -o "$SAND_USER" -g "$SAND_GROUP" sand.yml "$SAND_HOME/sand.yml"
sudo install -m 400 -o "$SAND_USER" -g "$SAND_GROUP" github-app.private-key.pem "$SAND_HOME/.config/sand/github-app.pem"
sudo -u "$SAND_USER" -H sand validate --config "$SAND_HOME/sand.yml"
```

Secrets and host settings such as `TART_REGISTRY_USERNAME`, `TART_REGISTRY_PASSWORD` or `TART_HOME` can go in `~/.config/sand/env`, which the wrapper reads only if it is owned by the run user with mode 600 or 400. `SAND_CONFIG` there points the wrapper at a config other than `~/sand.yml`.

## 5. The launchd job

```
sudo install -d -m 755 /usr/local/libexec/sand
sudo install -m 755 -o root -g wheel docs/ec2-mac/sand-launch.sh /usr/local/libexec/sand/sand-launch.sh
sed -e "s|@USER@|$SAND_USER|g" -e "s|@HOME@|$SAND_HOME|g" -e "s|@REQUIRE_GUEST_IMDS_BLOCK@|0|g" docs/ec2-mac/dev.sand.runner.plist \
  | sudo tee /Library/LaunchDaemons/dev.sand.runner.plist >/dev/null
sudo chown root:wheel /Library/LaunchDaemons/dev.sand.runner.plist
sudo chmod 644 /Library/LaunchDaemons/dev.sand.runner.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

The job runs `sand-launch.sh` as the run user at every boot, restarts it if it exits (`KeepAlive`, 30 second `ThrottleInterval`), and runs it as `Interactive` so launchd does not throttle the VMs. `ExitTimeOut` gives sand time to stop its VMs on shutdown.

The wrapper reads the env file, then creates `login.keychain` if it is missing and unlocks it on every start, because Virtualization.framework needs an unlocked login keychain even on a headless Mac (Tart FAQ). It then `exec`s `sand run --config ~/sand.yml`. With `SAND_REQUIRE_GUEST_IMDS_BLOCK` set to `1` it first waits for the metadata block described in [ec2-mac.md](ec2-mac.md); leave it at `0` here.

Check the host (pass the `SAND_CONFIG` path instead if you set one):

```
sudo -u "$SAND_USER" -H sand doctor --config "$SAND_HOME/sand.yml"
```

## Stop and restart

```
sudo launchctl bootout system/dev.sand.runner
pgrep -x sand        # wait until this prints nothing
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

`bootout` sends SIGTERM so sand can stop its VMs; restarting kills running jobs, so do it when the host is idle. If sand was killed hard, `sand destroy --config "$SAND_HOME/sand.yml"` removes leftover VMs.

## Logs

```
tail -f "$SAND_HOME/Library/Logs/sand.log"
tail -f "$SAND_HOME/Library/Logs/sand-launchd.log"
sudo launchctl print system/dev.sand.runner
```

`sand-launchd.log` holds startup failures and the wrapper's messages. Neither file is rotated.

## If the daemon does not work

If sand cannot reach its VMs, allow local network access (macOS 15.5 or later) and reboot:

```
sudo defaults write com.apple.network.local-network AllowedEthernetLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
sudo defaults write com.apple.network.local-network AllowedWiFiLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
```

If VMs will not start from the daemon, fall back to a GUI session: turn on automatic login for the run user, install the same plist in `/Library/LaunchAgents` without `UserName`, load it with `sudo launchctl bootstrap gui/$(id -u $SAND_USER) /Library/LaunchAgents/dev.sand.runner.plist`, and apply the local network setting above, since agents are not exempt.
