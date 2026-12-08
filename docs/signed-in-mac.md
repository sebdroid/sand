# Running sand when you sign in

This guide adds a launch agent to the README's [Install](../README.md#install) and [Quick start](../README.md#quick-start), on the Mac you sign in to and work on. sand then starts when you sign in, runs as you, and stops when you sign out. For a Mac that nobody signs in to, or an EC2 Mac, use the launchd job in [headless-mac.md](headless-mac.md) instead.

If you only want sand to run while a Terminal window is open, you need none of this. Run `sand run` in Terminal, and sand finds `~/.config/sand/config.yml` by itself.

A CI job in a VM can reach services that listen on your Mac, such as a dev server or file sharing. [Hardening a sand host](guest-host-isolation.md) explains how to prevent that.

## How it differs from running at boot

- It starts when you sign in, not at boot, so after a restart sand waits until you sign in again.
- It stops when you sign out, and a job that is still running fails.
- The agent runs as you and writes only to your home folder, so loading it needs no `sudo`. Installing sand by hand as the README does needs `sudo`, and so do shortening the DHCP lease for a busy host, installing Softnet and removing an older setup.
- macOS may ask whether sand may use the local network, which it never asks a daemon. See [The local network question](#the-local-network-question) for what to look for.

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
- Install sand and Tart as the README's Install describes, which on macOS 26 or later takes these lines:

  ```sh
  brew tap openai/tools
  brew trust openai/tools
  brew tap sebdroid/tap
  brew trust sebdroid/tap
  brew install sebdroid/tap/sand
  ```

- Put the key and config in place as the README's Quick start describes. The config is then `~/.config/sand/config.yml`, and it names the key as `privateKeyPath: ~/.config/sand/github-app.pem`.
- If a runner in your config sets `vm.run.softnet`, install Softnet with the steps under [Installing Softnet](guest-host-isolation.md#installing-softnet).
- Stop any `sand run` that is still open in a Terminal window from the Quick start, with Control-C. While it runs, it holds the record of on-demand runners, so the agent's sand would exit and launchd would start it again every 30 seconds.
- Clone this repository and stay in its folder, because the agent's template is in it:

  ```sh
  git clone https://github.com/sebdroid/sand.git && cd sand
  ```

Set these in the shell you use for the steps. If you open a new Terminal window, go back to the repository's folder and set them again. The commands under Status and Sign out use them too.

```sh
CONFIG=~/.config/sand/config.yml
SAND=/opt/homebrew/bin/sand
```

After the README's install by hand, set `SAND=/usr/local/bin/sand` instead, and for a `sand@<version>` formula, `SAND=/opt/homebrew/opt/sand@<version>/bin/sand`.

On macOS 15, to install sand without `sudo`, install it in `~/.local/bin` with this block in place of the README's, with `SAND_TAG` and `SAND_SHA256` set as the README's Install sets them, and set `SAND=~/.local/bin/sand` above. Each command runs only when the one before it worked, so a download that fails the check installs nothing:

```sh
(
  cd "$(mktemp -d)" &&
  curl -fsSLO "https://github.com/sebdroid/sand/releases/download/$SAND_TAG/sand-macos-arm64" &&
  echo "$SAND_SHA256  sand-macos-arm64" | shasum -a 256 -c - &&
  install -d ~/.local/bin &&
  install -m 755 sand-macos-arm64 ~/.local/bin/sand
)
```

## Files

Every file in this table but sand is in your own home folder, such as `/Users/you`.

| File | Path |
| --- | --- |
| Config | `~/.config/sand/config.yml` |
| GitHub App key | `~/.config/sand/github-app.pem` |
| sand | `/opt/homebrew/bin/sand` from Homebrew, `/usr/local/libexec/sand/<tag>/sand` linked from `/usr/local/bin/sand` by hand, or `~/.local/bin/sand` |
| Launch agent | `~/Library/LaunchAgents/dev.sand.agent.plist` |
| sand's log | `~/Library/Logs/sand.log` |
| What sand prints before its log is open | `~/Library/Logs/sand-launchd.log` |
| Records of runners, and a request to drain to a stop | `~/.local/state/sand` |
| Actions runner downloads | `~/.cache/sand/actions-runner` |
| VMs and images | `~/.tart` |

## Install and start the launch agent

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
		<string>@HOME@/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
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

launchd starts sand when the agent is loaded and at every sign-in. When sand exits with an error, launchd starts it again, at most once every 30 seconds. When sand exits with status 0, as it does after a SIGTERM that finds no job running, launchd leaves it stopped until your next sign-in or Start, even when something other than Stop sent the signal. `ExitTimeOut` gives sand 60 seconds to stop its VMs before launchd kills it. `Interactive` keeps launchd from throttling the CPU and disk of sand and its VMs. The plist's `PATH` includes `/opt/homebrew/bin`, so sand finds the Tart that Homebrew installed. `/usr/local/bin` comes before it, so Tart runs the `softnet` from [Installing Softnet](guest-host-isolation.md#installing-softnet) and not Homebrew's, which has no setuid bit.

Check the config, then write the plist and load the agent, which starts sand. If you run this block again while the agent is loaded, stop it first, as under Stop.

```sh
if "$SAND" run --help | grep -q -- --watch-config; then
  WATCH='s|@WATCH_CONFIG@|--watch-config|'
else
  WATCH='/@WATCH_CONFIG@/d'
fi
mkdir -p ~/Library/LaunchAgents
"$SAND" validate --config "$CONFIG" &&
  sed -e "$WATCH" -e "s|@SAND@|$SAND|g" -e "s|@CONFIG@|$CONFIG|g" -e "s|@HOME@|$HOME|g" \
    docs/signed-in-mac/dev.sand.agent.plist > ~/Library/LaunchAgents/dev.sand.agent.plist &&
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist
```

If `sand validate` reports an error, nothing is written or loaded, so fix the config and run the block again.

macOS may tell you that a background item was added. If sand is listed under System Settings > General > Login Items & Extensions, leave it turned on.

To load the key with `privateKeyCommand`, as [key-stores.md](key-stores.md) describes, give the program by its full path, because the agent does not read your shell's profile.

## The local network question

sand connects to each VM over SSH, and the first time it does, macOS may ask whether sand may find and connect to devices on your local network. Your answer is kept under System Settings > Privacy & Security > Local Network. If sand cannot reach a VM after `vm.ssh.connectMaxRetries` tries (120 by default), it logs a warning that begins `SSH not ready after`, and the `sshError` in it carries ssh's own message, such as `No route to host`. When you see that warning, check that sand is turned on in that setting.

## Status

```sh
launchctl print gui/$(id -u)/dev.sand.agent
"$SAND" doctor --config "$CONFIG"
test -e ~/.local/state/sand/drain-to-stop && echo "sand drains to a stop or has drained to one, and serves nothing"
```

While sand runs, `launchctl print` shows `state = running` and sand's `pid`, and after sand has stopped it shows the `last exit code`. `sand doctor --config` runs sand's own checks, which also load the GitHub App key. The last line prints only while sand keeps a request to drain to a stop, and a sand that runs then takes no new jobs.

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

`bootout` sends sand SIGTERM, and sand stops its VMs and removes their runners from GitHub before it exits, which takes up to 45 seconds. `bootout` can return before that, so the second line waits until launchd has unloaded the agent. A stop makes any running job fail at once with the runner's shutdown message, so stop sand while it is idle, or let it drain to a stop first.

The plist stays in `~/Library/LaunchAgents`, so sand starts again at your next sign-in. To keep it from starting then, move the plist out of that folder.

## Drain to a stop

To stop sand without failing a job, ask it to drain to a stop:

```sh
launchctl kill SIGUSR1 gui/$(id -u)/dev.sand.agent
```

sand takes no new jobs, lets the running ones finish and stops its VMs, and then writes a line to `sand.log` that starts with `drain to stop: done`. It does not exit after that, but waits, serving nothing, until you stop it as under Stop. sand keeps the request in `~/.local/state/sand/drain-to-stop`, so a sand that starts again before then, for example at your next sign-in, serves nothing either. After that, Start deletes the request sand kept and serves again. Only a sand whose `sand run --help` names SIGUSR1 can drain, and an older one ends at once without cleaning up. The README's [Draining to a stop](../README.md#draining-to-a-stop) section has the rest.

## Start

After a stop, delete the request that a drain to a stop leaves, then load the agent again, which starts sand. If you moved the plist out of `~/Library/LaunchAgents`, move it back first.

```sh
rm -f ~/.local/state/sand/drain-to-stop
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist
```

The request goes first, because a sand that starts while it is there drains to a stop at once and serves nothing.

When the agent is still loaded but sand has exited, for example after a SIGTERM that found no job running, `bootstrap` fails. Delete the request here too, and start sand with `kickstart` instead, which leaves a running sand alone:

```sh
rm -f ~/.local/state/sand/drain-to-stop
launchctl kickstart gui/$(id -u)/dev.sand.agent
```

A sand that drained to a stop still runs, so `kickstart` leaves it serving nothing. Stop it and use the block above instead.

## Reload

> [!WARNING]
> Before you send SIGHUP, run `pgrep -lf 'sand run'` and check that sand was started with `--watch-config`. An older sand cannot reload, so SIGHUP stops it at once and the jobs it was running are lost. If the option is missing, stop and start sand while it is idle instead.

To apply a changed config, a rotated key or a new sand binary without losing a job, send sand SIGHUP:

```sh
launchctl kill SIGHUP gui/$(id -u)/dev.sand.agent
```

sand takes no new jobs, lets the running ones finish and restarts itself, as the README's [Reloading the config](../README.md#reloading-the-config) section describes. A reload keeps the command line and environment that sand started with, and launchd does not read a loaded plist again, so a change to the plist needs a stop and then the block under Install and start the launch agent again.

## Upgrade

To upgrade, run `brew upgrade sebdroid/tap/sand`. A plain `brew upgrade` also upgrades sand and Tart under a running sand, unless you pin them as under [Upgrade](headless-mac.md#upgrade) in the headless guide. After the install by hand, run the README's Install block with the other release, which moves `/usr/local/bin/sand` to it, or the `~/.local/bin` block under Before you start. Then reload, which lets running jobs finish on the old version. If the warning under Reload applies, stop sand while it is idle and install the agent again instead, so that the plist passes `--watch-config` when the new release has it.

## Sign out and fast user switching

- **Sign out.** launchd sends sand SIGTERM when you sign out, so sand stops its VMs as it does at a stop, and a running job fails. If macOS ends sand before it has finished, VMs and runners can be left behind. After you sign in again, stop sand, run `"$SAND" destroy --config "$CONFIG"` to remove them, and start sand again. `sand destroy` keeps a VM whose runner is still running a job, and then exits 1. sand has to be stopped first, because while it runs it holds the record of on-demand runners and its warm VMs.
- **Fast user switching.** When someone else switches in, your session keeps running in the background, and so do sand and its VMs.

A job that is running when the Mac sleeps is interrupted too, and the README's [Caveats](../README.md#caveats) say how to keep the Mac awake.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/dev.sand.agent
rm ~/Library/LaunchAgents/dev.sand.agent.plist
```

This stops sand, which removes its VMs, and then removes the agent. To remove sand as well, run `brew uninstall sebdroid/tap/sand`, or after the install by hand, run the uninstall line at the end of the README's Install, or `rm ~/.local/bin/sand` if you installed it there. For Tart, Softnet, the taps, a second sand formula or pinned formulae, follow the Homebrew steps under [Uninstall](headless-mac.md#uninstall) in the headless guide. Your config, the key, the logs, the images under `~/.tart`, and sand's state in `~/.local/state/sand` and `~/.cache/sand` stay. macOS keeps its entry for sand under System Settings > Privacy & Security > Local Network.

## References

| What it shows | Source |
| --- | --- |
| macOS can ask a launch agent for local network access, but not a launchd daemon | [Apple TN3179, Understanding local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) |
