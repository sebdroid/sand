# Running sand on a headless Mac

If running on a headless Mac, sand can be started on boot by a launchd daemon. It runs as a named user, with no GUI session. Daemons are exempt from macOS local network privacy (Apple [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)), so sand can reach its VMs without an approval prompt. If the Mac is an EC2 instance, also read [ec2-mac.md](ec2-mac.md).

A CI job in a VM can reach services that listen on the Mac itself, such as a dev server or file sharing. [Keeping jobs away from the Mac](guest-host-isolation.md) explains how to prevent that.

Run everything in this guide as an admin user. sand itself runs as the run user, who owns the VMs:

```
SAND_USER=runner
```

If that user does not exist yet, create it as a standard (non-admin) user. `sysadminctl` asks for its password, and `createhomedir` makes its home folder if it is missing:

```
sudo sysadminctl -addUser "$SAND_USER" -password -
sudo createhomedir -c -u "$SAND_USER"
```

The wrapper in step 5 creates the user's login keychain with an empty password, so you never need to log in as this user. If the user logs in before the daemon has run once, macOS creates the keychain with the user's password instead, and the wrapper cannot unlock it.

Look up the run user's home folder:

```
SAND_HOME=$(dscl . -read /Users/$SAND_USER NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
```

The files this guide uses are in `docs/ec2-mac/`, so run the commands from a checkout of this repository. The bootstrap script can do steps 1, 2, 3 and 5 for you and then load the job. It needs `SAND_TAG` and `SAND_SHA256` from step 2:

```
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase install --user "$SAND_USER" --sand-tag "$SAND_TAG" --sand-sha256 "$SAND_SHA256"
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase start --user "$SAND_USER"
```

`--phase start` needs the config from step 4 in place.

## 1. Tart

Install Tart as [its docs](https://tart.run/quick-start/) describe:

```
brew trust openai/tools
brew install openai/tools/tart
```

## 2. sand

Take the tag and the SHA-256 of `sand-macos-arm64.tar.gz` from the [release page](https://github.com/sebdroid/sand/releases).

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

Shorten the DHCP lease to 10 minutes so the host does not run out of addresses for its VMs:

```
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 600
```

This uses `-dict-add` and not `-dict`, as the EC2 Mac setup script does, because `-dict` replaces the whole `bootpd` dictionary and drops any other keys in it, while `-dict-add` only adds or changes this one ([defaults(1)](https://keith.github.io/xcode-man-pages/defaults.1.html)).

## 4. Config and GitHub App key

Put the config in `~/sand.yml` (mode 600) and the key in `~/.config/sand/github-app.pem` (mode 400), both owned by the run user. Set `privateKeyPath: ~/.config/sand/github-app.pem` in the config.

```
SAND_GROUP=$(id -gn "$SAND_USER")
sudo -u "$SAND_USER" mkdir -p "$SAND_HOME/.config/sand" "$SAND_HOME/Library/Logs"
sudo chmod 700 "$SAND_HOME/.config/sand"
sudo install -m 600 -o "$SAND_USER" -g "$SAND_GROUP" sand.yml "$SAND_HOME/sand.yml"
sudo install -m 400 -o "$SAND_USER" -g "$SAND_GROUP" github-app.private-key.pem "$SAND_HOME/.config/sand/github-app.pem"
sudo -u "$SAND_USER" -H sand validate --config "$SAND_HOME/sand.yml"
```

You can put secrets and host settings such as `TART_REGISTRY_USERNAME`, `TART_REGISTRY_PASSWORD` or `TART_HOME` in `~/.config/sand/env`. If that file exists, the wrapper will not start unless the run user owns it and its mode is 600 or 400. If you set `SAND_CONFIG` in that file, the wrapper uses that config instead of `~/sand.yml`.

If you would rather keep the key in a key store than in a file, set `privateKeyCommand` instead of `privateKeyPath`. [key-stores.md](key-stores.md) has the commands for each store and says where the store's credentials go on a host like this one.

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

The job starts `sand-launch.sh` as the run user at every boot and restarts it if it exits (`KeepAlive`), at most once every 30 seconds (`ThrottleInterval`). It runs as an `Interactive` process so launchd does not throttle the VMs, and `ExitTimeOut` gives sand time to stop them on shutdown.

The wrapper reads the env file, then creates the login keychain if it is missing, unlocks it and turns off its lock timeout on every start, because Virtualization.framework needs an unlocked login keychain even on a headless Mac ([Tart FAQ](https://tart.run/faq/#headless-machines)). It names the keychain by its full path, `~/Library/Keychains/login.keychain-db`, because a launchd daemon has no user session and does not find `login.keychain` by name. Then it `exec`s `sand run --watch-config --config ~/sand.yml`, so sand reloads a changed config by itself; it leaves `--watch-config` out when the installed sand is too old to list it in `sand run --help`. Setting `SAND_REQUIRE_GUEST_IMDS_BLOCK` to `1` makes it wait first for the metadata block from [ec2-mac.md](ec2-mac.md), so leave it at `0` here.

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

`bootout` sends SIGTERM so that sand can stop its VMs. A restart makes any running job fail at once with the runner's shutdown message, so do it while the host is idle. After a [drain to a stop](#draining-to-a-stop), which leaves the job disabled, delete `$SAND_HOME/.local/state/sand/drain-to-stop` and run `sudo launchctl enable system/dev.sand.runner` before the `bootstrap`.

To apply a new sand version or a rotated key without losing a job, send sand SIGHUP instead:

```
sudo launchctl kill SIGHUP system/dev.sand.runner
```

sand then takes no new jobs, lets the running ones finish and restarts itself, as [Reloading the config](../README.md#reloading-the-config) describes. Only a sand whose `sand run --help` lists `--watch-config` handles SIGHUP; an older one stops at once, and its running jobs are lost. A changed plist, wrapper or `~/.config/sand/env` still needs the restart above, because a reload keeps the arguments and environment the wrapper gave sand. If sand was killed hard, `sudo -u "$SAND_USER" -H sand destroy --config "$SAND_HOME/sand.yml"` removes leftover VMs, along with the runners recorded in the run user's `~/.local/state/sand`. It keeps a VM whose runner is still running a job, and then exits 1.

While the job runs a config with on-demand routes, it holds that state file. A second `sand run` as the run user then exits 78. While sand runs, `sand destroy` leaves the runners it has recorded alone and exits 1.

## Draining to a stop

To take the host out of service, upgrade it or reboot it without losing a job, let sand drain to a stop. The bootstrap script does it in one step:

```
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase stop --user "$SAND_USER"
```

The script sends sand SIGUSR1 and waits until sand logs that it is done, then takes the job out and disables it. It fails with a message when a VM still runs at that point, since such a VM can hold a job, and `--stop-timeout SEC` limits how long it waits. To serve again, run `sudo docs/ec2-mac/sand-host-bootstrap.sh --phase start --user "$SAND_USER"`.

These are the steps the script takes, if you would rather run them by hand:

```
sudo launchctl disable system/dev.sand.runner
sudo launchctl kill SIGUSR1 system/dev.sand.runner
tail -f "$SAND_HOME/Library/Logs/sand.log" | grep --line-buffered 'drain to stop'   # until it prints "drain to stop: done"
sudo launchctl bootout system/dev.sand.runner
```

And these serve again:

```
sudo -u "$SAND_USER" rm -f "$SAND_HOME/.local/state/sand/drain-to-stop"
sudo launchctl enable system/dev.sand.runner
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

sand takes no new jobs, lets the running ones finish and stops its VMs, as [Draining to a stop](../README.md#draining-to-a-stop) describes. It then waits instead of exiting, because launchd starts a job whose `KeepAlive` is true again whenever it exits ([launchd.plist(5)](https://keith.github.io/xcode-man-pages/launchd.plist.5.html)), and `bootout` ends it. sand keeps the request in `~/.local/state/sand/drain-to-stop`, and a sand that launchd starts while that file is there, after a crash or a `kickstart`, drains to a stop too instead of serving, until the file is deleted. `disable` comes first so that a reboot during the drain does not start sand at all: a disabled service cannot be loaded until it is enabled again, and that lasts across reboots ([launchctl(1)](https://keith.github.io/xcode-man-pages/launchctl.1.html)). A reboot during the drain still stops sand at once, because launchd stops its jobs at shutdown with SIGTERM and then SIGKILL once `ExitTimeOut` has passed ([launchd.plist(5)](https://keith.github.io/xcode-man-pages/launchd.plist.5.html)), so the jobs that were running fail, as on any stop now. Only a sand whose `sand run --help` names SIGUSR1 knows the request; an older one ends at once without cleaning up, as with a kill, and launchd starts it again.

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

If VMs will not start from the daemon, run sand as a launch agent in the run user's login session instead, as [signed-in-mac.md](signed-in-mac.md) describes. The agent starts when that user signs in, so turn on automatic login for them if the Mac has to start sand by itself, and remove the daemon first. Launch agents need local network access to reach the VMs, so on a Mac where nobody is at the screen to answer the alert, apply the setting above instead, as [The local network question](signed-in-mac.md#the-local-network-question) explains.
