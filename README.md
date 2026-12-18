# sand

sand runs ephemeral GitHub Actions runners in Tart virtual machines on an Apple silicon Mac. Each runner gets a fresh macOS or Linux VM for one job, and sand removes the VM and its GitHub registration when the job is done. sand can keep VMs booted and waiting, or boot them only when GitHub has a queued job for them.

> [!WARNING]
> A self-hosted runner runs whatever code the workflows that reach it contain. A job in a sand VM can reach services on the Mac and on your local network unless the runner uses Softnet, so do not offer sand runners to public repositories. [Hardening a sand host](docs/guest-host-isolation.md) explains what a job can reach and how to close it off.

## Requirements

- A Mac with Apple silicon and macOS 15 or later.
- [Tart](https://github.com/openai/tart), which sand creates and runs every VM with, and sand itself, both from Homebrew on macOS 26 or later, or by hand on macOS 15, as under [Install](#install).
- Free disk for the VM images, which take tens of gigabytes each.
- A GitHub App that can register runners for your organization or repositories. The [GitHub App](#github-app) section says how to set one up.

## Install

### With Homebrew

On macOS 26 or later, install sand with Homebrew, which brings Tart. Install Homebrew first if you have none, as [Homebrew's installation page](https://docs.brew.sh/Installation) describes. Run these as your own admin account, which owns Homebrew, and not as root or as a user that runs sand:

```sh
brew tap openai/tools
brew trust openai/tools
brew tap sebdroid/tap
brew trust sebdroid/tap
brew install sebdroid/tap/sand
```

Homebrew loads a formula only from a tap you trust: Tart comes from `openai/tools` and sand from `sebdroid/tap`. With a current Homebrew, the install can end with `Error: Failed to fix install linkage` for Tart, which still leaves everything installed, and `tart --version` then prints a version.

To upgrade, run `brew upgrade sebdroid/tap/sand`, and then reload a sand that is running, as under [Reloading the config](#reloading-the-config), since it stays the older version until then. To install one exact release, such as `v1.2.3`, run `brew install sebdroid/tap/sand@1.2.3` and then `brew link sebdroid/tap/sand@1.2.3`, which links it in place of `sand`. To uninstall, first remove your launch agent or launchd job, then run `brew uninstall sebdroid/tap/sand`.

If you installed sand and Tart by hand before, remove them first with the uninstall lines under [By hand](#by-hand), because the launchd job runs `/usr/local/bin/sand` in place of Homebrew's, and it and the launch agent find `/usr/local/bin/tart` first.

### By hand

On macOS 15, or without Homebrew, install sand from its release. Pick a release on the [releases page](https://github.com/sebdroid/sand/releases), and set its tag and the SHA-256 that the page shows next to `sand-macos-arm64`, without the `sha256:` in front. This block downloads sand, checks it and installs it as `/usr/local/bin/sand`:

```sh
SAND_TAG=<tag>
SAND_SHA256=<the SHA-256 the release page shows next to sand-macos-arm64>
(
  cd "$(mktemp -d)" &&
  curl -fsSLO "https://github.com/sebdroid/sand/releases/download/$SAND_TAG/sand-macos-arm64" &&
  echo "$SAND_SHA256  sand-macos-arm64" | shasum -a 256 -c - &&
  sudo install -d -m 755 /usr/local/bin &&
  sudo install -m 755 sand-macos-arm64 /usr/local/bin/sand.new &&
  sudo mv -fh /usr/local/bin/sand.new /usr/local/bin/sand
)
```

Each command runs only when the one before it worked, so a download that fails the check installs nothing. To upgrade or roll back, run the block again with another release. To uninstall, first remove your launch agent or launchd job, then run `sudo rm /usr/local/bin/sand`. An earlier form of this block left folders named after tags in `/usr/local/libexec/sand`, which you can remove, but not that folder itself, which holds the launchd job's wrapper.

> [!NOTE]
> Without Homebrew, Tart comes from its release archive too. On macOS 15, Softnet's formula does not install, and Tart's formula depends on it, so Homebrew cannot install Tart either. Install Tart from its release archive as [Tart's quick start](https://github.com/openai/tart/blob/main/docs/quick-start.md) describes under manual installation, but run only the first two lines of its box, the `curl` and the `tar`, since the lines after them clone and boot a VM. The `curl` line downloads the latest release. If that one does not run on macOS 15, download an earlier one from [Tart's releases page](https://github.com/openai/tart/releases) with `curl -LO https://github.com/openai/tart/releases/download/<version>/tart.tar.gz` instead. Before the `tar` line, check that `shasum -a 256 tart.tar.gz` prints the SHA-256 that the releases page shows next to `tart.tar.gz`. Then, in the folder where you unpacked it, put `tart.app` in `/Applications` in place of any older one, and a `tart` on the `PATH` that runs it, where the launchd job and the launch agent find it:
>
> ```sh
> test -d tart.app &&
>   sudo rm -rf /Applications/tart.app &&
>   sudo mv tart.app /Applications/ &&
>   printf '#!/bin/sh\nexec /Applications/tart.app/Contents/MacOS/tart "$@"\n' > tart &&
>   sudo install -m 755 tart /usr/local/bin/tart
> ```
>
> Tart goes with `sudo rm -r /Applications/tart.app /usr/local/bin/tart`.

### Softnet

Runners that set `vm.run.softnet` need Softnet 0.26.0, which needs macOS 26 or later, in `/usr/local/bin` with its setuid bit, because it runs as root. Homebrew's `softnet`, which comes with Tart, has no setuid bit, and the launchd job and the launch agent find the one in `/usr/local/bin` first:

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

The setup script installs the same release with `--softnet`. To run Softnet runners from Terminal, put `/usr/local/bin` first on your `PATH`, as under [Installing Softnet](docs/guest-host-isolation.md#installing-softnet). Softnet goes with `sudo rm /usr/local/bin/softnet`.

## Quick start

This setup serves macOS jobs for one organization from a Terminal window on the Mac you are using, with a VM that boots when a job asks for it. To run sand at boot instead, read this for its config, run none of its commands, and go on to [A user of its own](#a-user-of-its-own).

First register a GitHub App, install it on your organization and generate a private key. The [GitHub App](#github-app) section has the steps. Your browser downloads the key as a `.pem` file. Set `KEY` to that file's path, then move the key into sand's config folder, which only you can read:

```sh
KEY=~/Downloads/my-app.private-key.pem
mkdir -p ~/.config/sand &&
  chmod 700 ~/.config/sand &&
  install -m 400 "$KEY" ~/.config/sand/github-app.pem &&
  rm -f "$KEY"
```

Then save this config as `~/.config/sand/config.yml`, with your App's client ID and your organization in place of the examples:

```yaml
runnerTypes:
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      guest: macos

github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
```

Check the config, which prints the runner type and the labels its runners carry. sand finds `~/.config/sand/config.yml` by itself, so it needs no `--config`:

```sh
sand validate
```

A good config prints `Config /Users/<you>/.config/sand/config.yml is valid.` first, or `is valid, with` and the number of warnings, then a line for each that starts with `- [warning]`. A line that starts with `- [error]` names what to fix, and `sand validate` then exits 1.

Then start sand in Terminal:

```sh
sand run
```

sand boots a macOS VM for each queued job in `my-org` that asks for `runs-on: [self-hosted, macos-26]`. A Mac runs at most two macOS VMs at a time, so a third job waits for one of them to finish. sand removes each VM when its job is done. The first job waits while sand pulls the image, which is tens of gigabytes. Press Control-C to stop sand. It lets running jobs finish first, and a second Control-C stops it at once.

## Setup guides

The Quick start runs sand in a Terminal window. To keep it running, set it up in one of these ways:

- [A user of its own](#a-user-of-its-own), then [Start at boot](#start-at-boot): sand starts at boot as an account that only sand uses, whether or not anyone signs in. [docs/headless-mac.md](docs/headless-mac.md) has what comes after: logs, reload, stop, drain, upgrade and uninstall.
- [Start when you sign in](#start-when-you-sign-in): sand runs as you while you are signed in. [docs/signed-in-mac.md](docs/signed-in-mac.md) has what comes after: status, logs, stop, drain, reload, upgrade, sign out and uninstall.
- [Unattended install](#unattended-install): a Mac instance on AWS sets itself up at its first boot, from the user data you give it. [docs/unattended-install.md](docs/unattended-install.md) has its commands and what comes after: changing a running host, logs and hardening.

Two pages add to any of these: a key store for the GitHub App key, which the [Loading the key from a key store](#loading-the-key-from-a-key-store) section sets up, and _Hardening a sand host_, which the warning at the top links.

### A user of its own

sand at boot runs as the run user, a standard account that is only for sand and that nobody signs in as. These steps call it `sand`, with the home `/Users/sand`. For another name, put yours in place of `sand` after `-addUser`, `-u` and `-o`, and in `/Users/sand`.

Tart needs the run user's login keychain unlocked, so the launch script under [Start at boot](#start-at-boot) makes that keychain with an empty password and unlocks it at every start. An account that has ever signed in has a keychain with its own password, which the launch script cannot unlock, so create a new account for sand, never sign in as it, and keep nothing else in its keychain.

If sand has to run as an account that is also used for other things, such as a service account that people or other tools sign in as, do not make it the run user. Use [Start when you sign in](#start-when-you-sign-in) with that account instead, where its own sign-in unlocks its keychain. If the Mac has to start sand by itself after a restart, turn on automatic login for that account, which needs FileVault off.

If the Mac runs GitHub's own runner application, take it out first, as under [Replacing a self-hosted runner](docs/headless-mac.md#replacing-a-self-hosted-runner), and do not make its account the run user. If you ran the Quick start as yourself, stop its `sand run` first, and use `~/.config/sand/github-app.pem` in place of `~/github-app.pem` below.

As your admin account, in Terminal or over SSH, create the run user as a standard user. `sysadminctl` asks for a password, which sand never uses, so it can be one that nobody keeps, and `createhomedir` makes its home folder:

```sh
sudo sysadminctl -addUser sand -password -
sudo createhomedir -c -u sand
```

Make its config folder, which only it can read, and its log folder:

```sh
sudo -u sand mkdir -p /Users/sand/.config/sand /Users/sand/Library/Logs
sudo chmod 700 /Users/sand/.config/sand
```

Register a GitHub App, install it on your organization and generate a private key, as the [GitHub App](#github-app) section says. Put the key in your home on this Mac as `github-app.pem`: with `mv ~/Downloads/my-app.private-key.pem ~/github-app.pem` when this Mac downloaded it, or from another computer with `scp my-app.private-key.pem <you>@<this-mac>:github-app.pem`, which needs Remote Login on under System Settings > General > Sharing. Then move it into the run user's config folder, readable only by the run user:

```sh
sudo install -m 400 -o sand ~/github-app.pem /Users/sand/.config/sand/ && rm -f ~/github-app.pem
```

As the run user, write the config to `/Users/sand/.config/sand/config.yml`: put `sudo -u sand -H` in front of your editor's command. Put in the Quick start's config, with your App's client ID in place of `Iv23liExampleClient0` and your organization in place of `my-org`, or for macOS and Linux runners that boot on demand, the config under [Working out a config for a host](docs/sizing.md#working-out-a-config-for-a-host). In that one, put in your own `clientId` and `organizations`, leave out `serverUrl` for github.com, and create the group that `runnerGroup` names first, under the organization's **Settings** > **Actions** > **Runner groups**, or leave out `runnerGroup`. `~/.config/sand/github-app.pem` in the config is the run user's key. If you ran the Quick start, copy its config with `sudo install -m 600 -o sand ~/.config/sand/config.yml /Users/sand/.config/sand/` instead of writing it. Then check the config as the run user:

```sh
sudo -u sand -H sand validate --config /Users/sand/.config/sand/config.yml
```

Go on only when the first line that `sand validate` prints starts with `Config is valid`, and no line starts with `- [error]`.

### Start at boot

This starts sand at boot as the run user from [A user of its own](#a-user-of-its-own), with a launchd job that runs a launch script, which unlocks the run user's login keychain and runs `sand run`. If a runner type sets `vm.run.softnet`, install Softnet first, as under [Softnet](#softnet).

Download the launch script and the job's file into your home:

```sh
cd ~
curl -fO https://raw.githubusercontent.com/sebdroid/sand/main/docs/ec2-mac/sand-launch.sh
curl -fO https://raw.githubusercontent.com/sebdroid/sand/main/docs/ec2-mac/dev.sand.runner.plist
```

Install the launch script, owned by root:

```sh
sudo install -d -m 755 -o root -g wheel /usr/local/libexec/sand
sudo install -m 755 -o root -g wheel ~/sand-launch.sh /usr/local/libexec/sand/
```

Edit the job's file, `~/dev.sand.runner.plist`, as yourself, and put the run user's name, `sand`, in place of every `@USER@`, the one in its first comment too. Then check it. The first line must print `0`, the second `sand`, and the third must end in `OK`:

```sh
grep -c @USER@ ~/dev.sand.runner.plist
plutil -extract UserName raw ~/dev.sand.runner.plist
plutil -lint ~/dev.sand.runner.plist
```

Install the job and start it, now and at every boot:

```sh
sudo install -m 644 -o root -g wheel ~/dev.sand.runner.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

Check that it started:

```sh
sudo launchctl print system/dev.sand.runner | grep -E 'state =|last exit code'
sudo tail -n 20 /Users/sand/Library/Logs/sand-launchd.log
sudo grep 'running config' /Users/sand/Library/Logs/sand.log
```

A healthy job shows `state = running` and `last exit code = (never exited)`, its `sand-launchd.log` is empty or repeats no line, and `sand.log` names the config that sand runs. If the job does not run, launchd tries again every 30 seconds:

- A `@USER@` left in the job's file makes the job load but never start, with the last exit code 78. Take it out with `sudo launchctl bootout system/dev.sand.runner`, fix the file, and run the two lines that install and start it again.
- `while unlocking the login keychain` at the end of a line in `sand-launchd.log` means the run user has a login keychain that the launch script did not make, as after someone signed in as that user. Take the job out with `sudo launchctl bootout system/dev.sand.runner`, then do [A user of its own](#a-user-of-its-own) and Start at boot again with another name, with `/Users/sand/.config/sand/github-app.pem` in place of `~/github-app.pem`.
- Otherwise, `sudo tail -n 20 /Users/sand/Library/Logs/sand.log` shows what sand itself says.

Then check the host as the run user:

```sh
sudo -u sand -H sand doctor --config /Users/sand/.config/sand/config.yml
```

With no error, it prints a line that starts with `Your system is ready to run sand`. Then remove the two downloaded files:

```sh
rm ~/sand-launch.sh ~/dev.sand.runner.plist
```

To try it, run a workflow with a job that asks for `runs-on: [self-hosted, macos-26]`. The first job waits while sand pulls its image, which is tens of gigabytes. If you ran the Quick start as yourself, remove what it left in your home with `rm -rf ~/.config/sand ~/.cache/sand ~/.local/state/sand ~/.tart/cache/OCIs`, the last being where Tart keeps the images it pulled for you. On a Mac that nobody sits at, `sudo pmset -a sleep 0 autorestart 1` keeps it awake and starts it again when power comes back, which `pmset -g` shows, and [A Mac that nobody sits at](docs/headless-mac.md#a-mac-that-nobody-sits-at) has the rest, such as FileVault.

### Start when you sign in

This starts sand as you when you sign in, with a launch agent. Your own sign-in unlocks your login keychain, which Tart needs, so this route needs no launch script, and the account can be one that is also used for other things. sand runs only while you are signed in: it stops when you sign out, and after a restart it waits until you sign in again.

Do these steps in Terminal at the Mac's screen, signed in as the account that runs sand, after [Install](#install) and the [Quick start](#quick-start). If a runner type sets `vm.run.softnet`, install Softnet first, as under [Softnet](#softnet).

Check that no other sand is set up to start on this Mac. This must report both files missing:

```sh
ls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist
```

If either file exists, remove that setup first, as under [An older setup on this Mac](docs/signed-in-mac.md#an-older-setup-on-this-mac). If the Quick start's `sand run` still runs in a Terminal window, stop it with Control-C, because while it runs, the agent's sand exits at once and launchd starts it again every 30 seconds.

Download the agent's file into your home:

```sh
cd ~
curl -fO https://raw.githubusercontent.com/sebdroid/sand/main/docs/signed-in-mac/dev.sand.agent.plist
```

Open `~/dev.sand.agent.plist` in a text editor and put your short user name, which `id -un` prints, in place of every `@USER@`, the one in its first comment too. After the install by hand, also put `/usr/local/bin/sand` in place of `/opt/homebrew/bin/sand`. If your home folder is not in `/Users`, the first comment says what to write.

Then check it. The first line must print `0`, the second the same as `command -v sand`, the third your home folder, such as `/Users/you`, and the fourth must end in `OK`:

```sh
grep -c @USER@ ~/dev.sand.agent.plist
plutil -extract ProgramArguments.0 raw ~/dev.sand.agent.plist
plutil -extract WorkingDirectory raw ~/dev.sand.agent.plist
plutil -lint ~/dev.sand.agent.plist
```

If you set up this agent before, stop it first, as under [Stop](docs/signed-in-mac.md#stop). Put the file in your launch agents folder and load it, which starts sand, now and at every sign-in:

```sh
mkdir -p ~/Library/LaunchAgents
mv ~/dev.sand.agent.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist
```

macOS may tell you that a background item was added. If sand is listed under System Settings > General > Login Items & Extensions, leave it turned on.

Check that it started:

```sh
launchctl print gui/$(id -u)/dev.sand.agent | grep -E 'state =|last exit code'
tail -n 20 ~/Library/Logs/sand-launchd.log
grep 'running config /' ~/Library/Logs/sand.log | tail -n 1
```

A healthy agent shows `state = running` and `last exit code = (never exited)`, its `sand-launchd.log` is empty or repeats no line, and `sand.log` names the config that sand runs. If sand does not run:

- A `@USER@` or a wrong path left in the agent's file makes the agent load but never start. Take it out with `launchctl bootout gui/$(id -u)/dev.sand.agent`, fix the file in `~/Library/LaunchAgents`, and run the `launchctl bootstrap` line again.
- A warning in `sand.log` that starts with `SSH not ready after` can mean that macOS keeps sand off the local network, as under [The local network question](docs/signed-in-mac.md#the-local-network-question).
- Otherwise, `tail -n 20 ~/Library/Logs/sand.log` shows what sand itself says.

Then check the host. If `sand.log` names `sand.yml` in your home folder, which an older setup may have left, sand runs that file, so put `~/sand.yml` in place of `~/.config/sand/config.yml`:

```sh
sand doctor --config ~/.config/sand/config.yml
```

With no error, it prints a line that starts with `Your system is ready to run sand`. To try it, run a workflow with a job that asks for `runs-on: [self-hosted, macos-26]`.

### Unattended install

This route sets up a Mac at its first boot, with nobody signed in: the user data you give the instance downloads sand's setup script, which does [Install](#install), [A user of its own](#a-user-of-its-own) and [Start at boot](#start-at-boot) by itself. It is written for AWS, because a Mac instance there runs a script at its first boot and reads its settings through an instance role. Its commands take values from your own AWS account, so each step links the section of [docs/unattended-install.md](docs/unattended-install.md) that has them.

You need:

- A GitHub App with its private key, as the [GitHub App](#github-app) section says.
- An AWS account where you can allocate a Mac Dedicated Host, which AWS bills for at least 24 hours, and the AWS CLI on your own machine.
- An Apple silicon instance type and an Amazon macOS AMI with macOS 26 or later, as under [Before you start](docs/unattended-install.md#before-you-start).

Then:

1. Write the config on your own machine, as under [Write the config](docs/unattended-install.md#1-write-the-config).
2. Store the config and the key in Parameter Store or Secrets Manager, never in user data, as under [Store the config and the key](docs/unattended-install.md#2-store-the-config-and-the-key).
3. Create an instance role that can read them, as under [Create the instance role](docs/unattended-install.md#3-create-the-instance-role).
4. Fill in `user-data.sh` with a release of sand, your region, the store and a name for this host, as under [Fill in user data](docs/unattended-install.md#4-fill-in-user-data).
5. Launch the instance on a Dedicated Host with that user data, and wait until `/var/log/sand-bootstrap.log` ends with `verify done`, as under [Launch the instance](docs/unattended-install.md#5-launch-the-instance).

sand runs as `ec2-user`, so never sign in to that user's desktop, at the screen or through Screen Sharing, for the keychain reason under [A user of its own](#a-user-of-its-own). User data runs only once, so change a running host, such as for a new config or release, as under [Changing a running host](docs/unattended-install.md#changing-a-running-host).

## Usage

| Command | What it does |
| --- | --- |
| `sand run` | Serves jobs until you stop it. |
| `sand run --watch-config` | Serves jobs and [reloads](#reloading-the-config) when the config file changes. |
| `sand run --only <name>` | Serves only the named runner type or script entry. Repeat it to name more. |
| `sand prepare` | Checks the config, pulls the missing images it names, then builds the tool caches the config needs while no `sand run` serves on this Mac. It boots only tool cache builders, and short VMs that only read which system an image runs (system check boots). It takes `--only` as `run` does, and `--no-tool-caches` to only pull. |
| `sand validate` | Checks the config and prints the routes it makes. |
| `sand doctor` | Checks Tart, `ssh` and `scp`, the config and each GitHub App key. |
| `sand doctor --jobs` | Also reads each job queue once and shows the route each queued job would get. |
| `sand destroy` | Removes the VMs and runners that a stopped sand left behind, and keeps a VM whose runner still runs a job. |
| `sand --version` | Prints which version of sand this is. |

Every command but `sand --version` takes `--config <path>`. Without it, sand looks for the config in the places listed under [Where files live](#where-files-live).

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success, including a `run` that drained to a stop, or that was stopped by SIGTERM or SIGINT while no job was running, once the stop finished. |
| 1 | The work failed, the VMs of a drain to a stop did not stop within 45 seconds, `validate` or `doctor` found an error, or `destroy` left a recorded runner in place. |
| 64 | The command line is wrong, including an `--only` name that is not in the config. |
| 75 | `prepare` left builds or pulls: a `sand run` serves or waits to serve, the macOS slots are full, running VMs leave a Linux builder no room in the host budget, or a pull would leave less than `host.disk.reserve` free. |
| 78 | `run`, `prepare` or `destroy` cannot start: the config, the log file or a required tool is missing or invalid, or the config leaves nothing to serve. `run`, `prepare`, `destroy` and `doctor` also exit 78 when sand runs as root without `SAND_ALLOW_ROOT=1`, and always from a set-user-id copy. `run` also exits 78 when it cannot load a GitHub App key its routes use, or a secret of a script entry. A `run` with on-demand routes exits 78 when another `sand run` holds the state file or the file cannot be read. A restart fails the same way until the cause is fixed. |
| 128 + N | Stopped by signal N while a job was running, while sand was still starting, during `prepare`, or before the stop finished: 130 for SIGINT and 143 for SIGTERM. SIGQUIT always exits 131. SIGHUP starts a reload and SIGUSR1 a drain to a stop instead. |

On SIGTERM, or a second SIGINT, sand destroys its VMs and removes their GitHub registrations before it exits. It gives up on the cleanup after 45 seconds, and one more signal makes it exit at once. [How sand works](docs/how-sand-works.md#exit-codes-and-error-messages) covers the edge cases and error messages.

## Where files live

sand keeps its files in the home folder of the user it runs as. That is you in Terminal and under the launch agent, and the run user, such as `/Users/sand`, under the launchd job. sand refuses to run as root, so none of them end up in root's home by mistake, as [How sand works](docs/how-sand-works.md#running-as-root) explains.

| File | Path |
| --- | --- |
| Config | The path given with `--config`, or else `./sand.yml` if that file exists, or else `~/.config/sand/config.yml` if that exists, or else `~/sand.yml`. The launchd job runs sand from the run user's home with no `--config` unless its env file sets `SAND_CONFIG`, so it runs `~/sand.yml` while that file exists, as on hosts set up before, and `~/.config/sand/config.yml` otherwise. |
| GitHub App key | Wherever `privateKeyPath` points. The examples and guides use `~/.config/sand/github-app.pem`. |
| Environment file of the launchd job | `~/.config/sand/env` |
| Records of on-demand and warm runners, a request to drain to a stop, each VM's SSH keys, the files a reload hands over, what sand learned about each image, the tool cache build locks and failed attempts, and whether this Mac can suspend a builder | `~/.local/state/sand/` |
| Actions runner downloads | `~/.cache/sand/actions-runner`, or the folder `host.caches.runner` names |
| The tool cache images that sand builds, their `.lock.json` and their downloads | `~/.cache/sand/tool-cache/<name>/`, or `host.caches.tools` |
| VMs and images | `~/.tart`, which is Tart's own folder |
| Logs | The macOS unified log, subsystem `sand`. The launch agent and the launchd job also write `~/Library/Logs/sand.log` and `~/Library/Logs/sand-launchd.log`. |

`XDG_CONFIG_HOME` can move the config folder, but not `~/sand.yml`. _How sand works_ says how under [Finding the config](docs/how-sand-works.md#finding-the-config), and what sand logs when it finds the config.

## Logs

When you run `sand run` or `sand prepare` in a terminal, they print each log line there. While Tart pulls an image, sand logs a line every 30 seconds with how long the pull has taken and the last line Tart printed.

To keep the log, pass `--log-file <path>` or set `SAND_LOG_FILE`, as the launchd job and the launch agent of the setup guides do. sand creates a new log file with mode 0600 and leaves the mode of an existing one as it is. The level is `info` unless you pass `--log-level` with `trace`, `debug`, `notice`, `warning`, `error` or `critical`, or `-v` for `debug` and `-vv` for `trace`.

sand also logs to the macOS unified log under the subsystem `sand`, which Console shows. macOS keeps lines of the `info` level in memory only, so this command shows them as sand writes them, and a look back with `log show` finds them only after `sudo log config --subsystem sand --mode "persist:info"`:

```sh
log stream --predicate 'subsystem == "sand"' --info --debug --style compact
```


## Reloading the config

`sand run` can move to a new config without losing a job.

> [!WARNING]
> Only a sand whose `sand run --help` lists `--watch-config` can reload. An older sand stops at once on SIGHUP, and the jobs it was running are lost.

With `--watch-config`, sand checks the config file every 5 seconds and reloads when a change to it changes what sand serves:

```sh
sand run --watch-config
```

SIGHUP makes sand reload once, even when the file has not changed, which is how it picks up a rotated GitHub App key or a newer sand installed at the same path. `pkill -HUP -x sand` sends it.

sand first checks the new config the way a start would, and if the check fails, it logs why and keeps serving the config it has. Unlike a start, a reload refuses a config with a key sand does not know, so while the running config has one, every reload is refused until you fix it.

When the check passes, sand takes no new jobs, lets running jobs finish and restarts itself in the same process, while queued jobs wait. Changing a runner type, a `github` or `script` entry, `pollInterval` or the `host` section, even only moving an entry, changes what sand serves. A change that serves the same, such as a new comment, applies at once without a restart, unless a newer sand is installed at the same path, and sand takes in place any GitHub App key or `script` secret that its check read anew. The command line and environment stay as sand started with them, so changing those needs a full restart. A tool cache build that the new config still wants is suspended for the restarted sand to resume. When the new config's warm runners need its slot, sand stops it part way instead, also when it is already suspended, and picks it up later, and when it cannot be suspended now, sand keeps serving until the build ends, and SIGHUP stops the build part way and reloads at once. [How sand works](docs/how-sand-works.md#reloading-the-config) covers the edge cases.

## Draining to a stop

SIGUSR1, or the first Control-C, makes `sand run` drain to a stop, so that you can take the Mac out of service, upgrade it or restart it without failing a job. `pkill -USR1 -x sand` sends it.

> [!WARNING]
> Only a sand whose `sand run --help` names SIGUSR1 can drain to a stop. An older sand ends at once on SIGUSR1 without cleaning up, as after a kill, and stops at once on SIGINT.

These are the ways to end or change a running sand:

| Way | How | A running job |
| --- | --- | --- |
| Drain to a stop | SIGUSR1, or the first SIGINT (Control-C) | Finishes, and then sand stops its VMs and exits 0, or without a terminal, as under launchd, waits and serves nothing |
| Reload | SIGHUP, or a changed config with `--watch-config` | Finishes, and then sand restarts itself on the config |
| Stop now | SIGTERM, or a second SIGINT | Fails at once with the runner's shutdown message. sand exits 143 or 130, or 0 when no job was running. A script entry's command always counts as a running job |
| Quit | SIGQUIT (Control-\\) | Goes on in its VM. sand exits 131 at once without cleaning up |
| Kill | SIGKILL | Goes on in its VM, and the next start waits for it before it removes the VM, except a script entry's VM, which it removes at once |

sand keeps the request in `~/.local/state/sand/drain-to-stop`, so a sand that starts while the file is there, after a crash or a reboot, drains at once and serves nothing. A sand started from a terminal deletes the file by itself. Under launchd, Drain to a stop in [docs/signed-in-mac.md](docs/signed-in-mac.md#drain-to-a-stop) and [docs/headless-mac.md](docs/headless-mac.md#drain-to-a-stop), and `--phase stop` in [docs/unattended-install.md](docs/unattended-install.md#changing-a-running-host), send the signal and delete the file before sand starts again. [How sand works](docs/how-sand-works.md#draining-to-a-stop) covers the log lines and the edge cases.

## Configuration

The config is a YAML file. The smallest one is in the [Quick start](#quick-start), and [fixtures/sample_runner_types_full_config.yml](fixtures/sample_runner_types_full_config.yml) sets every key of runner types and says what each one does. The [All config keys](#all-config-keys) section at the end lists every key, where it can go and its default. sand warns about a top-level key it does not know, except one that starts with `x-`, which can hold a YAML anchor that several entries share. sand no longer reads a runners section, the form from before runner types; [docs/moving-from-runners.md](docs/moving-from-runners.md) shows how to move it.

### VM source

`vm.source` names the VM that sand clones for each runner. An `oci` source is an image that sand pulls from a registry:

```yaml
vm:
  source:
    type: oci
    image: ghcr.io/cirruslabs/macos-runner:tahoe
    refresh: 1d   # never, always, or an interval such as 30s, 15m, 2h, 1d, 1w or 1month (default 1h)
```

`refresh` sets when sand pulls the image again. With an interval, sand pulls when it creates the first VM after it starts and again once the interval has passed, and it keeps using the cached image when a pull fails. With `always`, it pulls before every VM, and some registries count each of those pulls toward their rate limits.

A `local` source is a VM that already exists in Tart, named as `tart list` shows it. sand clones it without pulling anything:

```yaml
vm:
  source:
    type: local
    name: expo-runner
```

`vm.guest` is `macos` or `linux`. Without it, sand reads the guest from the configuration that Tart keeps for the image or VM. An image has that only once it is pulled, so until then a job that asks for its OS label waits for the pull (see [Labels](#labels)). A Mac runs at most two macOS VMs at a time, so further macOS VMs wait for a free slot, and sand counts a VM whose guest it cannot tell as macOS. A config that keeps more than two VMs warm that are known to boot macOS is an error.

### GitHub App

A GitHub App is **required** for every `github` entry. Follow [Registering a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) on the GitHub server your runners serve, install the App on the organizations or repositories that sand should serve, and generate a private key. Then put the App's client ID, which is on its settings page, and the key's path in the config:

```yaml
github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
```

Keep the key readable only by you, as the Quick start does with mode 400, because `sand validate` warns when other users can access it. You can give the numeric App ID as `appId` instead.

An App of an organization is registered under the organization's **Settings** > **Developer settings** > **GitHub Apps** > **New GitHub App** on your GitHub server, and installed from **Install App** on its settings page. sand reads the job queue itself and needs no webhook, so clear **Active** under **Webhook**. GitHub keeps only the public half of the key, so the file your browser downloads is the only copy.

For the repositories of a personal account, register the App under your own **Settings** > **Developer settings** > **GitHub Apps**, install it on those repositories, and list them under `repositories` in place of `organizations`. Each gets repository runners. A runner group belongs to an organization, so `runnerGroup` is not for them.

When registering the App, the **minimum required permissions** are each of these that applies to your config:

- Repository permission `Actions`: read-only, to be able to read the queue of waiting jobs. Every route that boots VMs on demand needs it, and a runner type boots its VMs on demand unless its `warm` or an override keeps them warm.
- Organization permission `Self-hosted runners`: read and write, to be able to register a runner for each VM in an organization listed under `organizations`, remove the runner when the VM goes, and look up its runner group. It covers the whole organization, whatever repositories the App is installed on.
- Repository permission `Administration`: read and write, to be able to do the same for a repository listed under `repositories`.

When a tool cache's `actions.add` names an action in a private repository that the App is installed on, the App also needs:

- Repository permission `Contents`: read-only, to be able to download that action into the tool cache.

`sand doctor --jobs` asks for `Actions` even when every route keeps its VMs warm. GitHub adds the repository permission `Metadata` (read-only) by itself.

_Note on runner groups:_ installing the App on some repositories does not keep other repositories' jobs off the runners, because GitHub offers a runner any matching job that its [runner group](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) allows. Set `runnerGroup` to a group that only the right repositories can use, since every private repository in the organization can use its default group unless an owner restricts it.

By default, each VM registers a single-use just-in-time runner, as [How sand works](docs/how-sand-works.md#runner-registration) explains.

#### Loading the key from a key store

To keep the key in a secrets manager or the macOS Keychain, set `privateKeyCommand` in place of `privateKeyPath`. sand runs the listed program without a shell and reads the key from what it prints:

```yaml
privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, us-east-1, --secret-id, sand/github-app-private-key, --query, SecretString, --output, text]
```

[docs/key-stores.md](docs/key-stores.md) has the commands for AWS, the Keychain and 1Password.

#### GitHub Enterprise

To serve GitHub Enterprise Server or GHE.com, register the App on that instance and set its web URL as `serverUrl`:

```yaml
github:
  - serverUrl: https://github.example.com
    clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [platform]
```

The Mac still has to reach github.com and api.github.com, where sand gets the Actions runner. If the instance uses a private CA, the Mac's System keychain and the VM image must both trust it. [How sand works](docs/how-sand-works.md#github-enterprise) has the rest.

### Runner types

Define each kind of VM once under `runnerTypes` and each GitHub server once under `github`, and sand makes a route for every type on every server that offers it. The type itself can keep VMs warm and pick their runner group:

```yaml
runnerTypes:
  - name: macos-xcode
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest }
      guest: macos
    warm: 1
    maxRunners: 2
    runnerGroup: macos

github:
  - serverUrl: https://example.ghe.com
    clientId: Iv23liExampleWorkApp
    privateKeyPath: ~/.config/sand/work-app.pem
    organizations: [my-org]
```

This keeps one VM warm in the `macos` runner group of `my-org` and boots one more when a job waits. A type's `warm` keeps that many VMs booted and registered for each organization and repository it reaches, on every `github` entry that offers it, and its `runnerGroup` is the group its runners join in each of those organizations, so each needs a group of that name. A repository's runners join its default group. The type's `maxRunners` is one cap over all its VMs on this Mac, warm ones included, however many targets it reaches. With two organizations:

```yaml
runnerTypes:
  - name: macos-xcode
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest }
      guest: macos
    warm: 1
    runnerGroup: macos

github:
  - serverUrl: https://example.ghe.com
    clientId: Iv23liExampleWorkApp
    privateKeyPath: ~/.config/sand/work-app.pem
    organizations: [my-org, other-org]
```

This keeps one VM warm in each organization. Without `maxRunners` the type boots none on demand, and its two warm VMs take both of the Mac's macOS slots anyway. An `overrides` entry for one organization can set another `warm`, `0` included. Moving `warm` between an `overrides` entry and the type renames the route in the log and in the state folder, and reloads sand like any change to a type.

This example serves four types for github.com and for a GHE.com instance:

```yaml
defaults:
  vm:
    hardware: { ramGb: 8, cpuCores: 4 }
  healthCheck:
    command: pgrep -f '[a]ctions-runner/run.sh'

runnerTypes:
  - name: macos-27
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
  - name: macos-26
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-xcode:latest } }
  - name: macos-15
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-sequoia-xcode:latest } }
  - name: ubuntu
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
    maxRunners: 4

github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
    repositories: [someone/tool]
    offers: [macos-27, macos-26, ubuntu]
  - name: work
    serverUrl: https://example.ghe.com
    clientId: Iv23liExampleWorkApp
    privateKeyPath: ~/.config/sand/work-app.pem
    organizations: [ios, platform]
    runnerGroup: macos
    pollInterval: 15s
    overrides:
      macos-27: { runnerGroup: macos-27, labels: { add: [xcode] }, maxRunners: 1 }
      macos-15: { organizations: [ios], warm: 1 }
```

Each type takes what it leaves out from `defaults`. A server offers every type unless `offers` lists some, so github.com offers three types here and `work` offers all four. A type that a `script` entry uses is the exception: a server offers it only when its `offers` lists it. Each key under `overrides` is a type's name, and its settings change that type on one server without taking it away: on `work`, macos-27 registers in its own runner group with an extra label and runs at most one VM, and macos-15 keeps one VM warm for `ios` and boots none on demand there, since an entry that sets `warm` and no `maxRunners` runs only its warm VMs. When some of the server's organizations or repositories need settings of their own, a type takes a list in place of one map, each entry naming its targets: `macos-15: [{ organizations: [ios], warm: 1 }, { organizations: [platform], runnerGroup: platform-macs }]`. sand still reads the older list form, `overrides: [{ runnerType: macos-15, ... }]`, as in [sample_overrides_list_config.yml](fixtures/sample_overrides_list_config.yml), and `sand validate` prints the map to write in its place. Writing it as a map renames its routes in the log and reloads sand like any change to that entry.

The App has to be installed on every organization under `organizations`. sand watches their repositories for queued jobs and registers each VM in the organization of the job it was booted for. A repository under `repositories`, such as `someone/tool`, gets a repository runner instead.

`sand validate` prints every route with its targets, labels, warm VMs, caps and memory. To serve only some types on a Mac, pass `--only <name>` once for each. [Sizing runners and hosts](docs/sizing.md) helps you choose `hardware` and `maxRunners`.

#### Labels

A runner carries `self-hosted`, its OS (`macOS` or `Linux`), its architecture (`ARM64`), `sand`, its type's name and the version of its system (`macos-27`, `ubuntu-24.04` and so on), and a job goes to a route whose labels include all of the job's. `labels` changes them in `defaults`, on a `github` entry, on a type and in an `overrides` entry:

```yaml
runnerTypes:
  - name: macos-xcode
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest }
      guest: macos
    labels:
      add: [xcode]
      remove: [sand]
      name: false

github:
  - serverUrl: https://example.ghe.com
    clientId: Iv23liExampleWorkApp
    privateKeyPath: ~/.config/sand/work-app.pem
    organizations: [my-org]
```

These runners carry `self-hosted`, `macOS`, `ARM64`, the version label, such as `macos-27`, and `xcode`. The levels apply in that order, each taking away what its `remove` names and then adding its `add`, so a later level can put back a label an earlier one took away. `remove` takes whole labels, ignoring case, built-in ones included. `name: false` leaves out the type's name and `version: false` the version label, whatever the version, so a moving image tag needs no change here. Like `add`, `name: true` and `version: true` put back their label when an earlier level removed it, so a type with `name: true` keeps its name even when its `github` entry removes it; VM names, `--only` and everything else that uses the name stay as they are. `sand validate` refuses a route left with no label. With `registration: token` too, a runner gets exactly these labels, since sand passes them all to `config.sh` with `--no-default-labels`. sand still reads the older `extraLabels` as that level's `add`, as in [sample_extra_labels_config.yml](fixtures/sample_extra_labels_config.yml), and `sand validate` prints the `labels` to write in its place.

The OS label comes from `vm.guest`, or from Tart's configuration for the image once it is pulled. Until then the route leaves it out: a job that asks for `macOS` or `Linux` waits, `sand run` pulls that image before others, and `sand validate` and `sand doctor --jobs` say so. A guest sand cannot read for another reason, such as a local VM that is not on this Mac yet, or an image whose configuration sand cannot read, counts as `macOS`, and `sand validate` asks for `vm.guest`.

The version label is `macos-<major>` for macOS, so `macos-27` for 27.1, and `<ID>-<VERSION_ID>` of `/etc/os-release` for Linux, lowercased. A Linux system with no `VERSION_ID` has none. Each runner registers with the version its own VM runs. A route carries the version a VM of its image last said, and after a pull brings a new copy of a moving tag such as `:latest`, it keeps the one it knew until a VM of the new copy boots. A job that asks for a version sand has not read yet, besides other labels of the route, waits until a VM of that image boots, or until the Mac is not busy for a short system check boot; `sand prepare` reads it too, and `sand validate` and `sand doctor --jobs` say when a route waits for it. `sand validate` warns about a type named like another version than its image runs, such as `macos-26` for an image of macOS 27, since its runners carry both. GitHub's own hosted runners carry labels of the same form, such as `ubuntu-24.04`, so a job meant for sand's runners asks for `self-hosted` as well. A job that asks only for a version label, such as `runs-on: ubuntu-24.04`, makes sand boot a VM of a route with that label, and that runner may take it; `labels: { version: false }` keeps sand out of such jobs.

### Health check

`healthCheck`, in `defaults` or on a runner type, runs a command in each VM over SSH every `interval` seconds, after `delay` seconds:

```yaml
healthCheck:
  command: pgrep -f '[a]ctions-runner/run.sh'
  interval: 30
  delay: 60
```

sand starts the runner as `~/actions-runner/run.sh` in the SSH user's home, which is `/Users/admin` in a macOS guest and `/home/admin` in a Linux one, so the pattern leaves the home out. The command reaches the guest inside a shell whose own command line holds the pattern, and `pgrep` on Linux does not skip that shell as it does on macOS, so the brackets keep the pattern from matching its own text.

Without `healthCheck`, sand runs `echo healthcheck` every 30 seconds after a 60-second delay. The check fails when the command fails, when it cannot reach the VM three times in a row, or when `tart list` shows the VM stopped or missing, and sand then replaces the VM. If the VM still runs and its runner was running a job, sand first asks GitHub to delete the runner, and keeps the VM and the job while GitHub says the runner is busy or cannot be reached.

A runner type whose VMs fail three times in a row is parked until the config is reloaded or sand restarts, and `sand doctor` shows it. [How sand works](docs/how-sand-works.md#parked-runner-types) says what counts and how `parkAfter` and `parkFor` change it.

### Agents of other CI systems

A `script` entry keeps fresh VMs of a runner type running your own command over SSH in place of an Actions runner. When the command exits, sand throws the VM away and boots a new one. With an agent that takes one job and exits, such as Buildkite's, sand becomes a pool of clean VMs for that CI system:

```yaml
runnerTypes:
  - name: buildkite-mac
    vm:
      source: { type: oci, image: ghcr.io/my-org/macos-buildkite:latest }
      guest: macos

script:
  - name: buildkite
    runnerType: buildkite-mac
    warm: 2
    secrets:
      BUILDKITE_AGENT_TOKEN: { path: ~/.config/sand/buildkite-token }
    run: exec buildkite-agent start --disconnect-after-job --name "$SAND_VM_NAME" --build-path "$HOME/builds" --tags queue=mac
    drain: pkill -TERM -f '^buildkite-agent start'
```

`warm` is how many VMs run the command at once, here `buildkite-1` and `buildkite-2`, and the image needs the agent installed with its service off. Each secret is read on the Mac from a file, or from a `command` as the App key can be, and reaches the command as an environment variable without appearing in a command line or the log. `drain` runs in the VM when sand drains or reloads, until it exits 0, so that the agent finishes its job first.

Set `stopAfter: 50` on the runner type to stop its warm VMs after 50 runs, and sand exits 0 once nothing else is left to serve. A run is one VM whose command exited, not one job. No server may boot such a type on demand, so keep it out of each server's `offers`. [How sand works](docs/how-sand-works.md#script-entries) covers failures, stops and the agent's side.

### On-demand runners

A route boots its VMs on demand when it keeps none warm, or when it allows more VMs than it keeps warm. sand reads each server's queue every `pollInterval` and boots a VM for each queued job whose labels all belong to the route, while the route has room. GitHub picks the runner for each job, so a VM may run a different matching job from the one it was booted for.

| Setting | Description | Default |
| --- | --- | --- |
| `warm` | VMs a route keeps booted and registered. Set it on a type or under `overrides`, and it counts for each organization and repository there. | `0` |
| `maxRunners` | The most VMs at once, warm ones included. On a type it is one cap over all the type's VMs. An on-demand Linux type needs one. | No cap. A route that keeps VMs warm boots none on demand unless `maxRunners` is set where its `warm` is, or in its `overrides` entry |
| `idleTimeout` | How long an on-demand VM waits for a job before sand removes it. | `5m` |
| `pollInterval` | The shortest time between two reads of a server's queue. | `30s` |

sand records its on-demand VMs in `~/.local/state/sand/on-demand.json`, so a second `sand run` with on-demand routes on the same Mac exits 78. It records its warm runners in `~/.local/state/sand/warm/`. After a kill or a crash, the next start waits for the job of a recorded runner that is still busy before it removes that VM, and logs which runner it waits for. [How sand works](docs/how-sand-works.md#on-demand-runners) covers the cleanup after a stop.

While sand keeps a VM, warm or on demand, because GitHub calls its runner busy or cannot be reached, it logs how long it has waited every 10 minutes, and from 6 hours on, GitHub's default job timeout, it also warns once an hour and names `tart delete <vm>`.

### Host limits

sand boots a VM only when its memory, cores and disk fit what this Mac can spare, warm VMs, `script` entries' VMs and the tool cache builder included. A job that does not fit waits in GitHub's queue, and the log names the limit.

```yaml
host:
  memory: { use: 20GB, reserve: 2GB, liveCheck: all }
  cores: { reserve: 2 }
  disk: { reserve: 5GB }
```

| Setting | Description | Default |
| --- | --- | --- |
| `host.memory.use` | The most memory sand's VMs are given together, as a size such as `20GB` or a share such as `85%`. | None |
| `host.memory.reserve` | Memory kept back on top of what macOS and other apps use now. | `2GB` |
| `host.memory.liveCheck` | Which boots check what macOS and other apps use now: `all`, `onDemand` or `off`. | `all` |
| `host.cores.use`, `host.cores.reserve` | The same for cores, as whole numbers or shares. | None |
| `host.disk.use` | The most disk sand's images, VMs and caches take. | None |
| `host.disk.reserve` | Free space that sand boots and pulls nothing below. | `5GB` |

A memory GB is 1024 MiB, as in `ramGb`, and a disk GB is 1000 MB, as in `diskSizeGb`. `host.memory: unlimited` turns the limit off, and `unlimited` does the same for cores and disk. With the defaults, a 24 GB Mac runs two macOS guests of 8 GB but not a 4 GB Linux guest beside them, and a 16 GB Mac runs one. `sand doctor` shows how many of each type fit. To choose the limits, read [Sizing runners and hosts](docs/sizing.md#host-limits).

### Checking the job queue

`sand doctor --jobs` reads each server's queue once, the way `sand run` does, and changes nothing on GitHub. It prints each App installation's permissions next to the ones sand needs, and each queued job with the route it would get or the reason it gets none. It exits 1 when a server cannot be reached or an installation is missing, suspended or short of a permission, but not for a job that no route matches, because other runners' jobs share the queue. It also warns when one round through the watched repositories takes longer than five minutes, because a queued job can wait that long before sand sees it.

### Runner download and cache

sand downloads the Actions runner on the Mac and checks it against the SHA-256 digest that GitHub publishes for the release, so a job never gets write access to the runner that later VMs use. It looks for a new release once a day.

The cache is one folder for the whole Mac, `host.caches.runner`, which defaults to `~/.cache/sand/actions-runner`. sand keeps the three newest versions for each platform there and uses the newest one when GitHub cannot be reached. For one release, `vm.cache.host` still names it, with a warning, as long as every VM gives the same folder.

```yaml
host:
  caches:
    runner: ~/.cache/sand/actions-runner
```

#### Sharing the unpacked runner

By default, sand unpacks each runner version once on the Mac and gives each VM the unpacked runner as a read-only shared folder on a mount tag of its own, instead of copying the archive in and unpacking it there, so the runner starts listening sooner. `vm.runnerCache` sets it for a runner type:

```yaml
vm:
  runnerCache: linked   # linked (the default), copy or false
```

With `copy`, sand copies the archive into each VM over `scp` and unpacks it there. With `false`, the Mac keeps no runner for that type: each VM downloads it from github.com and checks it against the SHA-256 digest sand looked up, so guests must reach github.com and release-assets.githubusercontent.com. The share needs `vm.guest`, or an image that is already pulled, so that sand knows the guest before it boots, and a Linux guest also needs passwordless `sudo`. If a guest cannot mount the runner cache, sand uses the shared folder on the default tag or copies the runner in, and after two boots in a row fail the same way because of the image, remembers that for a week or until the image or sand changes. A VM with a writable `vm.mounts` folder gets the copy rather than the default tag. Each such line in the log starts with `runner cache:`. [How sand works](docs/how-sand-works.md#sharing-the-unpacked-runner) describes the mount, the fallback and what testing measured.

### SSH host keys and logins

Every clone of a Cirrus Labs image starts with the same SSH host keys and accepts the same password, so checking a VM's host key alone would prove nothing. `vm.ssh.verify` has each new VM make a fresh host key, which sand pins, and gives each VM a login key of its own. Both go through the Tart guest agent rather than the network:

```yaml
vm:
  ssh:
    user: admin
    password: admin   # used only with off, and when auto falls back
    port: 22          # the default
    connectMaxRetries: 120  # the default; SSH attempts before the VM is restarted
    verify: auto      # auto (the default), required or off
    agentTimeout: 2m  # the default; how long sand waits for the agent and for each setup step
```

With `auto`, sand turns password login off inside each VM once the login key works, and from then on connects only with that key and checks the pinned host key. When the image has no agent, or the agent's user has no passwordless `sudo`, sand logs one warning and runs that VM with the password as before, after waiting up to `agentTimeout` for the agent. For such an image, set `verify: off`. A VM that Tart does not report as running once the agent wait is over is removed instead, since its address may be left over from an earlier VM. `required` removes a VM that cannot be verified instead of falling back. A VM that presents another host key during a job gets no new connection from sand, and is removed once GitHub lets its runner go, not at once.

> [!WARNING]
> Until the setup turns password login off, a VM accepts the image's password from anything that can reach it, and on the Cirrus Labs images that user has passwordless `sudo`. Only an image built with password login off closes that window.

[How sand works](docs/how-sand-works.md#ssh-host-keys-and-logins) has each step, what an image needs and where sand keeps the keys.

### VM run options

`vm.run` sets how sand boots each VM with `tart run`:

```yaml
runnerTypes:
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      run:
        noGraphics: true    # default true; pass --no-graphics
        noClipboard: false  # default false; pass --no-clipboard when true
        nested: false       # default false; pass --nested for nested virtualization
        rootDiskOpts: null  # optional; passed as --root-disk-opts
        softnet: false      # default false; pass --net-softnet when true
        softnetAllow: null  # optional list; passed as --net-softnet-allow (needs softnet: true)
        softnetBlock: null  # optional list; passed as --net-softnet-block (needs softnet: true)
        softnetBlockHost: null  # defaults to softnet; keeps jobs away from services on the Mac, false turns it off

github:
  - { clientId: Iv23liExampleClient0, privateKeyPath: ~/.config/sand/github-app.pem, organizations: [my-org] }
```

Because each VM is thrown away after its job, `rootDiskOpts: caching=cached,sync=none` trades crash consistency for much faster disk writes.

`softnet: true` boots the VM on [Softnet](https://github.com/openai/softnet), which keeps it away from other VMs and from private addresses. Softnet needs macOS 26 on the Mac and the `softnet` binary with the SUID bit set, or passwordless `sudo`. Homebrew installs Softnet with Tart but without the bit, so the [Softnet](#softnet) section says how to install one that has it, and why `/usr/local/bin` has to come before `/opt/homebrew/bin` in `PATH`. The image needs the [Tart guest agent](https://github.com/openai/tart-guest-agent), which sand asks for the VM's address.

Anything a job needs on a private address, such as a GitHub Enterprise Server, needs a `softnetAllow` entry such as `10.20.0.0/16`. The guide _Hardening a sand host_ lists the rules. sand does not check their syntax, so a mistyped rule shows up as a VM that does not boot.

`softnetBlockHost`, which is on whenever `softnet` is, blocks multicast and every connection from the guest to the Mac except name lookups. With it set to `false`, as on Tart's default network, a job can reach any service that listens on all of the Mac's addresses. To let jobs use one service on the Mac, allow its port on `@host`, which is the Mac as the VM sees it:

```yaml
softnetAllow: ["out proto tcp @host port 8080"]
```

`softnetBlockHost` needs Softnet 0.26.0 and Tart 2.30.0 or later. With an older version, the VM is expected to fail to boot rather than run without the block.

### Directory mounts

To share a folder on the Mac with a runner's VMs, list it under `vm.mounts`:

```yaml
runnerTypes:
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      mounts:
        - host: ~/ci-data   # host directory
          name: data        # optional; defaults to the directory name
          mode: ro          # ro or rw; defaults to rw

github:
  - { clientId: Iv23liExampleClient0, privateKeyPath: ~/.config/sand/github-app.pem, organizations: [my-org] }
```

In a macOS guest, the folder appears under `/Volumes/My Shared Files/<name>`. A mount without `mode` is read-write, so later jobs see the files that earlier jobs leave there, and `sand validate` warns about it. It also warns when a writable mount contains the runner cache in `host.caches.runner`, because a job could then replace the runner that later VMs use. With `vm.runnerCache: linked`, the default, that is an error, and so is a writable mount inside the cache.

### Caching

Dependency caching with `actions/cache`, or with the `cache:` input of the setup actions, works on sand runners as it does anywhere else. sand keeps two caches. The [runner cache](#runner-download-and-cache) is the Actions runner itself, which every VM takes unless you turn it off. A tool cache is a disk image of the tools and action archives that jobs set up, either GitHub's list, built in as `github`, or one you define. sand builds it while the Mac is idle and gives each VM its own copy-on-write clone. Each runner type takes the tool caches its `vm.toolCaches` lists, or `github` when it sets no list.

Where you would rather share a folder of tools yourself, mount it read-only and copy it in before the runner starts:

```yaml
runnerTypes:
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      mounts:
        - host: ~/.cache/sand/toolcache
          name: toolcache
          mode: ro
    preRun: |
      mkdir -p "$HOME/hostedtoolcache"
      cp -R "/Volumes/My Shared Files/toolcache/." "$HOME/hostedtoolcache/"
      echo "export RUNNER_TOOL_CACHE=$HOME/hostedtoolcache" >> ~/.bash_profile

github:
  - { clientId: Iv23liExampleClient0, privateKeyPath: ~/.config/sand/github-app.pem, organizations: [my-org] }
```

`preRun` and `postRun`, in `defaults` or on a runner type, are shell commands that sand runs over SSH in each VM before the Actions runner is set up and after its job. A `rw` mount would save the copy, but then one job could change the tools that later jobs use.

#### Tool cache disk

Tool caches are defined once under `toolCaches`, keyed by name, and a runner type takes them with `vm.toolCaches`. Each has one image for macOS VMs and one for each Ubuntu version your Linux VMs run, and sand links what is on a VM's copy into its tool cache before the job. The built-in `github` holds the tools and action archives that GitHub puts on its own runners:

```yaml
toolCaches:
  github:                                    # built in: GitHub's own list, in ~/.cache/sand/tool-cache/github/
    tools: { add: { python: ["3.10.*"] } }   # on top of GitHub's own list; remove takes tools out
    actions: { add: ["ruby/setup-ruby@v1"] } # action archives on top of GitHub's own
    refresh: 7d                              # how often sand checks GitHub's list again, or never
defaults:
  vm:
    toolCaches: [github]
```

Write `github: false` under `toolCaches` to turn the built-in off. A cache of your own is built the same way, from the Python, Node, Go and Ruby versions in `tools.add` and the actions in `actions.add`. It starts empty, so it holds only what you list.

sand builds a cache only while the Mac is idle, and never in a warm runner's place. Apart from the case of `steps` and `script` below, a running build is never ended for a job. When a job needs its place, sand suspends the build if this Mac has shown it can for that kind of builder, and resumes it once the Mac is idle again, or stops a macOS build part way when Apple's limit still refuses the job's VM (a cache with `steps` or a `script` then starts again from an empty image); otherwise the job waits for the build to end, at most the cache's `buildTimeout` (90 minutes by default), so on a busy Mac you may lower it. A build may be suspended as often as jobs need its place, and one suspended for more than 24 hours in all is ended and tried again later. Suspending a builder needs passwordless sudo in its image, which sand uses after a resume to check its address, clock and shared folder. If your warm runners hold both macOS slots, or leave a Linux builder no memory or cores in the host budget, sand cannot build that image while it serves, and says so: stop sand, run `sand prepare` and start sand again. VMs that boot before the image exists run without it. Delete the image to have sand build it again. A job writes only to its own VM's clone, so no job can change what the next one gets, but every job can read the whole image, so put nothing there, through `actions.add`, `steps`, `script` or by hand, that some repository using the runners may not see.

For a tool GitHub publishes no build for, such as Java, .NET or the Android SDK, fill a cache with its setup action, written as in a workflow, or with a `script`. sand runs JavaScript actions only, with the runner's own Node, and never in a job; pin a 40-hex sha to keep an action fixed. Use `tools` for Python and Ruby on macOS: their setup actions install outside the cache. A cache for .NET, where `${volume}` is the cache's mount point:

```yaml
toolCaches:
  dotnet:
    steps: [{ uses: actions/setup-dotnet@v6.1.0, with: { dotnet-version: 8.0.x } }]
    env: { DOTNET_INSTALL_DIR: "${volume}/dotnet", DOTNET_CHECK_LATEST: "false" }
    commands: { dotnet: "${volume}/dotnet/dotnet" }
defaults:
  vm:
    toolCaches: [github, dotnet]
```

A job's own `setup-dotnet` step then finds the SDK there and skips the download. What the steps add to PATH or the environment while building never reaches a job: sand prints what they asked for after each build and suggests lines for tool locations such as `DOTNET_ROOT`. The `script` runs after the steps, with what they added. sand then seals the image in a fresh builder that runs neither and is never suspended: a job that needs its place stops it, and the next build seals the image again without running them. A download does not survive a pause, so while the steps or script run, sand suspends the build only at a moment when they hold no network connection, and after a minute without one stops it part way, to start again from an empty image. `sand prepare` builds such a cache with no job in the way. A token in `host.caches.dotComTokenPath` reaches builder VMs that run steps, so use a fine-grained token with no permissions, and since every action of a build runs as one user with sudo, keep in one cache only steps you trust alike.

A VM that takes several caches gets a clone of each, and when two hold the same tool version the guest image's own wins, then the cache listed first, so list a cache you trust less after the others. A cache gives jobs only the tool versions its build recorded, the `env` you write for it and the `commands` you name in it, which sand adds at the end of PATH, so a program the image already has wins. A cache's `env` cannot set names that change how the runner, shells or programs start, such as `NODE_OPTIONS`, `BASH_ENV` or `DYLD_*`, and proxy and certificate names get a warning. With a cache attached, sand grows a macOS guest's disk before the job in place of Tart's agent, which needs passwordless sudo in the image; the default `github` cache is left off images without it, or whose disk cannot grow. A Linux VM gets a cache, mounted at `/mnt/sand-tool-cache/<name>`, only once a boot of its image has shown Ubuntu with passwordless sudo, which the mount needs. `sand validate` and `sand doctor` say which Ubuntu image each Linux type takes, or why it boots without one.

If you would rather make the image yourself for macOS VMs, set a cache's `image` to its path on the same volume as `~/.tart`, and sand uses it as it is. [How sand works](docs/how-sand-works.md#the-tool-cache-disk) has every key and how to make an image by hand.

### All config keys

These tables list every key the config takes, one table for each part of the file. The In column says where a key can go: at the top level, in `defaults`, in an entry of `runnerTypes`, `github` or `script`, in an entry under `overrides` of a `github` entry, in `host`, in a `toolCaches` entry, or in `vm`, which is the `vm` map of `defaults` or of a runner type. `[]` stands for any entry of a list, and `<name>` for a name you choose, such as `<type>` for a runner type's name. An interval is a whole number and a unit, such as `30s`, `15m`, `2h`, `1d`, `1w` or `1month`.

When a key can be written in more than one place:

- A runner type takes each key it leaves out from `defaults`. A key it sets replaces the one in `defaults` whole, and so does each key of `vm`, so a type's `vm.hardware` with only `ramGb` drops the `cpuCores` of `defaults`.
- `labels` apply in turn instead: those of `defaults`, then the `github` entry, the type and the `overrides` entry, each taking away its `remove` and then adding its `add`. The most specific `labels.name` wins, and so does the most specific `labels.version`.
- An `overrides` entry's `runnerGroup` wins over the type's, and the type's over the server's. The entry's `registration` wins over the server's, and its `warm` and `idleTimeout` over the type's, for the targets the entry covers. Its `maxRunners` caps the entry, and the type's and the server's still apply. An entry that sets `warm` above 0 and no `maxRunners` runs only its warm VMs. A type's `warm` counts for each organization and repository it reaches, and its `maxRunners` is one cap over all its VMs, so a route that takes the type's `warm` boots on demand only into what that cap leaves once every route's warm VMs are counted.
- A `github` entry's `pollInterval` wins over the top-level one. Entries on one server with one App share a single read of the queue, at the shortest interval among them.
- A `script` entry's VMs take their type's `vm`, `preRun`, `postRun`, `healthCheck`, `stopAfter`, `parkAfter` and `parkFor`, but not its labels, caps, `warm` or `runnerGroup`.

Keys that sand no longer reads are left out. Each is an error that names what replaced it, and `docs/moving-from-runners.md` covers the older runners section. A key written where it means nothing, such as `warm` on a `github` entry, is an error that says where it goes.

#### Top level

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `defaults` | top level | Map of the keys marked `defaults` below | None | Keys every runner type takes when it leaves them out. See [Runner types](#runner-types). |
| `runnerTypes` | top level | List of runner types | None | One entry for each kind of VM. See [Runner types](#runner-types). |
| `github` | top level | List of servers | None | One entry for each GitHub server and App. See [GitHub App](#github-app). |
| `script` | top level | List of script entries | None | One entry for each pool of another CI system's agents. See [Agents of other CI systems](#agents-of-other-ci-systems). |
| `pollInterval` | top level | Interval | `30s` | The shortest time between two reads of a server's queue. See [On-demand runners](#on-demand-runners). |
| `host` | top level | Map | None | What sand may take from this Mac, and where it keeps its caches. See [Host limits](#host-limits). |
| `toolCaches` | top level | Map of cache names, or `github: false` to turn the built-in off | The built-in `github` | Disk images of tools and action archives. See [Tool cache disk](#tool-cache-disk). |

#### Runner types and defaults

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `name` | `runnerTypes[]` | Letters, digits, `-`, `_` and `.`, unique ignoring case | Required | The label jobs ask for, unless `labels.name` is `false`, and the start of the type's VM names. See [Runner types](#runner-types). |
| `runnerName` | `runnerTypes[]` | Letters, digits, `-`, `_` and `.` | The type's `name` | What the type's GitHub runners are named, followed by `-` and 5 hex characters. |
| `vm` | `defaults`, `runnerTypes[]` | Map of the keys in the [VM](#vm) table | None. Each type needs `vm.source` here or in `defaults` | The VM the type boots. |
| `preRun` | `defaults`, `runnerTypes[]` | Shell command | None | Runs over SSH in each VM before the Actions runner is set up. See [Caching](#caching). |
| `postRun` | `defaults`, `runnerTypes[]` | Shell command | None | Runs over SSH in each VM after its job. See [Caching](#caching). |
| `healthCheck` | `defaults`, `runnerTypes[]` | Map of `command`, `interval` and `delay` | `echo healthcheck` every 30 seconds after 60 | Checks that each VM is alive. See [Health check](#health-check). |
| `healthCheck.command` | `defaults`, `runnerTypes[]` | Shell command | Required in a `healthCheck` | The check, which fails when the command fails. |
| `healthCheck.interval` | `defaults`, `runnerTypes[]` | Seconds, above 0 | `30` | Time between two checks. |
| `healthCheck.delay` | `defaults`, `runnerTypes[]` | Seconds, 0 or more | `60` | Time before the first check. |
| `labels.add` | `defaults`, `runnerTypes[]` | List of labels | None | Labels the type's runners carry besides the built-in ones. See [Labels](#labels). |
| `labels.remove` | `defaults`, `runnerTypes[]` | List of whole labels | None | Labels to take away, ignoring case, built-in ones included. |
| `labels.name` | `defaults`, `runnerTypes[]` | `true` or `false` | `true` | `false` leaves out the label of the type's name. |
| `labels.version` | `defaults`, `runnerTypes[]` | `true` or `false` | `true` | `false` leaves out the version label, such as `macos-27`, whatever the version is. |
| `extraLabels` | `defaults`, `runnerTypes[]` | List of labels | None | The older form of `labels.add`, deprecated and still read. |
| `maxRunners` | `runnerTypes[]` | Whole number above 0 | No cap | The most VMs of the type at once on this Mac, warm ones included, across every server and target. Without it, the routes that take the type's `warm` boot none on demand. See [On-demand runners](#on-demand-runners). |
| `warm` | `runnerTypes[]` | Whole number, 0 or more | `0` | VMs kept booted and registered for each organization and repository the type reaches. See [Runner types](#runner-types). |
| `runnerGroup` | `runnerTypes[]` | Group name, when an entry that offers the type lists an organization | The server's | The runner group the type's runners join in each organization it reaches. |
| `idleTimeout` | `defaults`, `runnerTypes[]` | Interval | `5m` | How long an on-demand VM waits for a job before sand removes it. See [On-demand runners](#on-demand-runners). |
| `stopAfter` | `runnerTypes[]` | Whole number above 0 | None | Stops the type's warm VMs after this many runs. No server may boot the type on demand. See [Agents of other CI systems](#agents-of-other-ci-systems). |
| `parkAfter` | `defaults`, `runnerTypes[]` | Whole number above 0, or `never` | `3` | Failed VMs in a row before the type boots nothing more. See [Health check](#health-check). |
| `parkFor` | `defaults`, `runnerTypes[]` | `reload` or an interval | `reload` | How long a parked type waits before it tries again. `reload` waits for a reload or a restart. |

#### VM

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `source.type` | `vm` | `oci` or `local` | Required in a `source` | An image pulled from a registry, or a VM that already exists in Tart. See [VM source](#vm-source). |
| `source.image` | `vm` | Image reference | Required for `oci` | The image sand pulls. |
| `source.name` | `vm` | Tart VM name | Required for `local` | The VM sand clones. |
| `source.refresh` | `vm` | `never`, `always` or an interval | `1h` | When sand pulls an `oci` image again. |
| `guest` | `vm` | `macos` or `linux` | Read from Tart's configuration for the image or VM, once the image is pulled | The guest, in place of what sand reads from Tart's configuration, so the OS label is known before the pull. See [VM source](#vm-source). |
| `hardware.ramGb` | `vm` | Whole number above 0, in GB of 1024 MiB | The image's | Memory the guest is given. See [Sizing runners and hosts](docs/sizing.md). |
| `hardware.cpuCores` | `vm` | Whole number above 0 | The image's | Cores the guest is given. |
| `hardware.display.width` | `vm` | Whole number above 0 | Required in a `display` | Width of the guest's display. |
| `hardware.display.height` | `vm` | Whole number above 0 | Required in a `display` | Height of the guest's display. |
| `hardware.display.unit` | `vm` | `pt` or `px` | Tart's | Unit of the width and height. |
| `hardware.display.refit` | `vm` | `true` or `false` | Tart's | Passes `--display-refit` or `--no-display-refit` to `tart set`. |
| `hardware.audio` | `vm` | `true` or `false` | Tart's | `false` boots the VM with `--no-audio`. |
| `mounts` | `vm` | List of mounts | None | Folders on the Mac shared with each VM. See [Directory mounts](#directory-mounts). |
| `mounts[].host` | `vm` | Folder path | Required | The folder on the Mac. |
| `mounts[].name` | `vm` | Name without `/` or `:` | The folder's name | The name the folder has in the guest. |
| `mounts[].mode` | `vm` | `ro` or `rw` | `rw`, with a warning | Whether jobs can write to the folder. |
| `cache.host` | `vm` | Folder path | None | The older name of `host.caches.runner`, still read with a warning for one release. |
| `cache.name` | `vm` | Text | None | Ignored, and goes in the next release. |
| `runnerCache` | `vm` | `linked`, `copy` or `false` | `linked` | How each VM gets the Actions runner. See [Sharing the unpacked runner](#sharing-the-unpacked-runner). |
| `run.noGraphics` | `vm` | `true` or `false` | `true` | Passes `--no-graphics` to `tart run`. See [VM run options](#vm-run-options). |
| `run.noClipboard` | `vm` | `true` or `false` | `false` | Passes `--no-clipboard`. |
| `run.nested` | `vm` | `true` or `false` | `false` | Passes `--nested`, for nested virtualization. |
| `run.rootDiskOpts` | `vm` | Text | None | Passed as `--root-disk-opts`. |
| `run.softnet` | `vm` | `true` or `false` | `false` | Boots the VM on Softnet. |
| `run.softnetAllow` | `vm` | List of rules, with `softnet: true` | None | Passed as `--net-softnet-allow`. |
| `run.softnetBlock` | `vm` | List of rules, with `softnet: true` | None | Passed as `--net-softnet-block`. |
| `run.softnetBlockHost` | `vm` | `true` or `false`, and `true` needs `softnet: true` | The value of `softnet` | Keeps jobs away from services on the Mac. |
| `diskSizeGb` | `vm` | Whole number above 0, in GB of 1000 MB | The image's | Size of the guest's disk. See [Sizing runners and hosts](docs/sizing.md). |
| `ssh.user` | `vm` | User name | `admin` | The user sand logs in as. See [SSH host keys and logins](#ssh-host-keys-and-logins). |
| `ssh.password` | `vm` | Text, empty only with `verify: required` | `admin` | Used with `verify: off`, and when `auto` falls back. |
| `ssh.port` | `vm` | 1 to 65535 | `22` | The guest's SSH port. |
| `ssh.connectMaxRetries` | `vm` | Whole number above 0 | `120` | SSH attempts before the VM is restarted. |
| `ssh.verify` | `vm` | `auto`, `required` or `off` | `auto` | Whether each VM gets a fresh host key that sand pins and a login key of its own. |
| `ssh.agentTimeout` | `vm` | Interval, or a number of seconds | `2m` | How long sand waits for the guest agent and for each setup step. |
| `toolCaches` | `vm` | List of at most 4 cache names | `[github]`, or `[]` while `toolCaches.github` is `false` | The tool caches the VM takes, in order. See [Tool cache disk](#tool-cache-disk). |

#### GitHub servers

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `name` | `github[]` | Text, unique ignoring case | The host of `serverUrl` | The entry's name in messages. Two entries on one host need a name each. |
| `serverUrl` | `github[]` | The instance's web URL, with no path | `https://github.com` | The GitHub Enterprise Server or GHE.com instance. See [GitHub Enterprise](#github-enterprise). |
| `appId` | `github[]` | Whole number above 0 | None | The App's numeric ID. Set this or `clientId`. See [GitHub App](#github-app). |
| `clientId` | `github[]` | Text without spaces | None | The App's client ID. Set this or `appId`. |
| `privateKeyPath` | `github[]` | File path | None | The App's private key. Set this or `privateKeyCommand`. |
| `privateKeyCommand` | `github[]` | List of a program and its arguments | None | Run without a shell, and prints the App's private key. See [Loading the key from a key store](#loading-the-key-from-a-key-store). |
| `organizations` | `github[]` | List of organization names | None | Organizations the App serves. Set this, `repositories` or both. See [Runner types](#runner-types). |
| `repositories` | `github[]` | List of `owner/name` | None | Repositories that get repository runners. |
| `runnerGroup` | `github[]` | Group name, with `organizations` | GitHub's default group | The runner group organization runners register in. See [GitHub App](#github-app). |
| `labels.add` | `github[]` | List of labels | None | Labels the runners of every type offered here carry. See [Labels](#labels). |
| `labels.remove` | `github[]` | List of whole labels | None | Labels to take away from them, ignoring case, built-in ones included. |
| `labels.name` | `github[]` | `true` or `false` | `true` | `false` leaves out the label of each type's name. |
| `labels.version` | `github[]` | `true` or `false` | `true` | `false` leaves out the version label of every type offered here. |
| `extraLabels` | `github[]` | List of labels | None | The older form of `labels.add`, deprecated and still read. |
| `maxRunners` | `github[]` | Whole number above 0 | No cap | The most VMs for this server at once, across types. See [On-demand runners](#on-demand-runners). |
| `pollInterval` | `github[]` | Interval | The top-level `pollInterval` | The shortest time between two reads of this server's queue. |
| `registration` | `github[]` | `jit` or `token` | `jit` | A single-use just-in-time runner for each VM, or a reusable registration token, which an on-demand route cannot use. See [How sand works](docs/how-sand-works.md#runner-registration). |
| `offers` | `github[]` | List of runner type names | Every type that no `script` entry uses | The types this server offers. See [Runner types](#runner-types). |
| `overrides` | `github[]` | Map of runner type names, each with a map of the keys in the next table or a list of such maps | None | Settings for one type on this server. See [Runner types](#runner-types). |

#### Overrides entries

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `organizations` | `github[].overrides.<type>`, `github[].overrides[]` | Some of the server's organizations | The server's, when the entry sets neither list | The organizations the entry covers. Setting this or `repositories` narrows the entry to what they name. |
| `repositories` | `github[].overrides.<type>`, `github[].overrides[]` | Some of the server's repositories | The server's, when the entry sets neither list | The repositories the entry covers. |
| `runnerGroup` | `github[].overrides.<type>`, `github[].overrides[]` | Group name, with an organization in the entry | The type's, otherwise the server's | The runner group the entry's organization runners register in. |
| `labels.add` | `github[].overrides.<type>`, `github[].overrides[]` | List of labels | None | Labels the entry's runners carry. See [Labels](#labels). |
| `labels.remove` | `github[].overrides.<type>`, `github[].overrides[]` | List of whole labels | None | Labels to take away from them, ignoring case, built-in ones included. |
| `labels.name` | `github[].overrides.<type>`, `github[].overrides[]` | `true` or `false` | `true` | `false` leaves out the label of the type's name. |
| `labels.version` | `github[].overrides.<type>`, `github[].overrides[]` | `true` or `false` | `true` | `false` leaves out the version label of the entry's runners. |
| `extraLabels` | `github[].overrides.<type>`, `github[].overrides[]` | List of labels | None | The older form of `labels.add`, deprecated and still read. |
| `warm` | `github[].overrides.<type>`, `github[].overrides[]` | Whole number, 0 or more | The type's, otherwise `0` | VMs kept booted and registered for each target the entry covers. See [On-demand runners](#on-demand-runners). |
| `maxRunners` | `github[].overrides.<type>`, `github[].overrides[]` | Whole number above 0, at least the VMs the entry keeps warm | The entry's warm VMs when it sets `warm` above 0. When it takes the type's `warm`, those VMs and what the type's `maxRunners` leaves once every route's warm VMs are counted. Otherwise no cap | The most VMs of the entry at once, warm ones included. |
| `idleTimeout` | `github[].overrides.<type>`, `github[].overrides[]` | Interval | The type's | How long the entry's on-demand VMs wait for a job. |
| `registration` | `github[].overrides.<type>`, `github[].overrides[]` | `jit`, or `token` when every VM of the entry is warm | The server's | How the entry's VMs register. |
| `runnerType` | `github[].overrides[]` | Name of a type the server offers | Required | The type a line of the older list form changes. That form is deprecated and still read; under a type's name, leave it out. |

#### Script entries

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `name` | `script[]` | Letters, digits, `-`, `_` and `.`, unique among script entries and runner types | Required | Its VMs are `<name>-1` to `<name>-<warm>`, and `--only` takes it. See [Agents of other CI systems](#agents-of-other-ci-systems). |
| `runnerType` | `script[]` | Name of a runner type with a `vm.source` | Required | The type whose VMs the entry runs. |
| `run` | `script[]` | Shell command | Required | Runs over SSH in each VM in place of an Actions runner. |
| `warm` | `script[]` | Whole number, 0 or more | `1` | How many VMs run the command at once. |
| `secrets.<name>.path` | `script[]` | File path, and `<name>` is letters, digits and `_`, not starting with a digit or `SAND_` | None | A file read on the Mac, which reaches the command as the environment variable `<name>`. Set this or `command`. |
| `secrets.<name>.command` | `script[]` | List of a program and its arguments, and `<name>` as for `path` | None | Run on the Mac without a shell, and what it prints reaches the command as `<name>`. |
| `drain` | `script[]` | Shell command | None | Runs in the VM when sand drains or reloads, until it exits 0. |

#### Host

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `memory` | `host` | Map of `use`, `reserve` and `liveCheck`, or `unlimited` | The defaults below | Memory sand's VMs may take. See [Host limits](#host-limits). |
| `memory.use` | `host` | Size such as `20GB`, or share such as `85%` | None | The most memory sand's VMs are given together. |
| `memory.reserve` | `host` | Size or share | `2GB` | Memory kept back on top of what macOS and other apps use. |
| `memory.liveCheck` | `host` | `all`, `onDemand` or `off` | `all` | Which boots check what macOS and other apps use now. |
| `cores` | `host` | Map of `use` and `reserve`, or `unlimited` | No limit | Cores sand's VMs may take. |
| `cores.use` | `host` | Whole number, or share such as `75%` | None | The most cores sand's VMs are given together. |
| `cores.reserve` | `host` | Whole number or share | None | Cores never given to VMs. |
| `disk` | `host` | Map of `use` and `reserve`, or `unlimited` | The defaults below | Disk sand may take. |
| `disk.use` | `host` | Size, or share of the volume that holds Tart's home | None | The most disk sand's images, VMs and caches take. |
| `disk.reserve` | `host` | Size or share | `5GB` | Free space that sand boots and pulls nothing below. |
| `caches.runner` | `host` | Folder path | `~/.cache/sand/actions-runner` | The runner cache, one folder for the whole Mac. See [Runner download and cache](#runner-download-and-cache). |
| `caches.tools` | `host` | Folder path | `~/.cache/sand/tool-cache` | Where sand keeps the tool cache images it builds, one folder for each cache. |
| `caches.dotComTokenPath` | `host` | File path | None | A github.com token that tool cache builds use to fetch action archives. See [Tool cache disk](#tool-cache-disk). |

#### Tool caches

| Key | In | Takes | Default | Meaning |
| --- | --- | --- | --- | --- |
| `from` | `toolCaches.<name>` | `github`, `none`, or `github@` and 7 to 40 lowercase hex characters of an actions/runner-images commit | `github` for `github`, `none` for any other cache | The GitHub list the cache starts from. The built-in `github` cache cannot take `none`, and `github: false` turns it off. See [How sand works](docs/how-sand-works.md#the-tool-cache-disk). |
| `tools.add` | `toolCaches.<name>` | Map of `node`, `go`, `python` or `ruby` to version patterns such as `3.12.*` | None | Tool versions to add. See [Tool cache disk](#tool-cache-disk). |
| `tools.remove` | `toolCaches.<name>` | The same as `tools.add` | None | Tool versions to take out of the list the cache starts from. |
| `actions.add` | `toolCaches.<name>` | List of `owner/repo@ref` or `owner/repo/path@ref` | None | Action archives to add. |
| `actions.remove` | `toolCaches.<name>` | List of `owner/repo` | None | Action repositories to take out of the list the cache starts from. |
| `steps[].uses` | `toolCaches.<name>` | `owner/repo@ref` or `owner/repo/path@ref` of a JavaScript action | Required in a step | A setup action that runs in the builder. |
| `steps[].with` | `toolCaches.<name>` | Map of the action's inputs, with no `${{ }}` | None | The inputs the action gets. |
| `script` | `toolCaches.<name>` | Shell script | None | Runs in the builder after the steps. |
| `env` | `toolCaches.<name>` | Map of variable names to values, where `${volume}` is the cache's mount point | None | Variables exported to jobs, and seen while building. |
| `commands` | `toolCaches.<name>` | Map of command names to paths that start with `${volume}/` | None | Programs added at the end of PATH, for jobs only. |
| `refresh` | `toolCaches.<name>` | `never` or an interval | `7d` | How often sand checks GitHub's list again. |
| `buildTimeout` | `toolCaches.<name>` | Interval from `10m` to `6h` | `90m` | The longest a build may run. |
| `image` | `toolCaches.<name>` | Disk image path | An image that sand builds under `host.caches.tools` | A macOS image made by hand, used as it is and never built. It cannot go with `from`, `tools`, `actions`, `steps`, `script`, `refresh` or `buildTimeout`. |

## Caveats

Expect a job that is running when the Mac sleeps to be interrupted. To keep the Mac awake, turn on "Prevent automatic sleeping when the display is off" in System Settings > Energy. On a laptop, turn on "Prevent automatic sleeping on power adapter when the display is off" in System Settings > Battery > Options. `caffeinate -i -w <pid>`, with the pid that `pgrep -x sand` prints, keeps the Mac from idle sleep until sand exits.

A Mac that boots more than about 253 VMs a day runs out of addresses for them, so on such a host shorten the DHCP lease with the command in [A host that boots many VMs a day](docs/sizing.md#a-host-that-boots-many-vms-a-day).

## Example files

These files are kept in the repository. The tests check that a page that shows one whole shows it as it is, and the scripts are linked from their pages. The launchd job's plist runs once you put in the run user, the launch agent's once you put in your user name, the wrapper runs as it is, `user-data.sh` once you replace each `REPLACE_ME`, and the configs once you put in your own IDs.

| File | What it is | Used on |
| --- | --- | --- |
| `fixtures/sample_runner_types_minimal_config.yml` | The Quick start's config | This page |
| `fixtures/sample_runner_types_one_target.yml` | A type that keeps its own `warm` and `runnerGroup` | This page |
| `fixtures/sample_runner_types_type_warm.yml` | A type that keeps one VM warm in each of two organizations | This page |
| `fixtures/sample_runner_types_config.yml` | The runner types example | This page |
| `fixtures/sample_script_config.yml` | The script entry example | This page |
| `fixtures/sample_runner_types_full_config.yml` | Every key of runner types, commented | Configuration, above |
| `fixtures/sample_overrides_list_config.yml` | `overrides` in the older list form, deprecated and still read | Runner types, above |
| `fixtures/sample_labels_config.yml` | A type that adds a label, removes one and leaves out its name | Labels, above |
| `fixtures/sample_extra_labels_config.yml` | `extraLabels`, the older form of `labels.add`, deprecated and still read | Labels, above |
| `fixtures/sample_runner_types_key_command_config.yml` | Keys loaded with `privateKeyCommand` | `docs/key-stores.md` |
| `fixtures/sample_runner_types_sizing.yml` | Runner types sized for one Mac | `docs/sizing.md` |
| `fixtures/sample_runner_types_ec2_mac.yml`, `fixtures/sample_runner_types_ec2_mac_key_command.yml` | The unattended install's example configs | `docs/unattended-install.md` |
| `fixtures/moving-from-runners/` | Each kind of entry of the older form beside the same setup in runner types | `docs/moving-from-runners.md` |
| `docs/signed-in-mac/dev.sand.agent.plist` | The launch agent | Start when you sign in, above, and `docs/signed-in-mac.md` |
| `docs/ec2-mac/dev.sand.runner.plist`, `docs/ec2-mac/sand-launch.sh` | The launchd job and its wrapper | Start at boot, above, and `docs/headless-mac.md` |
| `docs/ec2-mac/sand-host-bootstrap.sh` | The setup script | `docs/headless-mac.md` |
| `docs/ec2-mac/user-data.sh` | User data for a Mac instance's first boot on AWS | `docs/unattended-install.md` |
| `docs/ec2-mac/sand-guest-imds.pf`, `docs/ec2-mac/sand-pf-load.sh`, `docs/ec2-mac/dev.sand.pf-guest-imds.plist` | The block that keeps guests away from instance metadata | `docs/unattended-install.md` |

## Development

Build sand with `swift build` and run the unit tests with `swift test`. The end-to-end tests boot real VMs, and they need `tart`, `ssh`, `scp` and `python3` on the Mac, and `swift` too unless `SAND_BIN` points at a built sand:

```sh
./Tests/run
```

[Tests/README.md](Tests/README.md) lists the environment variables that change the image, the timeout and the SSH login.

## Acknowledgements

- https://github.com/openai/tart - doing all the heavy lifting interacting with VMs.
- https://github.com/traderepublic/Cilicon - sand is heavily inspired by Cilicon

## References

| What it shows | Source |
| --- | --- |
| One account can manage Homebrew while other accounts run what it installs, and `brew` run with `sudo` trusts the owner of its prefix with root | [Homebrew, Installation](https://docs.brew.sh/Installation) |
| An App that takes no webhook events has **Active** cleared under **Webhook** | [Registering a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) |
| GitHub stores only the public half of an App's private key | [Managing private keys for GitHub Apps](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps) |
| `pgrep` on Linux leaves out its own ancestors only with `-A`, while on macOS it leaves them out unless given `-a` | [procps-ng `pgrep(1)`](https://man7.org/linux/man-pages/man1/pgrep.1.html) and `man pgrep` on macOS |
| GitHub recommends an App's client ID over its App ID as the issuer of the token sand signs | [Generating a JSON Web Token for a GitHub App](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app) |
| A just-in-time runner takes at most one job and is then removed | [Secure use reference, using just-in-time runners](https://docs.github.com/en/actions/reference/security/secure-use#using-just-in-time-runners) |
| Which App permission each endpoint that sand calls needs | [Permissions required for GitHub Apps](https://docs.github.com/en/rest/authentication/permissions-required-for-github-apps) |
| The Cirrus Labs Linux images turn off cloud-init's data sources, so nothing makes new host keys for each clone | [Cirrus Labs Linux image templates, `99_cirruslabs.cfg`](https://github.com/cirruslabs/linux-image-templates/blob/main/99_cirruslabs.cfg) |
| Softnet's formula runs only on macOS 26 or later, and Tart's formula depends on it | [`openai/homebrew-tools`, `Formula/softnet.rb` and `Formula/tart.rb`](https://github.com/openai/homebrew-tools/tree/main/Formula) |
| Tart's manual installation downloads the latest release archive, and Tart from it has to run as `tart.app/Contents/MacOS/tart`, so that macOS picks up its provisioning profile | [Tart's quick start, manual installation](https://github.com/openai/tart/blob/main/docs/quick-start.md) |
| While another version of a formula is linked, Homebrew installs one named after a version without linking it and names the `brew link` command for it, and `brew link` of a formula named after a version unlinks the other versions first | [Homebrew/brew, `formula_installer.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/formula_installer.rb), [`cmd/link.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/cmd/link.rb) and [`unlink.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/unlink.rb) |
| A sandboxed Homebrew step does not keep the session's App Management right, so macOS refuses it a change inside an app bundle that has run | [Homebrew issue 24367](https://github.com/Homebrew/brew/issues/24367) |
| The Cirrus Labs Linux images give the `admin` user the password `admin` and passwordless `sudo` | [Cirrus Labs Linux image templates, cloud-init `user-data`](https://github.com/cirruslabs/linux-image-templates/blob/main/cloud-init/user-data.distro-with-admin-group) |
| `sysadminctl -addUser` takes the password after `-password`, and `-` in its place asks for it at a prompt | The usage text of `sysadminctl` on macOS |
| Automatic login is unavailable while FileVault is on, and manual login is then required | [Apple, How to log in automatically to a Mac user account](https://support.apple.com/en-us/102316) |
| Tart keeps the images it pulls from a registry in `~/.tart/cache/OCIs` | [Tart's FAQ, VM location on disk](https://github.com/openai/tart/blob/main/docs/faq.md) |
