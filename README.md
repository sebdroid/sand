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

| Code | Meaning |
| --- | --- |
| 0 | Success. |
| 1 | The work failed, `validate` or `doctor` found an error, or `destroy` left a recorded on-demand runner in place. |
| 64 | The command line is wrong, including an `--only` name that is not in the config. |
| 78 | `run` or `destroy` cannot start: the config, the log file or a required tool is missing or invalid, or the config leaves nothing to serve. `run` also exits 78 when it cannot load a GitHub App key its routes use. A `run` with on-demand routes exits 78 when another `sand run` holds the state file or the file cannot be read. A restart fails the same way until the cause is fixed. |
| 128 + N | Stopped by signal N: 130 for SIGINT and 143 for SIGTERM. SIGHUP starts a reload instead. |

On SIGINT or SIGTERM, sand destroys its VMs and removes their GitHub registrations before it exits, and a job that is still running is lost. sand gives up on the cleanup after 45 seconds, and a second signal makes it exit at once. [How sand works](docs/how-sand-works.md#exit-codes-and-error-messages) covers the edge cases and error messages.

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

With `--watch-config`, sand checks the config file every 5 seconds and reloads when its content changes:

```sh
sand run --watch-config
```

SIGHUP makes sand reload once, even when the file has not changed, which is how it picks up a rotated GitHub App key or a newer sand installed at the same path. `pkill -HUP -x sand` sends it.

sand first checks the new config the way a start would, and if the check fails, it logs why and keeps serving the config it has. Unlike a start, a reload refuses a config with a key sand does not know, so while the running config has one, every reload is refused until you fix it.

When the check passes, sand takes no new jobs, lets running jobs finish and restarts itself in the same process, while queued jobs wait. The command line and environment stay as sand started with them, so changing those needs a full restart. [How sand works](docs/how-sand-works.md#reloading-the-config) covers the edge cases.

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

Keep the key readable only by you, as the Quick start does with `chmod 600`, because `sand validate` warns when other users can access it. You can give the numeric App ID as `appId` instead.

When registering the App, the **minimum required permissions** are each of these that applies to your config:

- Repository permission `Actions`: read-only, to be able to read the queue of waiting jobs. Every route that boots VMs on demand needs it, and a runner type boots its VMs on demand unless an override keeps them warm.
- Organization permission `Self-hosted runners`: read and write, to be able to register a runner for each VM in an organization listed under `organizations`, remove the runner when the VM goes, and look up its runner group. A `runners` entry that names an `organization` and no `repository` needs it too. It covers the whole organization, whatever repositories the App is installed on.
- Repository permission `Administration`: read and write, to be able to do the same for a repository listed under `repositories` (or named by `repository` in a `runners` entry).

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

A route boots its VMs on demand when it keeps none warm, or when it allows more VMs than it keeps warm. sand reads each server's queue every `pollInterval` and boots a VM for each queued job whose labels all belong to the route, while the route has room. GitHub picks the runner for each job, so a VM may run a different matching job from the one it was booted for.

| Setting | Description | Default |
| --- | --- | --- |
| `warm` | VMs a route keeps booted and registered. | `0` for a runner type, `1` for a `runners` entry |
| `maxRunners` | The most VMs at once, warm ones included. An on-demand Linux type needs one. | No cap on a type or server. On an `overrides` line, the line's `warm` when it sets one, otherwise no cap. `1` on a `runners` entry |
| `idleTimeout` | How long an on-demand VM waits for a job before sand removes it. | `5m` |
| `pollInterval` | The shortest time between two reads of a server's queue. | `30s` |

sand records its on-demand VMs in `~/.local/state/sand/on-demand.json`, so a second `sand run` with on-demand routes on the same Mac exits 78. A job still running when sand stops is lost. [How sand works](docs/how-sand-works.md#on-demand-runners) covers the cleanup after a stop.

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
        verify: auto            # default auto; auto, required or off (see SSH host keys and logins)
        agentTimeout: 2m        # default 2m; how long to wait for the Tart guest agent and for each setup script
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

### SSH host keys and logins

sand reaches every VM over SSH. Every clone of a Cirrus Labs image starts with the same SSH host keys, made once when the image was built, and accepts the same password: the Linux templates turn off cloud-init's data sources, so nothing makes new keys for each clone ([99_cirruslabs.cfg](https://github.com/cirruslabs/linux-image-templates/blob/main/99_cirruslabs.cfg)), and they give the `admin` user the password `admin` ([user-data](https://github.com/cirruslabs/linux-image-templates/blob/main/cloud-init/user-data.distro-with-admin-group)). So checking the host key a VM presents would prove nothing, and anything that could answer on a VM's address could read what sand sends it, or log into it. `vm.ssh.verify` makes each VM prove who it is and gives it a login of its own, through the [Tart guest agent](https://github.com/openai/tart-guest-agent) instead of the network.

With `verify: auto`, the default, sand does this before it opens any SSH connection to a new VM, warm or on demand:

1. It waits up to `vm.ssh.agentTimeout` (default `2m`, written like the other intervals or as a number of seconds) for the guest agent, by running `tart exec <vm> true` until it succeeds. [`tart exec`](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Exec.swift) runs a command in the guest through the agent and needs the agent in the image.
2. It runs a fixed script through `tart exec` that uses `sudo -n` to make a new ed25519 host key under another name, move it over the image's ed25519 key, remove the image's other keys, restart sshd on Linux and print the new public key. The move is a single rename, so the guest has a host key at every moment. sand writes that key into a known-hosts file that belongs to this VM alone and connects with `StrictHostKeyChecking=yes`. The file names the key under `HostKeyAlias=sand-<vm>`, so the pin still holds when the health check finds the VM at a new address, and sand also passes `HostKeyAlgorithms=ssh-ed25519`, `GlobalKnownHostsFile=/dev/null`, `UpdateHostKeys=no` and `CheckHostIP=no` ([ssh_config(5)](https://man.openbsd.org/ssh_config.5)).
3. It makes an ed25519 key pair for the VM on the Mac and runs a second fixed script through `tart exec -i`. The public key goes to that script on standard input and never on its command line, because the agent logs the command line of everything it runs ([exec.go](https://github.com/openai/tart-guest-agent/blob/main/internal/rpc/exec.go)). The script adds the key to the `authorized_keys` of `vm.ssh.user`, reads it back and checks with `sshd -T` that sshd accepts keys from that file, so the key login works before anything turns password login off. It then writes `/etc/ssh/sshd_config.d/00-sand.conf` with `PasswordAuthentication no` and `KbdInteractiveAuthentication no`, first under another name and then moved into place. sshd uses the first value it reads for each setting and reads the files an `Include` names in lexical order ([sshd_config(5)](https://man.openbsd.org/sshd_config.5)), so this file comes before an image's own files, such as the `50-cloud-init.conf` that cloud-init writes ([99_cirruslabs.cfg](https://github.com/cirruslabs/linux-image-templates/blob/main/99_cirruslabs.cfg)). The script then asks `sshd -T -C user=<vm.ssh.user>,host=sand,addr=192.0.2.1` for the settings sshd applies to that user, with any `Match` block for the user taken into account ([sshd(8)](https://man.openbsd.org/sshd.8)), and fails when password login is still on. On Linux it restarts sshd only after that check, as its last step. A `Match` block for an address or a host name is checked only against that placeholder address, which comes from the range kept for documentation ([RFC 5737](https://www.rfc-editor.org/rfc/rfc5737)), and not against the address sand really connects from. When the drop-in cannot be written or sshd does not apply it, the script takes it out again, and on Linux restarts sshd, so the fallback below finds password login as the image left it.
4. From then on, every `ssh` and `scp` to that VM, including `preRun`, `postRun`, the health check, the copy of the runner and the runner itself, logs in with the VM's own key and nothing else: `IdentityFile`, `IdentitiesOnly=yes`, `IdentityAgent=none`, `PreferredAuthentications=publickey`, `PasswordAuthentication=no` and `BatchMode=yes`, and no password is passed to ssh at all.

Each of the two scripts also has to finish within `vm.ssh.agentTimeout`. If the agent does not answer in time, the Tart on the Mac has no `tart exec`, the agent's user cannot run `sudo` without a password, or one of the scripts fails and says so with its own exit code, sand logs one warning for that VM that says which step was skipped and why, names the image when the agent did not answer, and runs the VM exactly as before: password login with `vm.ssh.password` and no host key check. A script that does not finish within `vm.ssh.agentTimeout`, whose `tart exec` ends without the script's own exit code, whose sshd did not restart, or whose login key step exits without saying it finished, may have left the guest half changed and already refusing the password, so sand removes that VM under `auto` too, with one error line that says the guest's setup did not finish, and boots the next one after the usual backoff. A VM whose host key does not match the pin is never retried. sand logs it as an error, removes the VM and boots the next one after the usual backoff.

With `verify: required`, sand does the same, but a VM that cannot be verified is removed with one error line instead of falling back, and the next boot waits for the restart backoff of a warm runner or the backoff of its runner type. Since nothing then logs in with a password, `vm.ssh.password` may be empty. With `verify: off`, sand never runs `tart exec` and runs the same commands it always has. The default lives in one place, `Config.SSH.defaultVerify` in `Sources/sand/Config.swift`. With `auto` or `required`, `vm.ssh.user` has to be a plain user name (letters, digits, `.`, `_` and `-`, starting with a letter or `_`), because sand passes it to the guest.

sand keeps each VM's known-hosts file and key pair in `~/.local/state/sand/ssh/<pid>-<start time>/<vm>`, in folders only your user can open, next to the state file of [on-demand runners](#on-demand-runners). A VM name with characters other than letters, digits, `.`, `_` and `-` has them replaced and a short hash of the name added, so two runners never share a folder. The private key never leaves the Mac. A VM's folder is removed when the VM is destroyed, and when sand starts it removes its own folder and those of sand processes that are no longer running, so the files of a sand that was killed go at the next start. The start time in the folder name tells a killed sand apart from a later process that was given the same pid. `sand doctor` reads `tart --version` when an entry uses `auto` or `required`, because `tart exec` came in Tart 2.27.0 ([release](https://github.com/openai/tart/releases/tag/2.27.0)) and only 2.27.3 stopped ending every call after one second ([release](https://github.com/openai/tart/releases/tag/2.27.3)). An older Tart is a warning for `auto` and an error for `required`.

What an image has to provide for this:

- The Tart guest agent serving `tart exec` when the VM boots. The Cirrus Labs Linux images run it as a systemd service with `--run-rpc` as `admin` ([tart-guest-agent.service](https://github.com/openai/tart-guest-agent/blob/main/packaging/tart-guest-agent.service), [playbook.yml](https://github.com/cirruslabs/linux-image-templates/blob/main/playbook.yml)). The macOS base images run it as a global launch agent with `--run-agent` ([tart-guest-agent.plist](https://github.com/cirruslabs/macos-image-templates/blob/main/data/tart-guest-agent.plist), [base.pkr.hcl](https://github.com/cirruslabs/macos-image-templates/blob/main/templates/base.pkr.hcl)), which launchd starts only in a user's session ([Creating Launch Daemons and Agents](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)), so a macOS image also needs automatic login, which the templates set up ([vanilla-tahoe.pkr.hcl](https://github.com/cirruslabs/macos-image-templates/blob/main/templates/vanilla-tahoe.pkr.hcl)). The vanilla macOS images install no agent, so `auto` falls back for them.
- An agent user with passwordless `sudo` that is also `vm.ssh.user`. The Linux templates give `admin` `NOPASSWD:ALL` ([user-data](https://github.com/cirruslabs/linux-image-templates/blob/main/cloud-init/user-data.distro-with-admin-group)) and the macOS templates write the same rule ([vanilla-tahoe.pkr.hcl](https://github.com/cirruslabs/macos-image-templates/blob/main/templates/vanilla-tahoe.pkr.hcl)).
- `ssh-keygen`, and an sshd that reads `/etc/ssh/sshd_config.d/*.conf` before its own settings.
- For a custom image, `PasswordAuthentication no` baked in is worth it: with `verify: required` there is then no moment at all when the VM accepts a password.

What changes for an existing user: when the agent answers, which it does on the Cirrus Labs Linux images and macOS base images, every VM gets a fresh host key and has password login turned off inside it, so a job that logs into its own VM with the image's password, or reads the image's host key, no longer can. Images without the agent behave as before, with one warning per VM, but each of their VMs now starts up to `agentTimeout` later, because sand waits that long for an agent that never answers. For such an image, set `verify: off`.

What this does not close:

- Between the moment a VM boots and the moment the setup turns password login off, the VM accepts the image's password from anything that can reach it. On the Cirrus Labs images that password belongs to a user with passwordless `sudo` ([user-data](https://github.com/cirruslabs/linux-image-templates/blob/main/cloud-init/user-data.distro-with-admin-group), [vanilla-tahoe.pkr.hcl](https://github.com/cirruslabs/macos-image-templates/blob/main/templates/vanilla-tahoe.pkr.hcl)), so a neighbour fast enough to log in during that window has root in that VM for its whole life. The setup does not remove such a login: the login key is added to `authorized_keys` next to any key already there, and root can also change `sudoers`, sshd or the agent, so sand would then pin a VM that someone else controls. Only an image built with password login off closes the window.
- Anything that answers on a verified VM's address with another host key makes sand remove that VM, as described above. That stops a VM from being used, but nothing is sent to the impostor.
- On Tart's default network, whether one VM can reach another's SSH port depends on the Mac and is not something sand controls. [Softnet](https://github.com/openai/softnet) keeps a VM away from other VMs and from private addresses, so it shrinks that window and the fallback of an image without the agent. It blocks traffic but does not prove which machine answers, so it complements host key pinning rather than replacing it.
- With Softnet, sand asks the guest agent inside the VM for its address, also when the health check looks it up again (see [VM run options](#vm-run-options)), and a job with `sudo` controls that VM. With a pinned host key that can only end its own VM. With `verify: off`, or after an `auto` fallback, sand sends `vm.ssh.password` to whatever address the guest names, as it did before `vm.ssh.verify` existed.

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

Because each VM is thrown away after its job, `rootDiskOpts: caching=cached,sync=none` trades crash consistency for much faster disk writes.

`softnet: true` boots the VM on [Softnet](https://github.com/openai/softnet), which keeps it away from other VMs and from private addresses. Softnet needs macOS 26 on the Mac and the `softnet` binary with the SUID bit set, or passwordless `sudo`. The image needs the [Tart guest agent](https://github.com/openai/tart-guest-agent), which sand asks for the VM's address.

Anything a job needs on a private address, such as a GitHub Enterprise Server, needs a `softnetAllow` entry such as `10.20.0.0/16`. The guide _Keeping jobs away from the Mac_ lists the rules. sand does not check their syntax, so a mistyped rule shows up as a VM that does not boot.

`softnetBlockHost`, which is on whenever `softnet` is, blocks multicast and every connection from the guest to the Mac except name lookups. With it set to `false`, as on Tart's default network, a job can reach any service that listens on all of the Mac's addresses. To let jobs use one service on the Mac, allow its port on `@host`, which is the Mac as the VM sees it:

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
