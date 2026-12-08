# Running sand when you sign in

This page goes with the route under [Start when you sign in](../README.md#start-when-you-sign-in) in the README, which installs a launch agent on the Mac you sign in to and work on. sand then starts when you sign in, runs as you, and stops when you sign out. For a Mac that nobody signs in to, start sand at boot instead, as under [Start at boot](../README.md#start-at-boot).

If you only want sand to run while a Terminal window is open, you need none of this. Run `sand run` in Terminal, and sand finds `~/.config/sand/config.yml` by itself.

Run the commands on this page as yourself, in Terminal at the Mac's screen, without `sudo` unless a command includes it. `launchctl` loads the agent into the session at the screen, so over SSH with nobody signed in there is nothing to load it into.

A CI job in a VM can reach services that listen on your Mac, such as a dev server or file sharing. [Hardening a sand host](guest-host-isolation.md) explains how to prevent that.

## How it differs from running at boot

- It starts when you sign in, not at boot, so after a restart sand waits until you sign in again.
- It stops when you sign out, and a job that is still running fails.
- The agent runs as you and writes only to your home folder, so loading it needs no `sudo`. Installing sand by hand as the README does needs `sudo`, and so do shortening the DHCP lease for a busy host, installing Softnet and removing an older setup.
- Your own sign-in unlocks your login keychain, which Tart needs, so the agent needs no launch script to unlock it.
- macOS may ask whether sand may use the local network, which it never asks a daemon. See [The local network question](#the-local-network-question) for what to look for.

## Files

Every file in this table but sand is in your own home folder, such as `/Users/you`.

| File | Path |
| --- | --- |
| Config | `~/.config/sand/config.yml` |
| GitHub App key | `~/.config/sand/github-app.pem` |
| sand | `/opt/homebrew/bin/sand` from Homebrew, or `/usr/local/bin/sand` by hand |
| Launch agent | `~/Library/LaunchAgents/dev.sand.agent.plist` |
| sand's log | `~/Library/Logs/sand.log` |
| What sand prints before its log is open | `~/Library/Logs/sand-launchd.log` |
| Records of runners, and a request to drain to a stop | `~/.local/state/sand` |
| Actions runner downloads | `~/.cache/sand/actions-runner` |
| VMs and images | `~/.tart` |

## The launch agent's file

The route under [Start when you sign in](../README.md#start-when-you-sign-in) in the README downloads this file, `docs/signed-in-mac/dev.sand.agent.plist`, and has you put your user name in it:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!--
  sand's launch agent. It starts sand when this user signs in at the Mac's screen, runs it as this user, and stops
  it when they sign out. Their own sign-in unlocks their login keychain, which Tart needs.

  Replace @USER@ with the short name of the user who signs in and runs sand, everywhere in this file. If that user's
  home folder is not in /Users, write the whole home folder wherever a path below starts with /Users/.
-->
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.sand.agent</string>
	<!-- sand where Homebrew links it. After the install by hand, write /usr/local/bin/sand in its place. -->
	<key>ProgramArguments</key>
	<array>
		<string>/opt/homebrew/bin/sand</string>
		<string>run</string>
		<string>--watch-config</string>
	</array>
	<!-- Only in a session at the Mac's screen, not in one over SSH. -->
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<!-- With no config named above, sand runs sand.yml here if it is there, otherwise .config/sand/config.yml. -->
	<key>WorkingDirectory</key>
	<string>/Users/@USER@</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>/Users/@USER@</string>
		<!-- /usr/local/bin comes before /opt/homebrew/bin, so Tart runs the softnet there, which has the setuid bit, and not Homebrew's. -->
		<key>PATH</key>
		<string>/Users/@USER@/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>SAND_LOG_FILE</key>
		<string>/Users/@USER@/Library/Logs/sand.log</string>
	</dict>
	<!-- launchd starts sand at every sign-in, and again when it exits with an error, at most once every 30 seconds. -->
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<!-- launchd does not throttle the CPU and disk of sand and its VMs. -->
	<key>ProcessType</key>
	<string>Interactive</string>
	<!-- sand gets 60 seconds to stop its VMs before launchd ends it. -->
	<key>ExitTimeOut</key>
	<integer>60</integer>
	<!-- What sand prints before its log is open, such as a config it cannot load. -->
	<key>StandardOutPath</key>
	<string>/Users/@USER@/Library/Logs/sand-launchd.log</string>
	<key>StandardErrorPath</key>
	<string>/Users/@USER@/Library/Logs/sand-launchd.log</string>
</dict>
</plist>
```

launchd starts sand when the agent is loaded and at every sign-in. When sand exits with an error, launchd starts it again, at most once every 30 seconds. When sand exits with status 0, as it does after a SIGTERM that finds no job running, launchd leaves it stopped until your next sign-in or Start, even when something other than Stop sent the signal. `ExitTimeOut` gives sand 60 seconds to stop its VMs before launchd kills it. `Interactive` keeps launchd from throttling the CPU and disk of sand and its VMs. The plist's `PATH` includes `/opt/homebrew/bin`, so sand finds the Tart that Homebrew installed. `/usr/local/bin` comes before it, so Tart runs the `softnet` installed as under [Softnet](../README.md#softnet) in the README, and not Homebrew's, which has no setuid bit.

The agent runs sand in your home folder with no `--config`, so sand finds its config by itself, as `sand run` does in Terminal from your home folder: `sand.yml` in your home folder if it is there, otherwise `~/.config/sand/config.yml`. The commands on this page name `~/.config/sand/config.yml`, so while a `sand.yml` is in your home folder, name that file in them instead. `--watch-config` makes sand reload a changed config by itself. A sand whose `sand run --help` does not list that option exits at once when it gets it, so for such a sand, take that line out of the file.

To load the key with `privateKeyCommand`, as [key-stores.md](key-stores.md) describes, give the program by its full path, because the agent does not read your shell's profile.

## An older setup on this Mac

Two copies of sand would not share the Mac's two macOS VMs, so the route under [Start when you sign in](../README.md#start-when-you-sign-in) first checks that sand is set up to start in no other way. This must report both files missing:

```sh
ls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist
```

The file in `/Library/LaunchDaemons` is the launchd job of [Start at boot](../README.md#start-at-boot), so remove it with the commands under [Uninstall](headless-mac.md#uninstall) in the headless guide. The file in `/Library/LaunchAgents` is an agent that an older version of the headless guide described, which launchd loads for every user who signs in. Unload it and delete it:

```sh
launchctl bootout gui/$(id -u)/dev.sand.runner
sudo rm /Library/LaunchAgents/dev.sand.runner.plist
```

If that agent is also running for another user, it stops when that user signs out.

If you set up `dev.sand.agent` before, from this page or an older form of it, stop it as under [Stop](#stop) before you load its new file.

## The local network question

sand connects to each VM over SSH, and the first time it does, macOS may ask whether sand may find and connect to devices on your local network. Your answer is kept under System Settings > Privacy & Security > Local Network. If sand cannot reach a VM after `vm.ssh.connectMaxRetries` tries (120 by default), it logs a warning that begins `SSH not ready after`, and the `sshError` in it carries ssh's own message, such as `No route to host`. When you see that warning, check that sand is turned on in that setting.

## Status

```sh
launchctl print gui/$(id -u)/dev.sand.agent | grep -E 'state =|last exit code'
tail -n 20 ~/Library/Logs/sand-launchd.log
grep 'running config /' ~/Library/Logs/sand.log | tail -n 1
sand doctor --config ~/.config/sand/config.yml
test -e ~/.local/state/sand/drain-to-stop && echo "sand drains to a stop or has drained to one, and serves nothing"
```

A healthy agent shows `state = running` and `last exit code = (never exited)`, its `sand-launchd.log` is empty or repeats no line, and `sand.log` names the config that sand runs. After sand has stopped, `launchctl print` shows the code it exited with. `sand doctor --config` runs sand's own checks, which also load the GitHub App key. The last line prints only while sand keeps a request to drain to a stop, and a sand that runs then takes no new jobs.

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

sand takes no new jobs, lets the running ones finish and restarts itself, as the README's [Reloading the config](../README.md#reloading-the-config) section describes. A reload keeps the command line and environment that sand started with, and launchd does not read a loaded plist again, so after a change to the plist, stop sand and start it again, as under Stop and Start.

## Upgrade

To upgrade, run `brew upgrade sebdroid/tap/sand`. A plain `brew upgrade` also upgrades sand and Tart under a running sand, unless you pin them as under [Upgrade](headless-mac.md#upgrade) in the headless guide. After the install by hand, run the README's Install block with the other release, which replaces `/usr/local/bin/sand`. Then reload, which lets running jobs finish on the old version. If the warning under Reload applies, stop sand while it is idle and start it again instead, as under Stop and Start, and if you took `--watch-config` out of the plist, put it back first when the new release has it.

## Sign out and fast user switching

- **Sign out.** launchd sends sand SIGTERM when you sign out, so sand stops its VMs as it does at a stop, and a running job fails. If macOS ends sand before it has finished, VMs and runners can be left behind. After you sign in again, stop sand, run `sand destroy --config ~/.config/sand/config.yml` to remove them, and start sand again. `sand destroy` keeps a VM whose runner is still running a job, and then exits 1. sand has to be stopped first, because while it runs it holds the record of on-demand runners and its warm VMs.
- **Fast user switching.** When someone else switches in, your session keeps running in the background, and so do sand and its VMs.

A job that is running when the Mac sleeps is interrupted too, and the README's [Caveats](../README.md#caveats) say how to keep the Mac awake.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/dev.sand.agent
rm ~/Library/LaunchAgents/dev.sand.agent.plist
```

This stops sand, which removes its VMs, and then removes the agent. To remove sand as well, run `brew uninstall sebdroid/tap/sand`, or after the install by hand, run the uninstall line under [By hand](../README.md#by-hand) in the README, or `rm ~/.local/bin/sand` if an earlier form of this page installed it there. For Tart, Softnet, the taps, a second sand formula or pinned formulae, follow the Homebrew steps under [Uninstall](headless-mac.md#uninstall) in the headless guide. Your config, the key, the logs, the images under `~/.tart`, and sand's state in `~/.local/state/sand` and `~/.cache/sand` stay. macOS keeps its entry for sand under System Settings > Privacy & Security > Local Network.

## References

| What it shows | Source |
| --- | --- |
| macOS can ask a launch agent for local network access, but not a launchd daemon | [Apple TN3179, Understanding local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) |
