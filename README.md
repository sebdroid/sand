# sand

sand runs ephemeral GitHub Actions runners in Tart virtual machines on an Apple silicon Mac. Each runner gets a fresh macOS or Linux VM for one job, and sand removes the VM and its GitHub registration when the job is done. sand can keep VMs booted and waiting, or boot them only when GitHub has a queued job for them.

> [!WARNING]
> A self-hosted runner runs whatever code the workflows that reach it contain. A job in a sand VM can reach services on the Mac and on your local network unless the runner uses Softnet, so do not offer sand runners to public repositories. [Keeping jobs away from the Mac](docs/guest-host-isolation.md) explains what a job can reach and how to close it off.

## Requirements

- A Mac with Apple silicon and macOS 15 or later.
- [Tart](https://tart.run/quick-start/) on your `PATH`. sand creates and runs every VM with Tart, so its quick start is worth reading first.
- A GitHub App that can register runners for your organization or repositories. [GitHub App](#github-app) says how to set one up.

## Install

Download sand from the [latest release](https://github.com/sebdroid/sand/releases/latest), check it, and install it in `/usr/local/bin`:

```sh
curl -fsSLO https://github.com/sebdroid/sand/releases/latest/download/sand-macos-arm64.tar.gz
curl -fsSLO https://github.com/sebdroid/sand/releases/latest/download/sand-macos-arm64.tar.gz.sha256
shasum -a 256 -c sand-macos-arm64.tar.gz.sha256 &&
  tar -xzf sand-macos-arm64.tar.gz &&
  sudo install -m 755 sand /usr/local/bin/sand
```

If `shasum` prints `FAILED`, nothing is unpacked or installed. Once sand is installed, install Tart with Homebrew:

```sh
brew install openai/tools/tart
```

## Quick start

This setup serves macOS jobs for one organization, with a VM that boots when a job asks for it.

First register a GitHub App, install it on your organization and generate a private key, as [GitHub App](#github-app) describes. Your browser downloads the key as a `.pem` file. Set `KEY` to that file's path, then move the key to sand's config folder and make it readable only by you:

```sh
KEY=~/Downloads/my-app.private-key.pem
mkdir -p ~/.config/sand &&
  mv "$KEY" ~/.config/sand/github-app.pem &&
  chmod 600 ~/.config/sand/github-app.pem
```

Then save this config as `sand.yml` in a folder of your choice, with your App's client ID and your organization in place of the examples:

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

From that folder, check the config and start sand:

```sh
sand validate && sand run
```

`sand validate` prints the runner type and the labels its runners carry. sand then boots a macOS VM for each queued job in `my-org` that asks for `runs-on: [self-hosted, macos-26]`. A Mac runs at most two macOS VMs at a time, so a third job waits for one of them to finish. sand removes each VM when its job is done. The first job waits while sand pulls the image, which is tens of gigabytes. Press Control-C to stop sand.

## Usage

| Command | What it does |
| --- | --- |
| `sand run` | Serves jobs until you stop it. |
| `sand run --watch-config` | Serves jobs and [reloads](#reloading-the-config) when the config file changes. |
| `sand run --dry-run` | Checks the config and pulls missing images without booting a VM. |
| `sand run --only <name>` | Serves only the named runner type or `runners` entry. Repeat it to name more. |
| `sand validate` | Checks the config and prints the routes it makes. |
| `sand doctor` | Checks Tart, `ssh` and `scp`, the config and each GitHub App key. |
| `sand doctor --jobs` | Also reads each job queue once and shows the route each queued job would get. |
| `sand destroy` | Removes the VMs and on-demand runners that a stopped sand left behind. |

Every command takes `--config <path>`. Without it, sand looks for the config as [Where files live](#where-files-live) describes.

## Exit codes

sand exits with one of these codes:

| Code | Meaning |
| --- | --- |
| 0 | Success. |
| 1 | The work failed, `validate` or `doctor` found an error, or `destroy` left a recorded on-demand runner in place, for example because another `sand run` holds the state file or the file cannot be read. |
| 64 | The command line is wrong, including an `--only` name that is not in the config. |
| 78 | `run` or `destroy` cannot start: the config, the log file or a required tool is missing or invalid, or the config leaves nothing to serve. `run` also exits 78 when it cannot load a GitHub App key its routes use, and a `run` with on-demand routes exits 78 when another `sand run` holds the state file or the file cannot be read. A restart fails the same way until the cause is fixed. |
| 128 + N | Stopped by signal N: 130 for SIGINT and 143 for SIGTERM. SIGHUP starts a reload instead of stopping sand. |

On SIGINT or SIGTERM, sand stops its runners, destroys their VMs and removes their GitHub registrations before it exits. A job that is still running is lost. sand gives up on the cleanup after 45 seconds, and a second signal makes it exit at once. [How sand works](docs/how-sand-works.md) has more on exit codes and error messages, and on how sand finds the config.

## Where files live

sand keeps its files in the home folder of the user it runs as. Under the launchd daemon of the headless or EC2 setup, that is the run user's home, such as `/Users/runner`, and not yours. The signed-in setup runs sand as you.

| File | Path |
| --- | --- |
| Config | The path given with `--config`, or else `./sand.yml` if that file exists, or else `~/.config/sand/config.yml`. The headless and EC2 setups use `~/sand.yml`, and the signed-in setup uses `~/.config/sand/config.yml`. |
| GitHub App key | Wherever `privateKeyPath` points. The examples and guides use `~/.config/sand/github-app.pem`. |
| Environment file of the headless and EC2 setups | `~/.config/sand/env` |
| Record of on-demand runners, and the files a reload hands over | `~/.local/state/sand/` |
| Actions runner downloads | `~/.cache/sand/actions-runner`, or the folder `vm.cache.host` names |
| VMs and images | `~/.tart`, which is Tart's own folder |
| Logs | The macOS unified log, subsystem `sand`. The launchd setups also write `~/Library/Logs/sand.log` and `~/Library/Logs/sand-launchd.log`. |

`XDG_CONFIG_HOME` can move the config folder. The page linked under [Exit codes](#exit-codes) says how, and what sand logs when it finds the config.

## Start up on boot

Pick the guide for how the Mac is used:

- [A Mac nobody signs in to](docs/headless-mac.md): a launchd daemon that starts sand at boot, as a user of its own.
- [Your own Mac](docs/signed-in-mac.md): a launch agent that starts sand when you sign in, without `sudo`. The page also lists how the two setups differ.
- [An EC2 Mac host](docs/ec2-mac.md): a script that sets up the launchd daemon from the instance's user data.

## Logs

sand logs to the macOS unified log with `os_log`. To see the log:

```sh
log show --predicate "subsystem == \"sand\"" --last 1h --info --debug
log stream --predicate 'subsystem == "sand"' --debug --info --style compact --color always
```

You can also write logs to a file:

```sh
sand run --log-file /tmp/sand.log
```

You can set `SAND_LOG_FILE` instead of passing `--log-file`. To change the level (default `info`), pass `--log-level <trace|debug|info|notice|warning|error|critical>` or `-v`/`-vv`.

New log files are created with mode 0600. An existing log file keeps its mode.

Control characters in log messages are written as `\xNN` escapes, so output from a VM cannot act on a terminal that is following the log.

sand keeps only the last 1 MiB of stdout and of stderr from each command it runs in the VM. Longer output starts with a `[sand: dropped N bytes of earlier output]` line.

## Reloading the config

`sand run` can move to a new config without losing a job. There are two ways to start a reload:

- With `--watch-config`, sand checks the config file every 5 seconds and reloads when its content changes. Touching the file does nothing, and a file that is missing or half written for a moment is not a change. The flag is off by default.
- SIGHUP always starts a reload, even when the file has not changed. This is also how sand picks up a new version installed behind the path it was started from, such as `/usr/local/bin/sand`, or a rotated GitHub App key.

With `--watch-config`, any change to the file's content starts a reload, even one that changes no setting, such as a new comment. sand's log then reads `no change to runner types, runners entries, servers or defaults`, and the reload goes ahead all the same. That makes a comment a way to force a reload when you cannot send a signal, for example when the config comes from a store such as Parameter Store and a timer only replaces the file. In that case add the comment to the config in the store, and the next run of the timer puts it in the file. A comment added only to the file on the host does not last there, because the timer puts the store's content back, and if the reload is still waiting for jobs to finish at that point, sand calls it off because the file is back to the running config.

Before anything changes, sand checks the new config the way a start would, including `sand validate` run by the program it will restart with. If the config is invalid, sand logs the problems once, with the texts `sand validate` prints, keeps serving with the config it has, and looks again when the file changes or it gets SIGHUP. A problem that can come right by itself, such as a missing tool, a key it cannot read or another `sand run` holding the state file, is checked again every minute.

The check also loads each GitHub App key the new config needs, the way a start does, so a reload is how sand picks up a rotated key, whether it is a file or comes from [`privateKeyCommand`](#loading-the-key-from-a-key-store). sand runs such a command when it checks the new config, again in the last check before the restart, and the restarted sand runs it once more when it starts. A command that fails is treated like a key file that is missing: sand logs its exit status, keeps serving with the key it already has, and tries again every minute. If the command fails only when the restarted sand starts, which a key file that disappears at that moment does too, sand exits 78 like any start that cannot load a key. The drain has already stopped the runners, so no running job is lost, but nothing is served until sand starts again. On the EC2 host, whose [job definition](docs/ec2-mac/dev.sand.runner.plist) keeps sand running (`KeepAlive`) and sets `ThrottleInterval` to 30, launchd starts sand again, at most once every 30 seconds, until the key loads, and the [launchd daemon](docs/headless-mac.md#5-the-launchd-job) of a headless Mac does the same (see `man launchd.plist`, also [online](https://keith.github.io/xcode-man-pages/launchd.plist.5.html)). Between reloads, sand loads a key again only when GitHub rejects the App's token with a 401, which is what happens once the key in use has been deleted on GitHub. It then reads the file or runs the command once, retries the request if the key has changed, and does this at most once every five minutes. So a new key that is added to the store while the old one still works is used after the next SIGHUP or restart.

A reload also refuses a config with a key sand does not know, wherever it is in the file. `sand validate` and a start only warn about such a key at the top level or anywhere in a `runners` entry, including its `vm`, `healthCheck` and `provisioner.config`, so that files that load today keep loading, but a mistyped key would quietly fall back to its default, so a reload does not go ahead with one. sand logs each unknown key with its place, the way `sand validate` names it, and keeps serving with the config it has. If the file gains such a key after sand checked it for the last time, while it stops its VMs before the restart, sand restarts on the config it checked and logs the file as not applied. The program sand will restart with has to know every key too, so when it is a different version from the running sand, a key that either of them does not know refuses the reload. Top-level keys that start with `x-`, which configs use for YAML anchors, are never reported and never refuse a reload. A host whose running config already has an unknown key, which a start accepts with a warning, therefore refuses every reload, including one forced with SIGHUP, until the key is fixed or removed. Restarting the service still starts sand on that config.

The same program is also asked for its `sand run --help`, and the reload is called off when that help does not list every option on the command line sand would restart it with. An older version that does not know `--watch-config` would otherwise exit on the option. On the EC2 host, launchd would then start sand again only 30 seconds later, because the [job definition](docs/ec2-mac/dev.sand.runner.plist) sets `ThrottleInterval`, the least time launchd leaves between two starts of a job, to 30 (see `man launchd.plist`, also [online](https://keith.github.io/xcode-man-pages/launchd.plist.5.html)). This is the same test that the EC2 host's [launch wrapper](docs/ec2-mac/sand-launch.sh) makes before it passes `--watch-config`. Like a missing tool, it is checked again every minute, so installing a newer version behind the same path lets the reload go ahead.

A valid config makes sand drain. It takes no new jobs, removes idle runners from GitHub with the same rule it uses to stop on-demand runners, lets a VM that is already booting finish its boot and removes it before its `preRun`, its runner install or its registration starts, and lets running jobs finish. If GitHub has not confirmed an idle runner's removal after 5 minutes, sand stops waiting for it and leaves it to the shutdown before the restart, as a normal shutdown would. Once nothing runs, sand checks the file once more, stops its VMs as a shutdown would, and restarts itself in the same process (with the same pid) on the new config. If the file goes back to the running config or turns invalid before then, sand calls the reload off and serves as before, without a restart. `stopAfter` counts the runs completed before a reload.

The log says when sand sees a change and what it changes, how many jobs it still waits for (at most once a minute), and when it restarts or calls the reload off. While it waits, queued jobs wait too, so a reload during a long job holds back capacity until that job ends. SIGINT and SIGTERM still stop sand at once. A reload keeps the command line and environment sand was started with, so changing those needs a restart. The one difference is that sand adds `--config` with the full path of a config it found without one, so the restarted sand runs the same file.

## Configuration

The config is a YAML file. The [Quick start](#quick-start) shows the smallest one, and [fixtures/sample_runner_types_full_config.yml](fixtures/sample_runner_types_full_config.yml) sets every key of runner types and says what each one does.

### VM source

`vm.source` selects the base VM that sand clones for each ephemeral runner.

OCI image pulled from a registry:

```yaml
vm:
  source:
    type: oci
    image: ghcr.io/cirruslabs/macos-runner:tahoe
```

`refresh` sets when sand pulls the image again:

```yaml
vm:
  source:
    type: oci
    image: ghcr.io/cirruslabs/macos-runner:tahoe
    refresh: 1d   # never, always, or an interval (default 1h): 30s, 15m, 2h, 1d, 1w, 1month
```

With `always`, sand pulls before it creates each VM, and some registries count every pull toward their rate limits. With an interval, it pulls when it creates the first VM after starting and again once the interval has passed. If a pull fails, sand keeps using the cached image and tries again later. Runners that share an image share one schedule, and the most frequent setting wins. `--dry-run` only pulls missing images.

Existing local Tart VM, referenced by name (as shown by `tart list`):

```yaml
vm:
  source:
    type: local
    name: expo-runner
```

For `local` sources sand skips the registry pull and clones the named VM directly (`tart clone <name> <ephemeral>`), so the VM must already exist in `~/.tart/vms` (or `$TART_HOME/vms`).

`vm.guest` (`macos` or `linux`) sets the guest's operating system. Without it sand reads it from the `config.json` Tart keeps for a pulled image or a local VM. `sand validate` and `sand doctor` warn when more than two warm VMs are macOS guests, since a Mac runs at most two macOS VMs at a time. A `runners` entry whose guest sand cannot tell is not counted, but a runner type whose guest it cannot tell counts as macOS.

If more than two warm VMs boot macOS guests, `sand run` starts two of them and the others wait for a free slot instead of failing to boot. Warm `runners` entries come first in config order, then the warm VMs of runner types. A VM whose image still has to be pulled joins that line only once the pull is done, because only then can sand tell which guest it boots. Each one keeps its slot until it stops, so a waiting VM starts only after one of the first ones ends, for example after its `stopAfter` runs. A VM whose guest sand still cannot tell after the pull is treated as macOS. On-demand VMs share whatever slots the warm ones leave free.

### GitHub App

A GitHub App is **required** for every `github` entry and for the `github` provisioner of a `runners` entry. Follow [Registering a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) on the GitHub server your runners serve, install the App on the organizations or repositories that sand should serve, and generate a private key. Then put the App's client ID, which is on its settings page, and the key's path in the config:

```yaml
github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
```

Keep the key readable only by you, as the [Quick start](#quick-start) does with `chmod 600`, because `sand validate` warns when other users have any access to it. The numeric App ID also works, as `appId` in place of `clientId`. A `runners` entry names the App under `provisioner.config` with the same `clientId` and `privateKeyPath`, but it takes one `organization`, an optional `repository` in that organization, and a `runnerName`, as the [runners entry example](#github-actions-runner-provisioner) shows.

When registering the App, the **minimum required permissions** are each of these that applies to your config:

- Repository permission `Actions`: read-only, to be able to read the queue of waiting jobs. Every route that boots VMs on demand needs it, and a runner type boots its VMs on demand unless an override keeps them warm.
- Organization permission `Self-hosted runners`: read and write, to be able to register a runner for each VM in an organization listed under `organizations`, remove the runner when the VM goes, and look up its runner group. A `runners` entry that names an `organization` and no `repository` needs it too. It covers the whole organization, whatever repositories the App is installed on.
- Repository permission `Administration`: read and write, to be able to do the same for a repository listed under `repositories` (or named by `repository` in a `runners` entry).

A config whose routes all keep their VMs warm can leave out `Actions`, although `sand doctor --jobs` still asks for it. GitHub adds the repository permission `Metadata` (read-only) by itself. `sand doctor --jobs` prints the permissions each installation has next to the ones sand needs.

_Note on runner groups:_ the repositories the App is installed on decide which queues sand reads, not which jobs a runner may take. GitHub offers a runner any waiting job whose labels match and whose repository the runner's [runner group](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) allows. Set `runnerGroup` to a group that only the right repositories can use, which works for organization runners only. Without it, runners join the organization's default group, which every private repository in the organization can use unless an owner has restricted it. Public repositories are left out by default.

Each VM registers a single-use just-in-time runner, so the VM never sees a registration token, and sand removes the runner when it removes the VM. A runner of a type is named `<type>-<5 hex characters>` and carries the labels `self-hosted`, the OS, the architecture, `sand`, the type name and any `extraLabels`. A runner of a `runners` entry is named `<runnerName>-<5 hex characters>` and carries the same labels without a type name. A `github` entry whose routes all keep their VMs warm, or a `runners` entry that boots nothing on demand, can set `registration: token` to register with `config.sh` and a reusable registration token instead, and `sand validate` warns when it does.

#### Loading the key from a key store

To keep the App's key in a secrets manager or the macOS Keychain instead of a file, set `privateKeyCommand` in place of `privateKeyPath`. Its value is a list with the program first and then each argument. sand runs it without a shell and reads the key from what it prints:

```yaml
privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, us-east-1, --secret-id, sand/github-app-private-key, --query, SecretString, --output, text]
```

[docs/key-stores.md](docs/key-stores.md) has the commands for AWS, the Keychain and 1Password, and says when sand runs the command.

#### GitHub Enterprise

To serve GitHub Enterprise Server or GHE.com, give a `github` entry the instance's web URL, without a path, as `serverUrl`:

```yaml
github:
  - serverUrl: https://github.example.com
    clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [platform]
```

Register the App on that instance. sand still downloads the runner from github.com and api.github.com, so the Mac needs to reach both. If the instance uses a private CA, both the Mac's System keychain and the VM image need to trust it. A `runners` entry takes `serverUrl` under `provisioner.config` in the same way.

### GitHub Actions runner provisioner

```yaml
runners:
  - name: runner-1
    vm:
      source:
        type: oci
        image: ghcr.io/cirruslabs/macos-runner:tahoe
      cache:
        host: ~/.cache/sand/actions-runner
    provisioner:
      type: github
      config:
        clientId: Iv23liExampleClient0
        organization: my-org
        repository: my-repo
        privateKeyPath: ~/.config/sand/github-app.pem
        runnerName: runner-1
        registration: jit   # or token
    healthCheck:
      command: "pgrep -fl /Users/admin/actions-runner/run.sh"
      interval: 30
      delay: 60
```

sand downloads the Actions runner on the host, checks it against the SHA-256 digest GitHub publishes for the release, and copies the verified tarball into each VM over `scp`. The guest never gets write access to the cache, so a job cannot tamper with the runner used by later VMs (a runner may still update itself inside its own VM).

Verified tarballs are kept in `vm.cache.host` (default `~/.cache/sand/actions-runner`), with a `.sha256` file next to each and the three newest versions retained per platform. sand checks for a new runner release once a day; if GitHub is unreachable it falls back to the newest verified tarball in the cache.

Common pitfalls:
- `vm.cache.host` must be a directory (missing paths are created; file paths are rejected).
- `vm.cache` is ignored unless the provisioner type is `github`.
- `scp` must be available on the host.

`runners` entries that use the same App can share its settings with a YAML anchor under a top-level key that starts with `x-`:

```yaml
x-app: &app
  serverUrl: https://github.example.com
  clientId: Iv23liExampleClient0
  organization: platform
  privateKeyPath: ~/.config/sand/github-app.pem

runners:
  - name: mac-1
    provisioner:
      type: github
      config: {<<: *app, runnerName: mac-1}
  - name: mac-2
    provisioner:
      type: github
      config: {<<: *app, runnerName: mac-2}
```

### Runner types

When one Mac serves several images for more than one GitHub server, a `runners` entry for every pair repeats the same image and App settings again and again. You can instead define each kind of VM once under `runnerTypes` and each server once under `github`, and sand works out the runners from there:

```yaml
defaults:
  vm:
    hardware: { ramGb: 8, cpuCores: 4 }
    cache: { host: ~/.cache/sand/actions-runner }
  healthCheck:
    command: pgrep -fl /Users/admin/actions-runner/run.sh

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
      - { runnerType: macos-27, runnerGroup: macos-27, extraLabels: [xcode-27], maxRunners: 1 }
      - { runnerType: macos-15, organizations: [ios], warm: 1 }

runners:
  - name: lint
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest } }
    provisioner: { type: script, config: { run: ./lint.sh } }
```

Each `github` entry names its App's key with `privateKeyPath`, or with `privateKeyCommand` to load it from a [key store](#loading-the-key-from-a-key-store). Each type takes whatever it leaves out from `defaults`. [Sizing runners and hosts](docs/sizing.md) shows what a macOS and a Linux runner took from a Mac in testing at several `hardware` sizes, the smallest sizes Tart accepts, and how to work out `maxRunners` for a host. A server offers every type unless `offers` lists some, so the github.com entry here offers three types, and `work` offers all four. An `overrides` line changes one type on one server and never takes a type away: on `work`, macos-27 registers in its own runner group with an extra label and runs one VM at most, and macos-15 keeps one VM warm for `ios`. The App has to be installed on every organization under `organizations`. sand watches the repositories of those organizations for queued jobs and registers each VM in the organization of the job it was booted for, so one type serves all of them. A repository under `repositories`, such as `someone/tool`, gets a repository runner instead.

Every runner of a type carries the labels `self-hosted`, the OS, `ARM64`, `sand` and the type name, followed by any `extraLabels`. `sand validate` prints each type on each server with its targets, labels, warm VMs and caps. To limit a Mac to some types and `runners` entries, pass `--only <name>` once for each. A `runners` entry can also move to on demand with `warm: 0`, or keep one VM warm and allow more with `maxRunners`.

A warm VM of a type runs the same loop as a warm `runners` entry. It is named `<type>-warm<n>`, numbered from 1 for each type across the whole file, so `--only` never renumbers it, and its runner registers as `<type>-<5 hex chars>` with exactly the labels of its route. `sand destroy` removes these VMs along with those of the `runners` entries, and `sand validate` refuses another name that could clash with these VM names. Because `defaults`, `runnerTypes`, `github` and `pollInterval` are now sections of their own, a YAML anchor kept under one of those names has to move under a key that starts with `x-`.

### On-demand runners

If a route has no warm VMs, or allows more VMs than it keeps warm, sand boots its VMs only when GitHub has a queued job for them. It reads each server's queue at most every `pollInterval`, gives each queued job to the one route whose labels hold all of the job's labels, and lets idle or booting sand runners take the oldest jobs first. A job that is left over gets a VM if its route has room under every cap that applies and a macOS slot is free. When several routes wait for one slot, the route whose oldest job has waited longest gets it. Just before it boots, sand reads the job again and boots only if it is still queued. Every boot, stop and waiting job is logged with its reason.

An on-demand VM boots only once its image is on the Mac, and an image that is already there can be used as soon as sand starts. sand downloads the missing images one at a time, starting with the one a waiting job needs, so that job does not wait for images that no job has asked for yet.

Each on-demand VM is named `<type>-od<n>`, or `<name>-od<n>` for a `runners` entry, and registers a just-in-time runner at the scope of the job it was booted for, so it runs one job and goes. GitHub, not sand, picks which runner takes a job, so a VM may run another matching job than the one it was booted for. A VM that takes no job is removed after its `idleTimeout`, or after one minute when another route waits for the slot it holds. When sand removes a runner it deletes the registration first and stops the VM only once GitHub agrees. If GitHub answers that the runner is running a job, the VM keeps running until the job ends.

Some queued jobs cannot start yet, for example the held legs of a matrix with `max-parallel`. A VM booted for such a job is removed idle, and each such boot delays the next boot for the same labels on that route by one minute, doubling up to ten, until a runner of that route finishes a job. A type whose VMs fail to boot, or whose registration fails at a scope, backs off from 10 seconds, doubling up to five minutes, while the slot goes to the next route.

sand records every on-demand VM in `~/.local/state/sand/on-demand.json` before it creates it, and only one `sand run` with on-demand routes can use that file at a time, so a second one on the same Mac refuses to start and exits 78. A config with only warm `runners` entries never takes this lock unless the file exists, and then only to clean up what an earlier run left. At start, sand removes the registration and then the VM of every recorded runner, while the warm runners start at once. A recorded VM whose runner may still be running a job is kept, and it holds its slot until GitHub lets sand delete the registration. `sand destroy` does the same for every record, then exits 1 if a record stays or another `sand run` holds the file. If the file cannot be read, a `sand run` with on-demand routes refuses to start, says how to recover and exits 78.

On shutdown, sand deletes the registration of every idle on-demand runner first and then stops every VM. As with warm runners, a job that is still running is lost. The runner that was running it does not disappear from GitHub at once: GitHub refuses to delete a runner while it believes the runner has a job, so that runner stays listed as offline and busy until GitHub fails the job. In a test on GitHub Enterprise Cloud that took about ten minutes. sand keeps the runner in its record, asks again after its next start until GitHub agrees, and logs `deleted runner` when it has; in that test it was 18 seconds after GitHub failed the job. `sand destroy` removes such a runner the same way.

### Checking the job queue

If you want to see what sand reads from GitHub to boot runners on demand, run `sand doctor --jobs`. Once the config passes its checks, sand reads the queue once for every server and App that a `github` entry or a `runners` entry with a GitHub provisioner names, the way the scheduler will. A `runners` entry reads with the `github` entry of the same server and App when there is one. For each App installation it prints whether it is reachable, the permissions it was granted next to the ones sand needs, how many repositories it watches, the runner groups the routes use, and every queued job with the route it would get or the reason it gets none.

It also estimates how long one round through all the watched repositories takes at the server's `pollInterval`, and warns when that is longer than five minutes, because a queued job can wait that long before sand sees it. Narrowing the App's repository selection shortens the round.

The check fails when a server cannot be reached, the App is not installed on a target, an installation is suspended or lacks a permission, GitHub asks sand to wait, a watched repository cannot be read, or a route names a runner group that does not exist. A job that matches no route is not a failure, since jobs for GitHub-hosted runners and other self-hosted runners wait in the same queue. The GitHub App section lists the permissions it checks.

The check changes nothing on GitHub. Apart from the installation token that every sand run requests, it only sends GET requests to the [workflow runs](https://docs.github.com/en/rest/actions/workflow-runs), [workflow jobs](https://docs.github.com/en/rest/actions/workflow-jobs) and [runner groups](https://docs.github.com/en/rest/actions/self-hosted-runner-groups) endpoints.

When a `sand run` has left a state file on this Mac, the check also prints its recorded on-demand runners, boot delays and backoffs, and adds to a job's line what holds its boot back. Delays and backoffs only matter while that `sand run` is running, so when it has stopped the check says so and leaves them out.

### Custom provisioner script

```yaml
runners:
  - name: runner-1
    vm:
      source:
        type: oci
        image: "ghcr.io/cirruslabs/ubuntu:latest"
      hardware:
        ramGb: 4
      ssh:
        user: admin
        password: admin
        port: 22
        connectMaxRetries: 120  # default 120; SSH attempts before the VM is restarted
    provisioner:
      type: script
      config:
        run: |
          echo "Hello World" && sleep 10
    healthCheck:
      command: "true"
```

If `healthCheck` is omitted, sand runs `echo healthcheck` every 30s after a 60s delay.

### Stopping after a number of runs

Set `stopAfter: N` on a runner to stop it after `N` runs instead of starting a fresh VM forever. If a run ends early because the VM gets no IP, SSH never becomes ready, or a health check or stage fails, sand exits with code 1 instead of counting it as a run. When the config also has on-demand routes, `sand run` keeps serving them after every `stopAfter` entry has finished, and a run that ends early stops every other runner as a shutdown would before sand exits with code 1.

### VM run options

`vm.run` controls how each VM is booted via `tart run`:

```yaml
runners:
  - name: runner-1
    vm:
      run:
        noGraphics: true    # default true; pass --no-graphics
        noClipboard: false  # default false; pass --no-clipboard when true
        nested: false       # default false; pass --nested for nested virtualization
        rootDiskOpts: null  # optional; passed as --root-disk-opts
        softnet: false      # default false; pass --net-softnet when true
        softnetAllow: null  # optional list; passed as --net-softnet-allow (needs softnet: true)
        softnetBlock: null  # optional list; passed as --net-softnet-block (needs softnet: true)
        softnetBlockHost: null  # defaults to softnet; keeps jobs away from services on the Mac, false turns it off
```

Set `nested: true` to boot the VM with `tart run --nested`, enabling nested virtualization inside the guest. This requires an Apple Silicon host and guest that support it (see the [Tart docs](https://tart.run/)).

Set `rootDiskOpts` to tune the root disk with `tart run --root-disk-opts`. Since runner VMs are thrown away after each job, `caching=cached,sync=none` trades crash consistency for much faster guest fsync.

Set `softnet: true` to boot the VM with `tart run --net-softnet`. [Softnet](https://github.com/openai/softnet) keeps the VM away from other VMs and from private addresses. It needs macOS 26 on the host and the `softnet` binary with the SUID bit set (or passwordless sudo). A Softnet VM gets its address from Softnet and not from the Mac's DHCP server, so sand asks the [Tart guest agent](https://github.com/cirruslabs/tart-guest-agent) inside the VM for it (`tart ip --resolver agent`). The image therefore has to include the agent, which the Cirrus Labs images do.

`softnetAllow` and `softnetBlock` take Softnet rules, which sand joins with commas and passes as `--net-softnet-allow` and `--net-softnet-block`. The simplest rule is an address range such as `10.20.0.0/16`, but a rule can also carry a direction, a protocol and a port, as in `out proto tcp @host port 8080`, where `@host` is the VM's gateway, an address of the Mac itself ([Softnet's help](https://github.com/openai/softnet/blob/0.26.0/src/main.rs), [rule grammar](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rule.pest)). Tart's own help still calls the lists CIDRs and says the longest prefix wins ([Run.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Run.swift)), but Softnet 0.26.0 ranks a rule with a port first, then the longest prefix, then a rule with a protocol, then the narrowest port range, and a block wins a tie ([rules.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs)). Anything a job needs on a private address, such as a GitHub Enterprise Server instance, needs an allow entry. sand only checks that an entry is not empty and has no comma, so a mistyped rule shows up when Softnet refuses to start and the VM does not boot.

A job can reach any service that listens on all of the Mac's addresses, such as a dev server, a database or file sharing, at the VM's gateway address. That holds on Tart's default network, and on Softnet when `softnetBlockHost` is off: in testing, on a Mac with macOS 26.7, Tart 2.42.0 and Softnet 0.26.0, a job on each network reached a test listener on the Mac. Softnet lets traffic to the gateway through on purpose, "otherwise things like SSH to a VM won't work" ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)). [Keeping jobs away from the Mac](docs/guest-host-isolation.md) lists what a guest can reach on each network and what you can do on Tart's default network.

`softnetBlockHost` keeps a Softnet VM's jobs away from the Mac, and it is on whenever `softnet` is, unless you set `softnetBlockHost: false`. So a Softnet config written before the key existed gets these rules too, and `false` brings back the old lists as written. sand then puts these rules in front of your own entries:

```yaml
softnetBlock: ["out @host", "out proto tcp @host port 1:65535", "out proto udp @host port 1:65535", "out 224.0.0.0/4"]
softnetAllow: ["out proto udp @host port 53", "out proto tcp @host port 53"]
```

They block every connection the guest starts toward the Mac except name lookups on port 53, and they also block multicast, which Softnet would otherwise let through. sand still reaches the guest over SSH, because Softnet tracks a connection the Mac starts and lets the guest's replies through ([host.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/host.rs)). The internet stays open, and the local network stays closed, as it is on Softnet without the key. To let jobs use one service on the Mac, allow its port, such as `out proto tcp @host port 8080`, which outranks the built-in block because its port range is narrower. A TCP or UDP allow on `@host` without a port opens nothing, and `sand validate` warns about it. `out proto icmp @host` does open ping to the Mac, because the port blocks do not apply to ICMP and a rule with a protocol outranks the plain `out @host` block. A broad allow such as `out proto tcp port 443` does not open the Mac either, because the block names the gateway's own address and so has the longer prefix. The line sand logs for each Softnet VM shows the lists as it passes them.

In testing, these exact rules were written into the config by hand and run with Linux and macOS guests. sand reached the guests over SSH and the runners ran their jobs, among them one on each guest that did nothing for seven minutes. Name lookups worked, `github.com`, `ghcr.io`, `1.1.1.1` and `1.0.0.1` answered on port 443, and the test listener on the Mac gave no answer, while jobs on Tart's default network reached it. A broad allow for the listener's port did not open it, and an allow for that port on `@host` did. [Keeping jobs away from the Mac](docs/guest-host-isolation.md) has the details. What follows is read from Softnet's source.

A rule with a direction switches Softnet to a stateful mode for the whole VM. In that mode a rule without a direction applies to incoming traffic as well ([rules.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs)), and a packet that one of your allow rules lets through only passes when Softnet can track its flow ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)). Its table holds at most 32,768 flows ([flows/mod.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/mod.rs)), and an idle TCP flow expires after 5 minutes ([tcp.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs)). So that your entries keep their meaning, sand rewrites them when none of them has a direction: each one gets `out` in front, which is the same outgoing rule without the copy for incoming traffic that the stateful mode would add. When one of your entries already has a direction, Softnet was in that mode before, and sand passes your entries as written. An entry that matches a built-in one is passed once. What the rewrite cannot keep is that an allowed range is now tracked, so traffic to it that Softnet cannot track, such as IP fragments or ICMP other than ping, is dropped. That also covers a connection the guest opened to an allowed range, such as a GitHub Enterprise Server on a private address: if the guest sends nothing on it for 5 minutes, its flow expires, and the guest's next packet on it is dropped, because only the side that started a flow keeps it fresh ([tcp.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs), [README](https://github.com/openai/softnet/blob/0.26.0/README.md)). Traffic to the internet that no allow entry names is not affected. This is read from source and has not been tried. When none of your entries has a direction, a block on a range that covers the gateway, such as `10.0.0.0/8`, used to cut off name lookups and sand's own SSH, and with the key and the rewrite both work. To close name lookups as well, add the two port 53 rules above to `softnetBlock`, where they cancel the built-in allows.

Softnet 0.26.0 is the only version known to work with the key, because it is the only one that has been read and run. Softnet learned protocols and ports in 0.25.0, but no release note mentions `@host`, so the first release that understands every built-in rule is not known ([release notes](https://github.com/openai/softnet/releases)). `softnet --version`, which came in 0.23.0, shows which one a host has. Softnet reads the rules when it starts and gives up on one it cannot parse ([main.rs](https://github.com/openai/softnet/blob/0.26.0/src/main.rs)), so on an older Softnet a VM with the key is expected not to boot at all rather than run unprotected. The key also needs Tart 2.30.0 or later, because sand passes the built-in rules with `--net-softnet-block`, which came in that release ([Tart releases](https://github.com/openai/tart/releases/tag/2.30.0)). Only Tart 2.42.0 has been read and run, and an older Tart is expected to reject the option, so the VM does not boot. Neither has been tried.

### Directory mounts

To share a host directory with a runner's VMs, list it under `vm.mounts`:

```yaml
runners:
  - name: runner-1
    vm:
      mounts:
        - host: ~/ci-data   # host directory
          name: data        # optional; defaults to the directory name
          mode: ro          # ro or rw; defaults to rw
```

A mount without `mode` is read-write, so later jobs see the files earlier jobs leave there, and `sand validate` warns about it.

`sand validate` also warns when a writable mount contains a GitHub runner's cache (`vm.cache.host`, by default `~/.cache/sand/actions-runner`), since a job could then replace the runner that later VMs use.

### Caching

Dependency caching (`actions/cache`, the `cache:` input of the setup actions) works on sand runners as it does anywhere else.

Tools are different. Every VM starts with an empty tool cache, so `setup-node`, `setup-python` and the like download their tool on every job. To avoid that, share a host directory read-only and copy it in before the runner starts:

```yaml
runners:
  - name: runner-1
    vm:
      mounts:
        - host: ~/.cache/sand/toolcache
          name: toolcache
          mode: ro
    preRun: |
      mkdir -p /Users/runner/hostedtoolcache
      cp -R "/Volumes/My Shared Files/toolcache/." /Users/runner/hostedtoolcache/
      echo 'export RUNNER_TOOL_CACHE=/Users/runner/hostedtoolcache' >> ~/.bash_profile
```

`preRun` and `postRun` are shell commands that sand runs over SSH in each VM before and after the provisioner. A `rw` mount avoids the copy, but see Directory mounts above.

## Caveats

macOS hands out DHCP leases for 24 hours, so a Mac that boots more than about 253 VMs a day runs out of addresses. To shorten the lease to 10 minutes, run:

```sh
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 600
```

The command uses `-dict-add` because `-dict` would replace the other keys in `bootpd`.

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
| GitHub recommends an App's client ID over its App ID as the issuer of the token sand signs | [Generating a JSON Web Token for a GitHub App](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app) |
| A just-in-time runner takes at most one job and is then removed | [Secure use reference, using just-in-time runners](https://docs.github.com/en/actions/reference/security/secure-use#using-just-in-time-runners) |
| Which App permission each endpoint that sand calls needs | [Permissions required for GitHub Apps](https://docs.github.com/en/rest/authentication/permissions-required-for-github-apps) |
