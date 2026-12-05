# Running sand while you are signed in

This guide sets sand up as a launch agent on the Mac you sign in to and work on. sand then starts when you sign in, runs as you, and stops when you sign out. For a Mac that nobody signs in to, use the launchd daemon in [headless-mac.md](headless-mac.md) instead, and for an EC2 Mac, read [ec2-mac.md](ec2-mac.md).

If you only want sand to run while a Terminal window is open, you need none of this. Run `sand run` in Terminal, and sand finds `~/.config/sand/config.yml` by itself.

A CI job in a VM can reach services that listen on your Mac, such as a dev server or file sharing. [Keeping jobs away from the Mac](guest-host-isolation.md) explains how to prevent that.

## How it differs from the daemon

- It starts when you sign in, not at boot, so after a restart sand waits until you sign in again.
- It stops when you sign out, and a job that is still running is lost.
- It runs as you and writes only to your home folder, so it needs no `sudo`, except to install Softnet or to remove an older setup.
- macOS may ask whether sand may use the local network, which it never asks a daemon. [The local network question](#the-local-network-question) says what to look for.

## Before you start

- Sign in at the Mac's screen and open Terminal there. Run the commands on this page as yourself, without `sudo` unless a command includes it. `launchctl` loads the agent into the session at the screen, so over SSH with nobody signed in there is nothing to load it into.
- Check that no other sand is set up under launchd on this Mac. This command should report both files as missing:

  ```sh
  ls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist
  ```

  If either file exists, remove that setup first. A Mac runs at most two macOS VMs at a time, and two copies of sand would not share them. The file in `/Library/LaunchDaemons` is the daemon from the headless guide, so remove it with the commands under Uninstall there. The file in `/Library/LaunchAgents` is an agent that an older version of the headless guide described, which launchd loads for every user who signs in. Unload it and delete it:

  ```sh
  launchctl bootout gui/$(id -u)/dev.sand.runner
  sudo rm /Library/LaunchAgents/dev.sand.runner.plist
  ```

  If that agent is also running for another user, it stops when that user signs out.
- Register your GitHub App and download its private key, as the README's [GitHub App](../README.md#github-app) section describes. Save your config, such as the one in the README's [Quick start](../README.md#quick-start), as `~/.config/sand/config.yml`. It names the key as `privateKeyPath: ~/.config/sand/github-app.pem`, where step 3 puts it.
- Pick a release on the [releases page](https://github.com/sebdroid/sand/releases) and note its tag and the SHA-256 of `sand-macos-arm64.tar.gz`.
- Clone this repository and stay in its folder, because step 4 reads the agent's template from it:

  ```sh
  git clone https://github.com/sebdroid/sand.git && cd sand
  ```

Set these in the shell you use for the steps. `KEY_FILE` is the key your browser downloaded from GitHub. If you open a new Terminal window during the steps, go back to the repository's folder and set them again. The commands under Status and Sign out use `CONFIG` too.

```sh
SAND_TAG=<tag>
SAND_SHA256=<sha-256 of sand-macos-arm64.tar.gz>
KEY_FILE=~/Downloads/my-app.private-key.pem
CONFIG=~/.config/sand/config.yml
```

## Files

Every file in this table is in your own home folder, such as `/Users/you`.

| File | Path |
| --- | --- |
| Config | `~/.config/sand/config.yml` |
| GitHub App key | `~/.config/sand/github-app.pem` |
| sand | `~/.local/bin/sand` |
| Launch agent | `~/Library/LaunchAgents/dev.sand.agent.plist` |
| sand's log | `~/Library/Logs/sand.log` |
| What sand prints before its log is open | `~/Library/Logs/sand-launchd.log` |
| Record of on-demand runners | `~/.local/state/sand` |
| Actions runner downloads | `~/.cache/sand/actions-runner` |
| VMs and images | `~/.tart` |

## 1. Install Tart

Install Tart with Homebrew. The agent finds it, because the agent's `PATH` includes `/opt/homebrew/bin`:

```sh
brew install openai/tools/tart
```

If a runner in your config sets `vm.run.softnet`, also install [Softnet](https://github.com/openai/softnet) 0.26.0, which needs macOS 26 or later. This block uses `sudo`, because `softnet` runs as root through its setuid bit:

```sh
(
  cd "$(mktemp -d)" &&
  curl -fsSLO https://github.com/openai/softnet/releases/download/0.26.0/softnet.tar.gz &&
  echo "8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82  softnet.tar.gz" | shasum -a 256 -c - &&
  tar -xzf softnet.tar.gz softnet &&
  sudo install -d -m 755 /usr/local/bin &&
  sudo install -m 4755 -o root -g wheel softnet /usr/local/bin/softnet
)
```

## 2. Install sand

Download the release, check it against its SHA-256, and install it in `~/.local/bin`:

```sh
(
  cd "$(mktemp -d)" &&
  curl -fsSLO "https://github.com/sebdroid/sand/releases/download/$SAND_TAG/sand-macos-arm64.tar.gz" &&
  echo "$SAND_SHA256  sand-macos-arm64.tar.gz" | shasum -a 256 -c - &&
  tar -xzf sand-macos-arm64.tar.gz sand &&
  install -d ~/.local/bin &&
  install -m 755 sand ~/.local/bin/sand
)
```

Each command runs only when the one before it worked, so a download that fails the check installs nothing. The parentheses keep your shell in the repository's folder, which step 4 needs.

## 3. Put the key in place

Make sand's config folder readable only by you, and copy the key into it with mode 400:

```sh
mkdir -p ~/.config/sand &&
  chmod 700 ~/.config/sand &&
  install -m 400 "$KEY_FILE" ~/.config/sand/github-app.pem
```

To keep the key in your login keychain instead, store it as [key-stores.md](key-stores.md#macos-keychain) shows, set `privateKeyCommand` in place of `privateKeyPath`, and skip this step. Give the program in `privateKeyCommand` by its full path, because the agent does not read your shell's profile. A config that uses only a custom provisioner script needs no key, so skip this step for it too.

## 4. Install and start the launch agent

This is the agent's template, `docs/signed-in-mac/dev.sand.agent.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.sand.agent</string>
	<key>ProgramArguments</key>
	<array>
		<string>@SAND@</string>
		<string>run</string>
		<string>@WATCH_CONFIG@</string>
		<string>--config</string>
		<string>@CONFIG@</string>
	</array>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>WorkingDirectory</key>
	<string>@HOME@</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>@HOME@</string>
		<key>PATH</key>
		<string>@HOME@/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>SAND_LOG_FILE</key>
		<string>@HOME@/Library/Logs/sand.log</string>
	</dict>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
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

The commands below replace `@SAND@`, `@CONFIG@` and `@HOME@` with the full paths of sand, your config and your home folder. `@WATCH_CONFIG@` becomes `--watch-config`, so that sand reloads a changed config by itself, and its line is removed when the installed sand does not have that option. The commands use sed, so they write a broken plist if the path of your home folder or your config contains `&`, `|`, `<` or `>`.

launchd starts sand when the agent is loaded and at every sign-in. When sand exits with an error, launchd starts it again, at most once every 30 seconds. When sand exits with status 0, for example once every `stopAfter` entry has finished, launchd leaves it stopped. `ExitTimeOut` gives sand 60 seconds to stop its VMs before launchd kills it. `Interactive` keeps launchd from throttling the CPU and disk of sand and its VMs.

Check the config, then write the plist and load the agent, which starts sand. If you run this step again while the agent is loaded, stop it first, as under Stop.

```sh
if ~/.local/bin/sand run --help | grep -q -- --watch-config; then
  WATCH='s|@WATCH_CONFIG@|--watch-config|'
else
  WATCH='/@WATCH_CONFIG@/d'
fi
mkdir -p ~/Library/LaunchAgents
~/.local/bin/sand validate --config "$CONFIG" &&
  sed -e "$WATCH" -e "s|@SAND@|$HOME/.local/bin/sand|g" -e "s|@CONFIG@|$CONFIG|g" -e "s|@HOME@|$HOME|g" \
    docs/signed-in-mac/dev.sand.agent.plist > ~/Library/LaunchAgents/dev.sand.agent.plist &&
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist
```

If `sand validate` reports an error, nothing is written or loaded, so fix the config and run the block again.

macOS may tell you that a background item was added. If sand is listed under System Settings > General > Login Items & Extensions, leave it turned on.

## The local network question

sand connects to each VM over SSH, and the first time it does, macOS may ask whether sand may find and connect to devices on your local network. Your answer is kept under System Settings > Privacy & Security > Local Network. If sand cannot reach a VM after `vm.ssh.connectMaxRetries` tries (120 by default), it logs a warning that begins `SSH not ready after`, and the `sshError` in it carries ssh's own message, such as `No route to host`. When you see that warning, check that sand is turned on in that setting.

## Status

```sh
launchctl print gui/$(id -u)/dev.sand.agent
~/.local/bin/sand doctor --config "$CONFIG"
```

While sand runs, `launchctl print` shows `state = running` and sand's `pid`, and after sand has stopped it shows the `last exit code`. `sand doctor --config` runs sand's own checks, which also load the GitHub App key.

## Logs

```sh
tail -f ~/Library/Logs/sand.log
tail -f ~/Library/Logs/sand-launchd.log
```

`sand.log` is sand's own log, which the plist names with `SAND_LOG_FILE`, as the README's [Logs](../README.md#logs) section describes. `sand-launchd.log` holds what sand prints before it opens its log, such as a config it cannot load. Neither file is rotated.

## Stop

```sh
launchctl bootout gui/$(id -u)/dev.sand.agent
while launchctl print gui/$(id -u)/dev.sand.agent >/dev/null 2>&1; do sleep 2; done
```

`bootout` sends sand SIGTERM, and sand stops its VMs and removes their runners from GitHub before it exits, which takes up to 45 seconds. `bootout` can return before that, so the second line waits until launchd has unloaded the agent. A stop ends any running jobs, so stop sand while it is idle.

The plist stays in `~/Library/LaunchAgents`, so sand starts again at your next sign-in. To keep it from starting then, move the plist out of that folder.

## Start

After a stop, load the agent again, which starts sand. If you moved the plist out of `~/Library/LaunchAgents`, move it back first.

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist
```

When the agent is still loaded but sand has exited, for example after its `stopAfter` entries finished, `bootstrap` fails. Start sand with `kickstart` instead, which leaves a running sand alone:

```sh
launchctl kickstart gui/$(id -u)/dev.sand.agent
```

## Reload

> [!WARNING]
> Before you send SIGHUP, run `pgrep -lf 'sand run'` and check that sand was started with `--watch-config`. An older sand cannot reload, so SIGHUP stops it at once and the jobs it was running are lost. If the option is missing, stop and start sand while it is idle instead.

To apply a changed config, a rotated key or a new sand binary without losing a job, send sand SIGHUP:

```sh
launchctl kill SIGHUP gui/$(id -u)/dev.sand.agent
```

sand takes no new jobs, lets the running ones finish and restarts itself, as [Reloading the config](../README.md#reloading-the-config) describes. A reload keeps the command line and environment that sand started with, and launchd does not read a loaded plist again, so a change to the plist needs a stop and then step 4 again.

## Upgrade

To upgrade or roll back, set `SAND_TAG` and `SAND_SHA256` to the other release and run step 2 again, which replaces `~/.local/bin/sand`. Then reload, which lets running jobs finish on the old version. If the warning under Reload applies, stop sand while it is idle and run step 4 again instead, so that the plist passes `--watch-config` when the new release has it.

## Sign out, sleep and fast user switching

- **Sign out.** launchd sends sand SIGTERM when you sign out, so sand stops its VMs as it does at a stop, and a running job is lost. If macOS ends sand before it has finished, VMs and on-demand runners can be left behind. After you sign in again, stop sand, run `~/.local/bin/sand destroy --config "$CONFIG"` to remove them, and start sand again. sand has to be stopped first, because while it runs it holds the record of on-demand runners.
- **Sleep.** Expect a job that is running when the Mac sleeps to be interrupted. To keep the Mac awake, turn on "Prevent automatic sleeping when the display is off" in System Settings > Energy. On a laptop, turn on "Prevent automatic sleeping on power adapter when the display is off" in System Settings > Battery > Options. `caffeinate -i -w <pid>`, with the pid that `launchctl print` shows, keeps the Mac from idle sleep until sand exits.
- **Fast user switching.** When someone else switches in, your session keeps running in the background, and so do sand and its VMs.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/dev.sand.agent
rm ~/Library/LaunchAgents/dev.sand.agent.plist ~/.local/bin/sand
```

This stops sand, which removes its VMs, and then removes the agent and sand. Your config, the key, the logs, the images under `~/.tart`, and sand's state in `~/.local/state/sand` and `~/.cache/sand` stay. macOS keeps its entry for sand under System Settings > Privacy & Security > Local Network.

## References

| What it shows | Source |
| --- | --- |
| macOS can ask a launch agent for local network access, but not a launchd daemon | [Apple TN3179, Understanding local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) |
