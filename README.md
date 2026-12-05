# sand

sand runs ephemeral GitHub Actions runners in Tart virtual machines on an Apple silicon Mac. Each runner gets a fresh macOS or Linux VM for one job, and sand removes the VM and its GitHub registration when the job is done. sand can keep VMs booted and waiting, or boot them only when GitHub has a queued job for them.

> [!WARNING]
> A self-hosted runner runs whatever code the workflows that reach it contain. A job in a sand VM can reach services on the Mac and on your local network unless the runner uses Softnet, so do not offer sand runners to public repositories. [Keeping jobs away from the Mac](docs/guest-host-isolation.md) explains what a job can reach and how to close it off.

## Requirements

- A Mac with Apple silicon and macOS 15 or later.
- [Tart](https://tart.run/quick-start/) on your `PATH`. sand creates and runs every VM with Tart, so its quick start is worth reading first.
- A GitHub App that can register runners for your organization or repositories. The GitHub App section below says how to set one up.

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

On SIGINT or SIGTERM, sand stops its runners, destroys their VMs and removes their GitHub registrations before it exits. A job that is still running is lost. sand gives up on the cleanup after 45 seconds, and a second signal makes it exit at once. [How sand works](docs/how-sand-works.md#exit-codes-and-error-messages) has more on exit codes and error messages.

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

`XDG_CONFIG_HOME` can move the config folder. [Finding the config](docs/how-sand-works.md#finding-the-config) says how, and what sand logs when it finds the config.

## Start up on boot

Pick the guide for how the Mac is used:

- [A Mac nobody signs in to](docs/headless-mac.md): a launchd daemon that starts sand at boot, as a user of its own.
- [Your own Mac](docs/signed-in-mac.md): a launch agent that starts sand when you sign in, without `sudo`. The page also lists how the two setups differ.
- [An EC2 Mac host](docs/ec2-mac.md): a script that sets up the launchd daemon from the instance's user data.

## Logs

sand logs to the macOS unified log under the subsystem `sand`. These commands show the last hour of the log and follow it as sand writes it:

```sh
log show --predicate 'subsystem == "sand"' --last 1h --info --debug
log stream --predicate 'subsystem == "sand"' --info --debug --style compact
```

To write the log to a file as well, pass `--log-file <path>` or set `SAND_LOG_FILE`. sand creates a new log file with mode 0600 and leaves the mode of an existing one as it is. The level is `info` unless you pass `--log-level` with `trace`, `debug`, `notice`, `warning`, `error` or `critical`, or `-v` for `debug` and `-vv` for `trace`.

## Reloading the config

`sand run` can move to a new config without losing a job.

> [!WARNING]
> Only a sand whose `sand run --help` lists `--watch-config` can reload. An older sand stops at once on SIGHUP, and the jobs it was running are lost.

Start sand with `--watch-config`, and it checks the config file every 5 seconds and reloads when the file's content changes:

```sh
sand run --watch-config
```

With or without the flag, sending the running sand SIGHUP makes it reload once, for example with `pkill -HUP -x sand`. SIGHUP reloads even when the file has not changed, which is how sand picks up a rotated GitHub App key or a newer sand installed at the path it was started from.

sand first checks the new config the way a start would. If the check fails, sand logs why and keeps serving with the config it has. Unlike a start, a reload refuses a config with a key that sand does not know, so while the running config has such a key, sand refuses every reload until you fix it.

When the check passes, sand takes no new jobs, removes its idle runners, lets running jobs finish, and then restarts itself in the same process on the new config. Queued jobs wait until then. The restart keeps the command line and environment that sand started with, so changing either of them needs a full restart. [How sand works](docs/how-sand-works.md#reloading-the-config) covers the edge cases.

## Configuration

The config is a YAML file. The [Quick start](#quick-start) shows the smallest one, and [fixtures/sample_runner_types_full_config.yml](fixtures/sample_runner_types_full_config.yml) sets every key of runner types and says what each one does.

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

`vm.guest` is `macos` or `linux`. Without it, sand reads the guest from the configuration that Tart keeps for the image or VM. A Mac runs at most two macOS VMs at a time, so further macOS VMs wait for a free slot, and sand counts a VM whose guest it cannot tell as macOS.

### GitHub App

A GitHub App is **required** for every `github` entry and for the `github` provisioner of a `runners` entry. Follow [Registering a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) on the GitHub server your runners serve, install the App on the organizations or repositories that sand should serve, and generate a private key. Then put the App's client ID, which is on its settings page, and the key's path in the config:

```yaml
github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
```

Keep the key readable only by you, as the Quick start does with `chmod 600`, because `sand validate` warns when other users have any access to it. The numeric App ID also works, as `appId` in place of `clientId`. A `runners` entry names the App under `provisioner.config` with the same `clientId` and `privateKeyPath`, but it takes one `organization`, an optional `repository` in that organization, and a `runnerName`, as the [runners entry example](#runners-entries) shows.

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

### Runner types

Define each kind of VM once under `runnerTypes` and each GitHub server once under `github`, and sand makes a route for every type on every server that offers it. This example serves four types for github.com and for a GHE.com instance, next to one `runners` entry:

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

Each type takes what it leaves out from `defaults`. A server offers every type unless `offers` lists some, so github.com offers three types here and `work` offers all four. An `overrides` line changes one type on one server without taking it away: on `work`, macos-27 registers in its own runner group with an extra label and runs at most one VM, and macos-15 keeps one VM warm for `ios`.

The App has to be installed on every organization under `organizations`. sand watches their repositories for queued jobs and registers each VM in the organization of the job it was booted for. A repository under `repositories`, such as `someone/tool`, gets a repository runner instead.

`sand validate` prints every route with its targets, labels, warm VMs and caps. To serve only some types and `runners` entries on a Mac, pass `--only <name>` once for each. [Sizing runners and hosts](docs/sizing.md) helps you choose `hardware` and `maxRunners`.

### On-demand runners

A route boots its VMs on demand when it keeps none warm, or when it allows more VMs than it keeps warm. sand reads each server's queue every `pollInterval` and boots a VM for a queued job when the job's labels are all among the route's labels and the route has room under its caps. GitHub, not sand, decides which runner takes a job, so a VM may run a different matching job than the one it was booted for.

| Setting | Description | Default |
| --- | --- | --- |
| `warm` | VMs a route keeps booted and registered. | `0` for a runner type, `1` for a `runners` entry |
| `maxRunners` | The most VMs at once, warm ones included. An on-demand Linux type needs one. | No cap on a type or server. On an `overrides` line, the line's `warm` when it sets one, otherwise no cap. `1` on a `runners` entry |
| `idleTimeout` | How long an on-demand VM waits for a job before sand removes it. | `5m` |
| `pollInterval` | The shortest time between two reads of a server's queue. | `30s` |

sand records its on-demand VMs in `~/.local/state/sand/on-demand.json`, so only one `sand run` with on-demand routes can run on a Mac, and a second one exits 78. A job that is still running when sand shuts down is lost. [How sand works](docs/how-sand-works.md#on-demand-runners) covers the rest, including the cleanup after a stop.

### Checking the job queue

`sand doctor --jobs` reads each server's queue once, the way `sand run` does, and changes nothing on GitHub. It prints each App installation's permissions next to the ones sand needs, and each queued job with the route it would get or the reason it gets none. It exits 1 when a server cannot be reached or an installation is missing, suspended or short of a permission, but not for a job that no route matches, because other runners' jobs share the queue. It also warns when one round through the watched repositories takes longer than five minutes, because a queued job can wait that long before sand sees it.

### Runner download and cache

sand downloads the Actions runner on the Mac, checks it against the SHA-256 digest that GitHub publishes for the release, and copies it into each VM over `scp`, so a job never gets write access to the runner that later VMs use. It looks for a new release once a day.

The cache is `vm.cache.host`, which defaults to `~/.cache/sand/actions-runner`. sand keeps the three newest versions for each platform there and uses the newest one when GitHub cannot be reached.

### Runners entries

A `runners` entry describes one VM and its GitHub registration in one place, without runner types. It keeps one VM warm unless it sets `warm`:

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

Entries that use the same App can share its settings with a YAML anchor. Keep the anchor under a top-level key that starts with `x-`, which sand ignores without a warning. Any other top-level name is either a setting or an unknown key that sand warns about:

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

### Custom provisioner script

A `script` provisioner runs your own commands in the VM over SSH instead of an Actions runner:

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

Without `healthCheck`, sand runs `echo healthcheck` every 30 seconds after a 60-second delay.

### Stopping after a number of runs

Set `stopAfter: N` on a `runners` entry to stop it after `N` runs instead of booting fresh VMs forever. A run that ends early, because the VM gets no IP address, SSH never becomes ready, or a health check or stage fails, does not count: sand stops its other runners as a shutdown would and exits 1. When the config also has on-demand routes, `sand run` keeps serving them after every `stopAfter` entry has finished.

### VM run options

`vm.run` sets how sand boots each VM with `tart run`:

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

`nested: true` turns on nested virtualization in the guest, which needs a Mac and a guest that support it. `rootDiskOpts` tunes the root disk: because each VM is thrown away after its job, `caching=cached,sync=none` trades crash consistency for much faster writes in the guest.

Set `softnet: true` to boot the VM on [Softnet](https://github.com/openai/softnet), which keeps it away from other VMs and from private addresses. Softnet needs macOS 26 on the Mac and the `softnet` binary with the SUID bit set, or passwordless `sudo`. sand asks the [Tart guest agent](https://github.com/openai/tart-guest-agent) for the VM's address, so the image has to include the agent, as the Cirrus Labs images do.

`softnetAllow` and `softnetBlock` take Softnet rules, such as `10.20.0.0/16` or `out proto tcp @host port 8080`, where `@host` is the Mac as the VM sees it. Anything a job needs on a private address, such as a GitHub Enterprise Server, needs an allow entry. The guide _Keeping jobs away from the Mac_ explains how Softnet tracks such a connection, lists the exact rules and says how Softnet ranks them. sand only checks that an entry is not empty and has no comma, so a mistyped rule shows up as a VM that does not boot.

`softnetBlockHost` is on whenever `softnet` is. It blocks every connection from the guest to the Mac except name lookups, and it blocks multicast. Without it, as on Tart's default network, a job can reach any service that listens on all of the Mac's addresses, such as a dev server, a database or file sharing. To let jobs use one service on the Mac, allow its port:

```yaml
softnetAllow: ["out proto tcp @host port 8080"]
```

`softnetBlockHost` needs Softnet 0.26.0 and Tart 2.30.0 or later. With an older version, the VM is expected to fail to boot rather than run without the block.

### Directory mounts

To share a folder on the Mac with a runner's VMs, list it under `vm.mounts`:

```yaml
runners:
  - name: runner-1
    vm:
      mounts:
        - host: ~/ci-data   # host directory
          name: data        # optional; defaults to the directory name
          mode: ro          # ro or rw; defaults to rw
```

In a macOS guest, the folder appears under `/Volumes/My Shared Files/<name>`. A mount without `mode` is read-write, so later jobs see the files that earlier jobs leave there, and `sand validate` warns about it. It also warns when a writable mount contains the runner cache in `vm.cache.host`, because a job could then replace the runner that later VMs use.

### Caching

Dependency caching with `actions/cache`, or with the `cache:` input of the setup actions, works on sand runners as it does anywhere else. Tools are different: every VM starts with an empty tool cache, so `setup-node`, `setup-python` and the like download their tool on every job. To avoid that, share a folder of tools read-only and copy it in before the runner starts:

```yaml
runners:
  - name: runner-1
    vm:
      mounts:
        - host: ~/.cache/sand/toolcache
          name: toolcache
          mode: ro
    preRun: |
      mkdir -p "$HOME/hostedtoolcache"
      cp -R "/Volumes/My Shared Files/toolcache/." "$HOME/hostedtoolcache/"
      echo "export RUNNER_TOOL_CACHE=$HOME/hostedtoolcache" >> ~/.bash_profile
```

`preRun` and `postRun` are shell commands that sand runs over SSH in each VM before and after the provisioner. A `rw` mount would save the copy, but then one job could change the tools that later jobs use.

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
