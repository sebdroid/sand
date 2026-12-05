# Running sand while you are signed in

If sand runs on your own Mac, the Mac you sign in to and work on, it can start when you sign in and keep running until you sign out, without `sudo`. It then runs as a launch agent in your login session, which is what `brew services start` sets up when you run it without `sudo` ([Homebrew's manual](https://github.com/homebrew/brew/blob/main/docs/Manpage.md), under `services`). The setup script for this is [`docs/signed-in-mac/sand-agent-setup.sh`](signed-in-mac/sand-agent-setup.sh), and every file it writes is in your home folder. launchd and macOS keep a few records of their own about the agent, which [Uninstall](#uninstall) lists.

Use the launchd daemon from [headless-mac.md](headless-mac.md) instead if sand has to run on a Mac that nobody signs in to, start at boot before anyone signs in, or run as an account of its own. For an EC2 Mac, read [ec2-mac.md](ec2-mac.md).

If you only want sand to run while a Terminal window is open, you need none of this: start `sand run --config ~/.config/sand/config.yml` in Terminal. macOS allows command-line tools run from Terminal or over SSH to reach the local network, so no question comes up then ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "macOS considerations").

A CI job in a VM can reach services that listen on the Mac itself, such as a dev server or file sharing, and on your own Mac that may matter more than on a CI host. [Keeping jobs away from the Mac](guest-host-isolation.md) explains how to prevent that.

## How it differs from the daemon

- **It starts when you sign in, not at boot.** macOS loads the agents in your `~/Library/LaunchAgents` folder when you sign in ([Creating Launch Daemons and Agents](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)), so after a restart sand waits until you sign in again.
- **It stops when you sign out.** At logout launchd sends SIGTERM to the agents it started ([Creating Launch Daemons and Agents](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)), and sand then tries to stop its VMs and any job in them. See [Sign out, sleep and fast user switching](#sign-out-sleep-and-fast-user-switching).
- **macOS asks before sand can reach its VMs.** Daemons may use the local network without asking, but launch agents may not ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)), so you answer a question once. See [The local network question](#the-local-network-question).
- **Your login keychain is already unlocked.** Tart needs an unlocked login keychain to start a VM on macOS 15 and later ([Tart FAQ](https://tart.run/faq/#headless-machines)). macOS unlocks it when you sign in ([Keychain Access User Guide](https://support.apple.com/guide/keychain-access/aside/glos72713c11/mac)), so the script never touches a keychain, where the daemon's wrapper has to create and unlock one.
- **It needs no `sudo` and no firewall.** The daemon's setup writes to `/usr/local` and `/Library`, and on EC2 adds pf rules. This setup writes only in your home folder. The one exception is Softnet, which needs a one-time step with `sudo` that the script prints and leaves to you.
- **The same two macOS guests.** Apple allows two macOS guests on a Mac at a time, as the README's [VM source](../README.md#vm-source) section says, whichever way sand runs. The script refuses to install the agent while `/Library/LaunchDaemons/dev.sand.runner.plist` is installed, because two copies of sand would not share those two. It also refuses while `/Library/LaunchAgents/dev.sand.runner.plist` is there, the agent that an older version of [headless-mac.md](headless-mac.md) described, because launchd loads the agents in `/Library/LaunchAgents` for every user who signs in ([Creating Launch Daemons and Agents](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)).

## 1. Choose the settings

Open `docs/signed-in-mac/sand-agent-setup.sh` and look at the settings at its top. Each one has a sentence above it, and you choose by commenting lines in or out:

| Setting | What it does |
| --- | --- |
| `SAND_CONFIG` | the config sand runs with, `~/.config/sand/config.yml` unless you change it; `install` makes its folder, readable only by you, when the folder is missing |
| `SAND_TAG` and `SAND_SHA256` | the release to download and the SHA-256 of `sand-macos-arm64.tar.gz` from the [release page](https://github.com/sebdroid/sand/releases); the script checks the download against it |
| `SAND_BIN` | a sand binary you already have, in place of the two above |
| `WATCH_CONFIG` | passes `--watch-config`, so sand reloads a changed config by itself, as the README's [Reloading the config](../README.md#reloading-the-config) describes |
| `INSTALL_TART` | installs Tart 2.42.0 into `~/Applications/tart.app` when no `tart` is found |
| `SOFTNET` | checks that Softnet is installed for a config that sets `vm.run.softnet`, and prints the step with `sudo` if it is not |
| `KEY_FILE` | the GitHub App key you downloaded, which the script copies to `~/.config/sand/github-app.pem` with mode 400 |
| `KEY_COMMAND` | in place of `KEY_FILE`, for a config that loads the key with `privateKeyCommand`; the script then writes no key file |

A config with no GitHub provisioner, such as one with only a script provisioner, needs neither `KEY_FILE` nor `KEY_COMMAND`, so comment out both.

The script looks for `tart` on the agent's `PATH`, which starts with `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`. If it finds none and `INSTALL_TART` is off, it stops and prints how to install Tart with Homebrew, as the README does. With `INSTALL_TART=1` it downloads Tart's release, checks its SHA-256, and puts a small `tart` script in `~/.local/bin` that runs the binary inside the bundle, because Tart's own guide runs that binary and not a copy ([Tart quick start](https://tart.run/quick-start/)). If `~/Applications/tart.app` is there already and the script did not put it there, it stops rather than replace it, and asks you to put that Tart on the `PATH` or move it away.

For the key, a file is the simplest choice. If you would rather keep it in the Keychain, store it as [key-stores.md](key-stores.md#macos-keychain) shows, set `privateKeyCommand` in the config to the `security find-generic-password` command from that page, and comment in `KEY_COMMAND=1` in place of `KEY_FILE`. sand runs that command while you are signed in, when your login keychain is unlocked. The agent does not read your shell's profile, so give the program in `privateKeyCommand` by its full path.

## 2. Install and start

Sign in at the Mac's screen, open Terminal, and run the script from a checkout of this repository, as yourself and without `sudo`:

```
docs/signed-in-mac/sand-agent-setup.sh
```

That runs `--phase all`, which is `install` and then `start`. The phases are:

| Phase | What it does |
| --- | --- |
| `install` | checks for Tart, installs sand into `~/.local/libexec/sand/<tag>` with a link at `~/.local/bin/sand`, copies the key file, runs `sand validate --config`, and writes `~/Library/LaunchAgents/dev.sand.agent.plist` |
| `start` | loads the agent into your login session with `launchctl enable` and `launchctl bootstrap gui/<uid>`, which starts sand; if the agent is loaded already, `launchctl kickstart` starts sand when it has exited, for example after its `stopAfter` runs, and leaves a running one alone ([launchctl(1)](https://keith.github.io/xcode-man-pages/launchctl.1.html)) |
| `stop` | unloads the agent with `launchctl bootout`, waits until sand has stopped its VMs, and disables it so that it stays stopped at your next sign-in |
| `reload` | sends sand SIGHUP, so it lets running jobs finish and restarts itself on its config and binary |
| `status` | says whether the agent is loaded and sand runs, whether `tart` is there, and whether sand has reached a VM |
| `uninstall` | stops sand and removes the agent and what `install` put in `~/.local` and `~/Applications` |

Every phase can be run again. `install` leaves files that already match alone. If it changes the plist while sand runs, it says so, and you apply the change with `stop` and then `start`, which stops sand's VMs and any job in them.

The script refuses to run as root, and `start`, `stop` and `reload` need your login session, the `gui/<uid>` domain that `launchctl` names ([launchctl(1)](https://keith.github.io/xcode-man-pages/launchctl.1.html)). Over SSH without a session at the screen there is no such domain, so they stop with a message. Homebrew loads its agents into the same domain with the same `enable` and `bootstrap` subcommands ([Homebrew's source](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/services/cli.rb)).

macOS tells the user when launch agents are added, and lists the items it tracks this way in System Settings > General > Login Items & Extensions ([Apple Platform Deployment](https://support.apple.com/guide/deployment/manage-login-items-background-tasks-mac-depdca572563/web)). So you may see a notification after `start`. If sand shows up in that list, leave it turned on. Whether it shows up there has not been tried yet.

## The local network question

sand reaches each VM over SSH on the network Tart gives its VMs, and macOS counts that as the local network: a network on an interface that can broadcast, whose traffic is not forwarded by a router ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "Local network operations"). The [Tart FAQ](https://tart.run/faq/#avoiding-the-local-network-permission-pop-up) warns of the same alert when another tool drives Tart. Launch agents need the user's permission for that ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "macOS considerations").

The first time sand tries to reach a VM, macOS shows an alert that asks whether sand may find and connect to devices on your local network. Allow it. macOS records the answer and does not ask again ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)). It may refuse the first attempts before you answer, which does no harm, because sand tries SSH again every second, up to `vm.ssh.connectMaxRetries` times (120 by default), and restarts the VM after that.

The answer is kept for your account in System Settings > Privacy & Security > Local Network, where you can turn sand on or off later ([Mac User Guide](https://support.apple.com/guide/mac-help/control-access-to-your-local-network-mchla4f49138/mac)). If you chose not to allow it, turn sand on there. On macOS 27.2 and later the list also has buttons to remove an entry, so that macOS asks again ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "Reset local network state").

macOS identifies a program for this by its code signature and its executable's UUID, and works best with programs signed with an identity that Apple issued ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "Build-time considerations"). sand's release binary does not carry such a signature, so after an upgrade macOS may treat the new binary as a new program and ask again. The agent starts the sand binary itself, without a wrapper script in between, so that the program macOS asks about is sand. Which name the alert shows, and whether an upgrade brings it back, have not been tried yet.

If you would rather not answer an alert, macOS 15.5 and later can treat chosen networks as if they were not local, for every program on the Mac. This needs `sudo` and a restart ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "macOS considerations" and "Historical considerations"), and the [Tart FAQ](https://tart.run/faq/#avoiding-the-local-network-permission-pop-up) suggests it for the private ranges:

```
sudo defaults write com.apple.network.local-network AllowedEthernetLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
sudo defaults write com.apple.network.local-network AllowedWiFiLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
```

On your own Mac, think about what that opens: these ranges usually hold your home or office network too, and every program could then reach it without asking. You can give a narrower range instead, the one your VMs get, which `ifconfig` shows on the bridge interface, usually `bridge100`, while a VM runs. The script never sets this.

## 3. Check on it

```
docs/signed-in-mac/sand-agent-setup.sh --phase status
```

`status` exits 1 when something is wrong and says what. When sand has tried to reach its VMs over SSH since it last started and has not reached one, it says so in plain words and points to the alert and the setting above. It reads this from sand's log, so it counts only what sand has logged since its last `=== sand run start ===` line.

For sand's own checks, which also load the GitHub App key, run `sand doctor --config ~/.config/sand/config.yml` with the binary that `status` names.

## Stop, restart and upgrade

```
docs/signed-in-mac/sand-agent-setup.sh --phase stop
docs/signed-in-mac/sand-agent-setup.sh --phase start
```

`stop` sends sand SIGTERM through `launchctl bootout`, and sand stops its VMs and removes their GitHub registrations, which takes up to 45 seconds. The plist gives it 60 (`ExitTimeOut`) before launchd sends SIGKILL ([launchd.plist(5)](https://keith.github.io/xcode-man-pages/launchd.plist.5.html)). A stop makes any running job fail at once with the runner's shutdown message, so do it while sand is idle. `stop` also runs `launchctl disable`, which lasts across restarts until `start` runs `launchctl enable` ([launchctl(1)](https://keith.github.io/xcode-man-pages/launchctl.1.html)).

To let the running jobs finish before sand stops, ask it to drain to a stop:

```
launchctl kill SIGUSR1 gui/$(id -u)/dev.sand.agent
```

sand takes no new jobs, lets the running ones finish and stops its VMs, and then logs a line in `sand.log` that starts with `drain to stop: done`. It does not exit after that, but waits, serving nothing, until you run `--phase stop`. A sand that starts again before then, for example at your next sign-in, serves nothing either. After that, `--phase start` deletes the request sand kept and serves again. [Draining to a stop](../README.md#draining-to-a-stop) has the rest.

To upgrade, set the new `SAND_TAG` and `SAND_SHA256`, run `--phase install`, which moves the link in `~/.local/bin`, and then `--phase reload`. sand lets its running jobs finish and restarts itself on the new binary, as [Reloading the config](../README.md#reloading-the-config) describes. A changed `SAND_CONFIG`, `WATCH_CONFIG` or `SAND_BIN` changes the plist and needs `stop` and `start` instead.

If sand was killed hard, `sand destroy --config ~/.config/sand/config.yml` removes leftover VMs and the runners recorded in `~/.local/state/sand`. It keeps a VM whose runner is still running a job, and then exits 1.

## Sign out, sleep and fast user switching

- **Sign out.** launchd sends SIGTERM to your agents when you sign out ([Creating Launch Daemons and Agents](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)), so sand tries to stop its VMs, and any running job fails, as with `stop`. During a logout, `loginwindow` ends a process that does not quit with SIGKILL, which no process can catch ([TN2083](https://developer.apple.com/library/archive/technotes/tn2083/_index.html)), and how long it gives sand, and whether that is the 60 seconds of `ExitTimeOut`, has not been tried. If sand was killed before it finished, VMs can be left behind: after you sign in again, run `--phase stop`, then `sand destroy --config ~/.config/sand/config.yml`, then `--phase start`. sand starts again by itself when you sign in, because the agent is still installed.
- **Sleep.** What system sleep does to sand and its VMs has not been tried, and the Apple pages linked here do not describe it. Expect a running job to be interrupted and queued jobs to wait until the Mac wakes. How GitHub treats a runner whose Mac slept has not been tried either. To keep the Mac awake, turn on "Prevent automatic sleeping when the display is off" in System Settings > Energy, or on a laptop "Prevent automatic sleeping on power adapter when the display is off" under Battery > Options ([Mac User Guide](https://support.apple.com/guide/mac-help/prevent-your-mac-from-sleeping-mchle41a6ccd/mac)). `caffeinate -i -w <pid>` in Terminal keeps the Mac from idle sleep until the process with that pid exits ([caffeinate(8)](https://keith.github.io/xcode-man-pages/caffeinate.8.html)), and `status` prints sand's pid.
- **Fast user switching.** When someone else switches in, your session keeps running in the background ([Supporting Fast User Switching](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPMultipleUsers/Concepts/FastUserSwitching.html)), and so do sand and its VMs.

## Logs

```
tail -f ~/Library/Logs/sand.log
tail -f ~/Library/Logs/sand-launchd.log
launchctl print gui/$(id -u)/dev.sand.agent
```

`sand.log` is sand's own log, which the plist names with `SAND_LOG_FILE`, as the README's [Logs](../README.md#logs) section describes. `sand-launchd.log` holds what sand prints before it opens its log, such as a config it cannot load. Neither file is rotated.

## Uninstall

```
docs/signed-in-mac/sand-agent-setup.sh --phase uninstall
```

This stops sand, removes `~/Library/LaunchAgents/dev.sand.agent.plist`, the link at `~/.local/bin/sand`, `~/.local/libexec/sand`, and Tart when the script installed it. It keeps your config, the key file, the logs, the VMs and images under `~/.tart`, and sand's state under `~/.local/state/sand` and `~/.cache/sand`, and prints their paths.

Some records are kept by macOS itself, outside your home folder, and the script leaves them alone:

- launchd keeps whether `dev.sand.agent` is enabled or disabled, which `launchctl enable` and `launchctl disable` set and which lasts across restarts ([launchctl(1)](https://keith.github.io/xcode-man-pages/launchctl.1.html)). `launchctl print-disabled gui/$(id -u)` shows it. A label with no plist does nothing, and if you install again, `start` enables it before it loads the agent.
- The Local Network entry for sand stays in System Settings > Privacy & Security > Local Network. On macOS 27.2 and later you can remove it there ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy), under "Reset local network state").
- If sand was listed in System Settings > General > Login Items & Extensions, check that the entry has gone.

## What the agent's definition says

The plist is [`docs/signed-in-mac/dev.sand.agent.plist`](signed-in-mac/dev.sand.agent.plist), with the paths filled in by `install`. Each key is described in [launchd.plist(5)](https://keith.github.io/xcode-man-pages/launchd.plist.5.html):

- `ProgramArguments` runs `sand run --config <SAND_CONFIG>`, with `--watch-config` when that setting is on and the installed sand lists it in `sand run --help`.
- `LimitLoadToSessionType` is `Aqua`, the session of a user signed in at the screen. It is also what launchd assumes for an agent without the key ([TN2083](https://developer.apple.com/library/archive/technotes/tn2083/_index.html)), and the plist says it so that nobody has to know that.
- `RunAtLoad` starts sand as soon as the agent is loaded, at `start` and at every sign-in.
- `KeepAlive` with `SuccessfulExit` set to false starts sand again whenever it exits with a status other than 0. sand exits 0 only when it has finished, for example after every `stopAfter` run, or when it is stopped after a drain to a stop or while no job was running, so a config that is meant to end, or a sand that drained to a stop, is not started over. A SIGTERM sent to an idle sand by something other than `stop` therefore also leaves it stopped until your next sign-in or `start`. A config it cannot load makes it exit 78, and launchd then tries again.
- `ThrottleInterval` is 30, so launchd starts sand at most once every 30 seconds, as for the daemon.
- `ProcessType` is `Interactive`. Without it, launchd applies light resource limits that throttle the job's CPU and I/O, and the VMs run under sand.
- `ExitTimeOut` is 60, which leaves sand's 45 seconds of cleanup room before launchd sends SIGKILL.
- `EnvironmentVariables` sets `HOME`, a `PATH` that finds `tart`, `ssh` and `scp`, and `SAND_LOG_FILE`. There is no `UserName`, because launchd ignores it for agents, which run as the user whose session they are in.
- `StandardOutPath` and `StandardErrorPath` go to `~/Library/Logs/sand-launchd.log`.
