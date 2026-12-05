# sand

Self-hosted macOS CI Runners powered by Tart - Apple's Virtualization framework.

## Requirements

- macOS 15+ running on Apple Silicon machines.
- Tart installed and available in PATH
- sand uses tart. it helps understanding tart before using sand (https://tart.run/quick-start/)

## Caveats

macOS DHCP leases last 24 hours by default, causing IP exhaustion if you run more than ~253 VMs per day. To reduce lease time to 10 minutes:

```
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 600
```

This uses `-dict-add` and not `-dict`, as the EC2 Mac setup script does, because `-dict` replaces the whole `bootpd` dictionary and drops any other keys in it, while `-dict-add` only adds or changes this one ([defaults(1)](https://keith.github.io/xcode-man-pages/defaults.1.html)).

## Install

Download the binary from the [latest release](https://github.com/sebdroid/sand/releases/latest):

```
curl -fsSLO https://github.com/sebdroid/sand/releases/latest/download/sand-macos-arm64.tar.gz
curl -fsSLO https://github.com/sebdroid/sand/releases/latest/download/sand-macos-arm64.tar.gz.sha256
shasum -a 256 -c sand-macos-arm64.tar.gz.sha256
tar -xzf sand-macos-arm64.tar.gz
sudo install -m 755 sand /usr/local/bin/sand
```

sand needs `tart` in your `PATH`:

```
brew trust openai/tools
brew install openai/tools/tart
```

## Usage

```
sand run --config config.yml
sand run --watch-config --config config.yml
sand destroy --config config.yml
sand run --dry-run --config config.yml
sand validate --config config.yml
sand doctor --config config.yml
sand doctor --jobs --config config.yml
```

Without `--config`, every command uses `./sand.yml` when that file exists, and otherwise `config.yml` in sand's config folder. That folder is `$XDG_CONFIG_HOME/sand` when `XDG_CONFIG_HOME` is set to an absolute path, and `$HOME/.config/sand` otherwise, as the [XDG Base Directory Specification](https://specifications.freedesktop.org/basedir-spec/latest/) describes. When sand found the file this way, `run` and `destroy` log its full path, `validate` names it in its first line and `doctor` lists it with its checks. If neither file exists, the error names both places. A path given with `--config` is used as it is, and sand never looks elsewhere when that file is missing. A [reload](#reloading-the-config) keeps the file sand started with.

sand keeps its other files in the same kind of folders. The GitHub App key that the setup scripts install goes in `~/.config/sand` next to the config, the record of on-demand runners and the files a reload hands over go in `~/.local/state/sand`, and the runner downloads go in `~/.cache/sand` unless `vm.cache.host` says otherwise. Only the config folder follows `XDG_CONFIG_HOME`. Logs go to the macOS log, and to a file only when you ask for one, as [Logs](#logs) describes.

Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | success, including a `run` that [drained to a stop](#draining-to-a-stop), whether SIGUSR1 or SIGINT started the drain, and a `run` that serves and is stopped by SIGTERM or SIGINT while no job was running, as long as the stop finished |
| 1 | work failed, a drain to a stop whose VMs did not stop within 45 seconds, or `validate` or `doctor` found an error. `destroy` also exits 1 when a recorded on-demand runner stays, for example because another `sand run` holds the state file |
| 64 | bad command line, including an `--only` name that `run` cannot find in the config (`validate` reports it as an error) |
| 78 | `run` or `destroy` cannot start: the config, the log file or a required tool is missing or invalid (without `--config`, the config is missing when neither default file exists), the config leaves nothing to serve, or `run` cannot load a GitHub App key. A `run` with on-demand routes also exits 78 when another `sand run` holds the state file or the file cannot be read. A restart fails the same way until that is fixed |
| 128 + N | stopped by signal N (130 for SIGINT, 131 for SIGQUIT, 143 for SIGTERM) while a job was running, even when its runner reported it, while sand was still starting, or before the stop finished. SIGQUIT always exits 131. SIGHUP does not stop `sand run`: it starts a [reload](#reloading-the-config), which never changes the exit code. Nor does SIGUSR1, which starts a [drain to a stop](#draining-to-a-stop) |

When a command fails, sand prints an `Error:` line for each problem, naming the file or key at fault. The exceptions are `doctor`, which lists every problem it finds, and `validate` once it has loaded the config. Only a bad command line also prints the usage text.

On SIGTERM, or a second SIGINT, sand first tells each runner that is running a job to stop and waits up to 25 seconds for it to report the job, then stops its runners, destroys their VMs and removes their GitHub registrations before it exits: 0 when no job was running, otherwise 143 or 130. It gives up on cleanup after 45 seconds, and one more signal during that stop exits at once. The first SIGINT, which Ctrl-C sends, drains to a stop instead once sand serves, and SIGQUIT, which Ctrl-\ sends, exits 131 at once without cleaning up. [Draining to a stop](#draining-to-a-stop) compares these with the other ways to end or change a running sand.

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

The log says when sand sees a change and what it changes, how many jobs it still waits for (at most once a minute), and when it restarts or calls the reload off. While it waits, queued jobs wait too, so a reload during a long job holds back capacity until that job ends. SIGTERM still stops sand at once, and SIGINT turns the reload into a [drain to a stop](#draining-to-a-stop). A reload keeps the command line and environment sand was started with, so changing those needs a restart. The one difference is that sand adds `--config` with the full path of a config it found without one, so the restarted sand runs the same file.

## Draining to a stop

SIGUSR1 asks `sand run` to drain to a stop, so that a host can be taken out of service, upgraded or rebooted without failing anyone's job, and so does the first Ctrl-C (SIGINT). These are the five ways to end or change a running sand, and what each does to a job that is running:

| Way | How | A running job |
| --- | --- | --- |
| Stop now | SIGTERM, or a second SIGINT | fails at once with the runner's shutdown message, as below. sand then stops its VMs and removes their runners within 45 seconds and exits 143 or 130, or 0 when no job was running |
| Quit | SIGQUIT (Ctrl-\\) | goes on in its VM, as after a kill. sand exits 131 at once without cleaning up, and its last line names the VMs it leaves running |
| Kill | SIGKILL | goes on in its VM, which is a process of its own. The next start waits for the job, a warm runner's as an on-demand runner's, before it removes the runner and the VM |
| Reload | SIGHUP, or a changed config with `--watch-config` | finishes first, and then sand restarts itself on the config file, as [Reloading the config](#reloading-the-config) describes |
| Drain to a stop | SIGUSR1, or the first SIGINT (Ctrl-C) | finishes first, and then sand stops its VMs and stops |

A stop now tells the runner of every VM that is running a job to stop, all at the same moment, by sending Runner.Listener SIGINT over ssh (`pkill -INT -x Runner.Listener`). The runner then cancels the step that runs, skips the steps after it, writes `The runner has received a shutdown signal` into the job's log and reports the job as failed. sand waits up to 25 seconds for that before it stops the VMs, and then gives each of those VMs at most 10 seconds to shut down, so that the whole stop still fits in 45 seconds. The message is the runner's own, so sand cannot choose its words. A job the runner has not reported by then, a job in a guest without `pkill`, a job of a `script` provisioner, which sand does not tell, and a job that a warm runner took in the instant before the stop, before it logged `Running job`, are lost as before, and GitHub fails them about ten minutes later. sand counts a running `script` provisioner command as a running job when it picks its exit code. One more signal during the wait exits at once and leaves the VMs running, and the runners that were told go on reporting their jobs in them.

The drain is the reload's own. sand takes no new jobs, so queued jobs stay in GitHub's queue, it removes idle runners from GitHub with the same rule it uses to stop on-demand runners, it removes a VM that is already booting before its `preRun`, its runner install or its registration starts, and it lets running jobs finish. If GitHub has not confirmed an idle runner's removal after 5 minutes, sand stops waiting for it. Once nothing runs, sand stops its VMs as a shutdown would.

While sand drains to a stop, it does not reload. A SIGHUP is logged and ignored, and with `--watch-config` a change to the config file is logged once and not applied, so the next start reads it. A SIGUSR1 or SIGINT that comes during a reload takes over that reload's drain, and the reload is dropped. SIGTERM still stops sand at once, and so does a second SIGINT, which fails the running jobs. After a kill or SIGQUIT, the next start cleans up as the table says.

Every line about the drain starts with `drain to stop`: `drain to stop: started by SIGUSR1` when it starts (or `started by SIGINT`, which adds that a second Ctrl-C stops now and fails the running jobs, or `started by the request an earlier sand left`, as below), `drain to stop waiting for N running jobs` at most once a minute, and `drain to stop: done; the VMs are stopped` at the end. When something stays that can still hold a job, the last line names it instead: a VM that still runs, such as a warm VM that a reload's restart left to this sand, or a runner the state file still records, such as one whose GitHub App the config no longer names. If the VMs do not stop within 45 seconds, sand logs `drain to stop: incomplete` instead.

From a terminal, sand then exits 0, whether SIGUSR1 or SIGINT started the drain, or 1 when its VMs did not stop within 45 seconds. Without a terminal, for example under launchd, it does not exit. It holds no VM, runner or lock, logs once an hour that it waits, and stays until SIGINT or SIGTERM ends it, and then exits 0. This is because launchd starts a job whose `KeepAlive` is true again whenever it exits ([launchd.plist(5)](https://keith.github.io/xcode-man-pages/launchd.plist.5.html)), so a sand that exited would serve again.

sand also keeps the request in `~/.local/state/sand/drain-to-stop` from the moment SIGUSR1 or SIGINT comes. A sand that starts while that file is there drains to a stop at once and serves nothing, so a crash, a kill, a restart of the job or a reboot, during the drain or after it, cannot put the host back into service. A sand started by a reload keeps to the file as well. The exception is a sand started from a terminal, which was started by hand: it deletes the file and serves. A sand started from a terminal also deletes the file when it exits, whether its drain ended or a second Ctrl-C, a SIGTERM or a SIGQUIT ended it first. Under launchd, delete the file before you start sand again, or it stays stopped. To keep the job from starting at all, take it out with `launchctl bootout` and disable it with `launchctl disable`, which keeps a service from loading until it is enabled again, across reboots ([launchctl(1)](https://keith.github.io/xcode-man-pages/launchctl.1.html)). On the EC2 host, `sand-host-bootstrap.sh --phase stop` does all of this ([EC2 Mac](docs/ec2-mac.md#the-bootstrap-script)), and [the headless guide](docs/headless-mac.md#draining-to-a-stop) shows the same steps for a launchd daemon. For the launch agent on a Mac you are signed in to, see [Stop, restart and upgrade](docs/signed-in-mac.md#stop-restart-and-upgrade).

Only a sand whose `sand run --help` names SIGUSR1 knows the request. The default action of SIGUSR1 ends a process ([signal(3)](https://keith.github.io/xcode-man-pages/signal.3.html)), so an older sand ends at once without cleaning up, as with a kill. An older sand also stops at once on SIGINT, as on SIGTERM. A SIGUSR1 or SIGINT that comes in the last instant before a reload replaces the process can be lost. Such a SIGINT stops sand at once without keeping the request, so under launchd sand starts again and serves. If no `drain to stop` line follows a SIGUSR1, send it again.

## Local test suite

To run the local bash e2e tests (no CI):

```
./Tests/run
```

These tests spin up real VMs and require `tart`, `ssh`, `scp` and `python3` (and `swift` unless `SAND_BIN` is set) on your machine. See `Tests/README.md` for environment overrides (image, timeout, SSH creds, etc).

## Logs

sand logs to macOS default logging system using `os_log`. To see the log

```
log show --predicate "subsystem == \"sand\"" --last 1h --info --debug
log stream --predicate 'subsystem == "sand"' --debug --info --style compact --color always
```

You can also write logs to a file:

```
sand run --config config.yml --log-file /tmp/sand.log
```

You can set `SAND_LOG_FILE` instead of passing `--log-file`. To change the level (default `info`), pass `--log-level <trace|debug|info|notice|warning|error|critical>` or `-v`/`-vv`.

New log files are created with mode 0600. An existing log file keeps its mode.

Control characters in log messages are written as `\xNN` escapes, so output from a VM cannot act on a terminal that is following the log.

sand keeps only the last 1 MiB of stdout and of stderr from each command it runs in the VM. Longer output starts with a `[sand: dropped N bytes of earlier output]` line.

## Start up on boot

To start sand at boot on a Mac that nobody signs in to, run it as a launchd daemon as [docs/headless-mac.md](docs/headless-mac.md) describes. To start it whenever you sign in to your own Mac, without `sudo`, run it as a launch agent with the script in [docs/signed-in-mac.md](docs/signed-in-mac.md), which also lists how the two differ.

For EC2 Mac hosts, see [docs/ec2-mac.md](docs/ec2-mac.md).

## Configuration

Create `~/.config/sand/config.yml`, or keep the config anywhere and pass it with `--config`.

### VM source

`vm.source` selects the base VM that sand clones for each ephemeral runner.

OCI image pulled from a registry:

```
vm:
  source:
    type: oci
    image: ghcr.io/cirruslabs/macos-runner:tahoe
```

`refresh` sets when sand pulls the image again:

```
vm:
  source:
    type: oci
    image: ghcr.io/cirruslabs/macos-runner:tahoe
    refresh: 1d   # never, always, or an interval (default 1h): 30s, 15m, 2h, 1d, 1w, 1month
```

With `always`, sand pulls before it creates each VM, and some registries count every pull toward their rate limits. With an interval, it pulls when it creates the first VM after starting and again once the interval has passed. If a pull fails, sand keeps using the cached image and tries again later. Runners that share an image share one schedule, and the most frequent setting wins. `--dry-run` only pulls missing images.

Existing local Tart VM, referenced by name (as shown by `tart list`):

```
vm:
  source:
    type: local
    name: expo-runner
```

For `local` sources sand skips the registry pull and clones the named VM directly (`tart clone <name> <ephemeral>`), so the VM must already exist in `~/.tart/vms` (or `$TART_HOME/vms`).

`vm.guest` (`macos` or `linux`) sets the guest's operating system. Without it sand reads it from the `config.json` Tart keeps for a pulled image or a local VM. `sand validate` and `sand doctor` warn when more than two warm VMs are macOS guests, since a Mac runs at most two macOS VMs at a time. A `runners` entry whose guest sand cannot tell is not counted, but a runner type whose guest it cannot tell counts as macOS.

If more than two warm VMs boot macOS guests, `sand run` starts two of them and the others wait for a free slot instead of failing to boot. Warm `runners` entries come first in config order, then the warm VMs of runner types. A VM whose image still has to be pulled joins that line only once the pull is done, because only then can sand tell which guest it boots. Each one keeps its slot until it stops, so a waiting VM starts only after one of the first ones ends, for example after its `stopAfter` runs. A VM whose guest sand still cannot tell after the pull is treated as macOS. On-demand VMs share whatever slots the warm ones leave free.

### GitHub Actions setup

1) Create a GitHub App and grant `Self-hosted runners` permission set to `Read & Write` at the organization level. https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app
2) Install the app on the organization or the specific repository you want to run against.
3) Download the private key and set `clientId`, `organization`, `repository` (optional), `privateKeyPath` and `runnerName` in your config. Keep the key private with `chmod 600`; `sand validate` warns when group or other users have any access to it. To keep the key in a secrets manager or the Keychain instead of a file, use `privateKeyCommand` as described below.
   The client ID is on the App's settings page, and GitHub [recommends it over the App ID](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app) as the issuer of the token that sand signs to authenticate as the App. `appId` with the numeric App ID still works in its place. sand cannot tell that an App ID and a client ID belong to the same App, so entries that name one App both ways share no token and no rate-limit hold, and `sand validate` warns about it.
4) Optionally set `runnerGroup` to register organization-level runners into a runner group (requires omitting `repository`).
5) Optionally set `extraLabels` to add labels next to the default `sand` label.

What each permission and setting is for:

| What to set | Set it to | Why |
| --- | --- | --- |
| Organization permission `Self-hosted runners` | Read and write | Sand registers a runner for each VM, deletes it again at teardown, and looks up the runner group it belongs in. The permission covers the whole organization, whichever repositories the App is installed on. |
| Repository permission `Administration` | Read and write | The same, for a runner registered on one `repository` instead of the organization. It is not needed otherwise. |
| Repository permission `Actions` | Read-only | Sand reads the queue of waiting jobs. Only [on-demand runners](#on-demand-runners) and `sand doctor --jobs` need it. A runner that is kept warm does not. |
| Repositories the App is installed on | The repositories sand should serve | These are the queues sand can read, so they decide which jobs sand boots a VM for. They do not limit which jobs a runner may take. |
| Runner group (`runnerGroup`) | A group with access to the repositories that may use the runners | GitHub, not sand, hands jobs to runners: a runner is offered any waiting job whose labels match and whose repository its [runner group](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) allows. Without `runnerGroup` a runner joins the organization's default group, which every repository in the organization can use unless an owner has restricted it (public repositories are left out by default). |

So installing the App on one repository does not keep other repositories' jobs off the runners. The runner group does that. `sand doctor --jobs` prints the permissions an installation has next to the ones sand needs.

Each VM boot registers the runner as `<runnerName>-<5 hex chars>` so a VM killed mid-session never collides with the next boot's GitHub session. Sand deletes that registration from GitHub when it tears the VM down.

Each runner gets its own single-use just-in-time config from GitHub, so the VM never sees a registration token. Sand sets its labels to `self-hosted`, the OS, the architecture, `sand`, then `extraLabels`. Set `registration: token` to register with `config.sh` and a registration token instead.

#### Loading the key from a key store

If the App's private key lives in a secrets manager or the macOS Keychain rather than in a file, set `privateKeyCommand` instead of `privateKeyPath`, in a `runners` entry's `provisioner.config` or in a `github` entry of [runner types](#runner-types). Its value is a list with the program first and then each argument exactly as written. sand runs it without a shell when `sand run` starts, and again at a [reload](#reloading-the-config), and reads the key from what it prints:

```
privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, us-east-1, --secret-id, sand/github-app-private-key, --query, SecretString, --output, text]
```

[docs/key-stores.md](docs/key-stores.md) has the commands for AWS, the Keychain and 1Password, and says how sand runs the command.

#### GitHub Enterprise

Set `serverUrl` to register runners with GitHub Enterprise Server or GHE.com instead of github.com:

```
    provisioner:
      type: github
      config:
        serverUrl: https://github.example.com   # the instance's web URL, without a path
        appId: 12
        organization: platform
        privateKeyPath: ~/ghes-app.private-key.pem
        runnerName: mac-ghes
```

The GitHub App has to be registered on that instance. sand still gets the runner from github.com and api.github.com, so the host needs to reach both. If the instance uses a private CA, both the host's System keychain and the VM image need to trust it. [fixtures/sample_ghes_config.yml](fixtures/sample_ghes_config.yml) has a config with a github.com runner and an enterprise one.

Runners that use the same app can share its settings with a YAML anchor:

```
x-ghes: &ghes
  serverUrl: https://github.example.com
  appId: 12
  organization: platform
  privateKeyPath: ~/ghes-app.private-key.pem

runners:
  - name: mac-1
    provisioner:
      type: github
      config: {<<: *ghes, runnerName: mac-1}
  - name: mac-2
    provisioner:
      type: github
      config: {<<: *ghes, runnerName: mac-2}
```

### GitHub Actions runner provisioner
```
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
        appId: 123456
        organization: my-org
        repository: my-repo
        privateKeyPath: ~/my-app.private-key.pem
        runnerName: runner-1
        registration: jit   # or token
    healthCheck:
      command: "pgrep -fl /Users/admin/actions-runner/run.sh"
      interval: 30
      delay: 60
```

Sand downloads the Actions runner on the host, checks it against the SHA-256 digest GitHub publishes for the release, and copies the verified tarball into each VM over `scp`. The guest never gets write access to the cache, so a job cannot tamper with the runner used by later VMs (a runner may still update itself inside its own VM).

Verified tarballs are kept in `vm.cache.host` (default `~/.cache/sand/actions-runner`), with a `.sha256` file next to each and the three newest versions retained per platform. Sand checks for a new runner release once a day; if GitHub is unreachable it falls back to the newest verified tarball in the cache.

#### Sharing the unpacked runner

```
runners:
  - name: runner-1
    vm:
      guest: macos
      cache:
        host: ~/.cache/sand/actions-runner
        share: true
```

With `vm.cache.share: true`, sand unpacks each verified runner archive once on the host, next to the archive in `vm.cache.host`, and gives each VM the unpacked runner of its version and platform as one read-only shared folder instead of copying the archive in. In the guest, by default, sand copies the runner's top-level files and its `bin` folder to `~/actions-runner` on the guest's own disk and makes `externals` a link into the share. `bin` has to be a real copy, because the runner takes its root folder from where `bin` really is and writes its log folder, its `run-helper.sh` and its registration there ([HostContext.cs](https://github.com/actions/runner/blob/main/src/Runner.Common/HostContext.cs)). Testing showed this: with `bin` as a link into the share, the runner did not start because it could not write its log folder on the share. Registration, `run.sh` and the health check stay as they are. The key is off by default, and with it off sand runs exactly the commands it ran before.

What it saves was measured in testing on one Mac with an Apple M2, macOS 26.7.3, Tart 2.42.0 and runner 2.338.2, with a script that built the same layout through `tart exec`. As a median of three rounds, putting the runner together from the share took 1.85 seconds in a macOS guest and 0.19 seconds in a Linux guest, against 14.0 and 2.5 seconds for unpacking the archive alone the way sand does without the key. On the same kind of host, a macOS runner had taken 76 seconds from boot to listening without the key, of which 24 seconds went to copying the archive in with `scp` and 21 seconds to `tar xzf`; the key replaces both. How long sand itself takes from boot to listening with the key on has not been measured yet. Unpacking an archive on the host took about 4 seconds there and happens once per version. Each unpacked runner took about 450 MB for macOS and 470 MB for Linux there, so with the three versions sand keeps of each platform that is about 1.4 GB per platform on top of the archives. An unpacked runner is removed together with its archive.

While three ways of putting the runner together are compared in testing, `vm.cache.shareLayout` picks one of them. It is provisional, it only means something with `share: true`, and `sand validate` refuses it otherwise. Which one stays has not been decided.
- `mixed`, the default, is the layout described above: the top-level files and `bin` copied, and `externals` a link into the share.
- `copy` copies the whole runner from the share to the guest's disk and links nothing, so a job no longer needs the share once the runner is put together. In a macOS guest it copies with `cp -pRX`, because a plain `cp -pR` failed there in testing on files under `externals` whose extended attributes it could not copy, and `-X` leaves extended attributes behind (`man cp` on macOS). In a Linux guest it copies with `cp -pR`, whose `-p` does not copy extended attributes ([GNU cp](https://www.gnu.org/software/coreutils/manual/html_node/cp-invocation.html)).
- `links` links as much as the runner allows. It copies the top-level files and builds a real `bin` folder, in which each program that has a `.dll` of the same name next to it (`Runner.Listener`, `Runner.Worker` and `Runner.PluginHost`) is copied together with that `.dll` and its `.deps.json` and `.runtimeconfig.json`, and every other file is a link into the share. `externals` is a link. Linking `bin` itself, the literal full link, is not offered because it cannot work on a read-only share: the runner's host program resolves links to find its own folder, so the runner takes its root from the share and then cannot write its log folder there.

Each of them was measured in testing in the same rounds as above. Putting the runner together took 1.85 seconds in a macOS guest and 0.19 seconds in a Linux guest for `mixed`, and 1.7 and 0.29 seconds for `bin` built from file links as `links` does. Copying the whole tree took 4.0 seconds in a Linux guest and failed in a macOS guest with plain `cp -pR`, so how long `copy` takes there with `-X` has not been measured. Linking `bin` itself took 0.75 and 0.43 seconds, and the runner did not start. The log shows which layout ran: the host logs `runner <version> shared read-only with <vm> from <folder> (layout <layout>)` when it attaches the share, and the guest prints `Runner assembled from the share (layout <layout>)` once the runner is put together, followed on macOS by how long it waited for the share.

What the guest needs:
- A macOS guest mounts Tart's shared folders under `/Volumes/My Shared Files` by itself ([Tart quick start](https://tart.run/quick-start/)), and sand waits up to 30 seconds for the share to appear there. An image that does not mount it there, or a `preRun` that unmounts it to mount the folders somewhere else as the quick start shows, falls back as described below, and each such boot spends those 30 seconds waiting first.
- On a macOS guest the runner share and your `vm.mounts` folders are folders of one shared device, which the guest mounts once. A job might then hard link a runner file from the read-only share into a writable folder and write through the link. Testing has not shown whether the host refuses that, so a macOS VM with a writable `vm.mounts` folder gets no share: `sand validate` reports an error when it knows the guest is macOS, and otherwise sand copies the runner in for that VM with one warning. Read-only mounts are fine. A Linux guest is not affected, because its share has a mount tag and a mount of its own.
- A Linux guest mounts nothing by itself ([Tart quick start](https://tart.run/quick-start/)), so sand mounts the share at `/mnt/sand-actions-runner` with `sudo -n mount -t virtiofs -o ro sand-actions-runner /mnt/sand-actions-runner`. The guest needs virtiofs in its kernel and passwordless `sudo` for `vm.ssh.user`. The share has a mount tag of its own, so a `preRun` that mounts `com.apple.virtio-fs.automount` for your own mounts sees them exactly as before.
- sand attaches the share when it starts the VM, so it has to know the guest's platform before boot. Set `vm.guest`. Without it, sand reads the guest from Tart's copy of the image, which only works once the image is pulled, and `sand validate` and `sand doctor` warn when they cannot tell.

When anything gets in the way, sand copies and unpacks the runner for that VM as it does without the key, and logs one warning that starts with `vm.cache.share:`. That covers a guest whose platform cannot be told before boot or turns out to be another one, a host that cannot fetch or unpack the archive, a share the guest cannot read, a mount the guest refuses, and putting the runner together failing part way. A VM is never left without a runner because of the key. One case has no fallback: an unpacked runner is removed as soon as its archive drops out of the three kept versions, even if a VM started earlier still uses it, so a long-running VM that uses the `mixed` or `links` layout can lose its `externals` folder when three newer releases come out during its life. What the VM then sees has not been tested.

The guest still never gets write access to the cache. The share holds only the unpacked runner of one version and platform, and none of the archives, their `.sha256` files or anything else in `vm.cache.host`. Tart attaches it read-only by passing `ro` on to Apple's `VZSharedDirectory` ([Run.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Run.swift)), so the host refuses every write: in testing, writing to the share failed with "Operation not permitted" in both guests, even though the Linux mount itself reported `rw`. The copied files and the link live on the guest's own disk, which goes away with the VM. sand unpacks only an archive whose SHA-256 it has just checked, names the unpacked folder after that digest, and shares it only once it is complete. A writable `vm.mounts` folder that contains the cache, or sits inside it, would undo this, so `sand validate` refuses one while the key is on, and on a macOS guest the share is left off while any `vm.mounts` folder is writable, as described above.

Common pitfalls:
- `vm.cache.host` must be a directory (missing paths are created; file paths are rejected).
- `vm.cache` is ignored unless the provisioner type is `github`, and `vm.cache.share` is an error without it.
- `vm.cache.shareLayout` is an error unless `vm.cache.share` is `true`.
- `vm.cache.host` must not contain `:` while `vm.cache.share` is on, because `tart run --dir` reads `:` as a separator ([Run.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Run.swift)).
- While `vm.cache.share` is on, no `vm.mounts` entry may be named `sand-actions-runner`, in any case, because that is the runner share's name. Tart asks for unique names ([Tart quick start](https://tart.run/quick-start/)) but does not check them, and a later folder of the same name silently replaces an earlier one ([Run.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Run.swift)).
- `scp` must be available on the host.

### Runner types

When one Mac serves several images for more than one GitHub server, a `runners` entry for every pair repeats the same image and App settings again and again. You can instead define each kind of VM once under `runnerTypes` and each server once under `github`, and sand works out the runners from there:

```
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
  - appId: 111111
    privateKeyPath: ~/.config/sand/dotcom.pem
    organizations: [my-org]
    repositories: [someone/tool]
    offers: [macos-27, macos-26, ubuntu]
  - name: work
    serverUrl: https://example.ghe.com
    appId: 42
    privateKeyPath: ~/.config/sand/work.pem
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

Each `github` entry names its App's key with `privateKeyPath`, or with `privateKeyCommand` to load it from a [key store](#loading-the-key-from-a-key-store). Each type takes whatever it leaves out from `defaults`. [Sizing runners and hosts](docs/sizing.md) shows what a macOS and a Linux runner took from a Mac in testing at several `hardware` sizes, the smallest sizes Tart accepts, and how to work out `maxRunners` for a host. A server offers every type unless `offers` lists some, so the github.com entry here offers three types, and `work` offers all four. An `overrides` line changes one type on one server and never takes a type away: on `work`, macos-27 registers in its own runner group with an extra label and runs one VM at most, and macos-15 keeps one VM warm for `ios`. The App has to be installed on every organization under `organizations`. Sand will watch the repositories of those organizations for queued jobs and register each VM in the organization of the job it was booted for, so one type serves all of them. A repository under `repositories`, such as `someone/tool`, gets a repository runner instead.

Every runner of a type carries the labels `self-hosted`, the OS, `ARM64`, `sand` and the type name, followed by any `extraLabels`. `sand validate` prints each type on each server with its targets, labels, warm VMs and caps. To limit a Mac to some types and `runners` entries, pass `--only <name>` once for each. A `runners` entry can also move to on demand with `warm: 0`, or keep one VM warm and allow more with `maxRunners`.

A warm VM of a type runs the same loop as a warm `runners` entry. It is named `<type>-warm<n>`, numbered from 1 for each type across the whole file, so `--only` never renumbers it, and its runner registers as `<type>-<5 hex chars>` with exactly the labels of its route. `sand destroy` removes these VMs along with those of the `runners` entries, and `sand validate` refuses another name that could clash with these VM names. [fixtures/sample_runner_types_full_config.yml](fixtures/sample_runner_types_full_config.yml) sets every key and says what each one does. Because `defaults`, `runnerTypes`, `github` and `pollInterval` are now sections of their own, a YAML anchor kept under one of those names has to move under a key that starts with `x-`.

### On-demand runners

If a route has no warm VMs, or allows more VMs than it keeps warm, sand boots its VMs only when GitHub has a queued job for them. It reads each server's queue at most every `pollInterval`, gives each queued job to the one route whose labels hold all of the job's labels, and lets idle or booting sand runners take the oldest jobs first. A job that is left over gets a VM if its route has room under every cap that applies and a macOS slot is free. When several routes wait for one slot, the route whose oldest job has waited longest gets it. Just before it boots, sand reads the job again and boots only if it is still queued. Every boot, stop and waiting job is logged with its reason.

An on-demand VM boots only once its image is on the Mac, and an image that is already there can be used as soon as sand starts. Sand downloads the missing images one at a time, starting with the one a waiting job needs, so that job does not wait for images that no job has asked for yet.

Each on-demand VM is named `<type>-od<n>`, or `<name>-od<n>` for a `runners` entry, and registers a [just-in-time runner](https://docs.github.com/en/rest/actions/self-hosted-runners) at the scope of the job it was booted for, so it runs one job and goes. GitHub, not sand, picks which runner takes a job, so a VM may run another matching job than the one it was booted for. A VM that takes no job is removed after its `idleTimeout`, or after one minute when another route waits for the slot it holds. When sand removes a runner it deletes the registration first and stops the VM only once GitHub agrees. If GitHub answers that the runner is running a job, the VM keeps running until the job ends.

Some queued jobs cannot start yet, for example the held legs of a matrix with `max-parallel`. A VM booted for such a job is removed idle, and each such boot delays the next boot for the same labels on that route by one minute, doubling up to ten, until a runner of that route finishes a job. A type whose VMs fail to boot, or whose registration fails at a scope, backs off from 10 seconds, doubling up to five minutes, while the slot goes to the next route.

Sand records every on-demand VM in `~/.local/state/sand/on-demand.json` before it creates it, and only one `sand run` with on-demand routes can use that file at a time, so a second one on the same Mac refuses to start and exits 78. A config with only warm `runners` entries never takes this lock unless the file exists, and then only to clean up what an earlier run left. At start, sand removes the registration and then the VM of every recorded runner, while the warm runners start at once. A recorded VM whose runner may still be running a job is kept, and it holds its slot until GitHub lets sand delete the registration. `sand destroy` does the same for every record, then exits 1 if a record stays or another `sand run` holds the file. If the file cannot be read, a `sand run` with on-demand routes refuses to start, says how to recover and exits 78.

On shutdown, sand tells the runner of every on-demand VM that is running a job to stop, deletes the registration of every idle runner, and then stops every VM. As with warm runners, a job the runner reports within 25 seconds fails at once with the runner's message, and sand then tries once to delete that runner. Otherwise the job is lost, and the runner that was running it does not disappear from GitHub at once: GitHub refuses to delete a runner while it believes the runner has a job, so that runner stays listed as offline and busy until GitHub fails the job. In a test on GitHub Enterprise Cloud that took about ten minutes. sand keeps the runner in its record, asks again after its next start until GitHub agrees, and logs `deleted runner` when it has; in that test it was 18 seconds after GitHub failed the job. `sand destroy` removes such a runner the same way.

Sand also records each warm runner in `~/.local/state/sand/warm/` before it registers it. If sand is killed or crashes while a warm runner is running a job, the next start waits for that job instead of replacing the VM at once: it asks GitHub to delete the runner every 30 seconds and boots the new VM once the runner is gone or the old VM has stopped. A leftover VM never takes another job. An idle leftover runner is deleted before its VM stops, but, as with the on-demand cleanup, a job GitHub hands it just before that delete is lost. A drain to stop waits for that job as for any other, with no time limit, until GitHub lets sand delete the runner or the VM stops, a reload leaves such a VM to the restarted sand, and a stop now stops it like any other and exits as for a job it cut off, since sand cannot tell that runner to stop. Each VM name's records belong to the `sand run` that uses the name, so two warm-only `sand run` processes on one Mac still work if their VM names differ. Records of a name that the config no longer uses are settled the same way by the next `sand run` whose config names their App, beside its own runners. `sand destroy` keeps a warm VM whose runner is busy and exits 1.

While sand keeps a VM, warm or on demand, because GitHub calls its runner busy or cannot be reached, it logs how long it has waited every 10 minutes, and from 6 hours on, GitHub's default job timeout, it also warns once an hour and names `tart delete <vm>`.

### Checking the job queue

If you want to see what sand reads from GitHub to boot runners on demand, run `sand doctor --jobs --config config.yml`. Once the config passes its checks, sand reads the queue once for every server and App that a `github` entry or a `runners` entry with a GitHub provisioner names, the way the scheduler will. A `runners` entry reads with the `github` entry of the same server and App when there is one. For each App installation it prints whether it is reachable, the permissions it was granted next to the ones sand needs, how many repositories it watches, the runner groups the routes use, and every queued job with the route it would get or the reason it gets none.

It also estimates how long one round through all the watched repositories takes at the server's `pollInterval`, and warns when that is longer than five minutes, because a queued job can wait that long before sand sees it. Narrowing the App's repository selection shortens the round.

The check fails when a server cannot be reached, the App is not installed on a target, an installation is suspended or lacks a permission, GitHub asks sand to wait, a watched repository cannot be read, or a route names a runner group that does not exist. A job that matches no route is not a failure, since jobs for GitHub-hosted runners and other self-hosted runners wait in the same queue. Every installation needs Actions read, organizations need Self-hosted runners write, and repositories with a repository runner need Administration write, as [permissions required for GitHub Apps](https://docs.github.com/en/rest/authentication/permissions-required-for-github-apps) lists for the endpoints sand uses.

The check changes nothing on GitHub. Apart from the installation token that every sand run requests, it only sends GET requests to the [workflow runs](https://docs.github.com/en/rest/actions/workflow-runs), [workflow jobs](https://docs.github.com/en/rest/actions/workflow-jobs) and [runner groups](https://docs.github.com/en/rest/actions/self-hosted-runner-groups) endpoints.

When a `sand run` has left a state file on this Mac, the check also prints its recorded on-demand runners, boot delays and backoffs, and adds to a job's line what holds its boot back. Delays and backoffs only matter while that `sand run` is running, so when it has stopped the check says so and leaves them out.

### Custom provisioner script

```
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

If `healthCheck` is omitted, sand runs `echo healthcheck` every 30s after a 60s delay. The check fails when the command fails, when it cannot reach the VM three times in a row, or when `tart list` shows the VM stopped or missing, and sand then replaces the VM. If the VM still runs and its runner was running a job, sand first asks GitHub to delete the runner, and keeps the VM and the job while GitHub says the runner is busy or cannot be reached.

### Stopping after a number of runs

Set `stopAfter: N` on a runner to stop it after `N` runs instead of starting a fresh VM forever. If a run ends early because the VM gets no IP, SSH never becomes ready, or a health check or stage fails, sand exits with code 1 instead of counting it as a run. When the config also has on-demand routes, `sand run` keeps serving them after every `stopAfter` entry has finished, and a run that ends early stops every other runner as a shutdown would before sand exits with code 1.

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

`vm.run` controls how each VM is booted via `tart run`:

```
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

```
softnetBlock: ["out @host", "out proto tcp @host port 1:65535", "out proto udp @host port 1:65535", "out 224.0.0.0/4"]
softnetAllow: ["out proto udp @host port 53", "out proto tcp @host port 53"]
```

They block every connection the guest starts toward the Mac except name lookups on port 53, and they also block multicast, which Softnet would otherwise let through. sand still reaches the guest over SSH, because Softnet tracks a connection the Mac starts and lets the guest's replies through ([host.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/host.rs)). The internet stays open, and the local network stays closed, as it is on Softnet without the key. To let jobs use one service on the Mac, allow its port, such as `out proto tcp @host port 8080`, which outranks the built-in block because its port range is narrower. A TCP or UDP allow on `@host` without a port opens nothing, and `sand validate` warns about it. `out proto icmp @host` does open ping to the Mac, because the port blocks do not apply to ICMP and a rule with a protocol outranks the plain `out @host` block. A broad allow such as `out proto tcp port 443` does not open the Mac either, because the block names the gateway's own address and so has the longer prefix. The line sand logs for each Softnet VM shows the lists as it passes them.

In testing, these exact rules were written into the config by hand and run with Linux and macOS guests. sand reached the guests over SSH and the runners ran their jobs, among them one on each guest that did nothing for seven minutes. Name lookups worked, `github.com`, `ghcr.io`, `1.1.1.1` and `1.0.0.1` answered on port 443, and the test listener on the Mac gave no answer, while jobs on Tart's default network reached it. A broad allow for the listener's port did not open it, and an allow for that port on `@host` did. [Keeping jobs away from the Mac](docs/guest-host-isolation.md) has the details. What follows is read from Softnet's source.

A rule with a direction switches Softnet to a stateful mode for the whole VM. In that mode a rule without a direction applies to incoming traffic as well ([rules.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs)), and a packet that one of your allow rules lets through only passes when Softnet can track its flow ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)). Its table holds at most 32,768 flows ([flows/mod.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/mod.rs)), and an idle TCP flow expires after 5 minutes ([tcp.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs)). So that your entries keep their meaning, sand rewrites them when none of them has a direction: each one gets `out` in front, which is the same outgoing rule without the copy for incoming traffic that the stateful mode would add. When one of your entries already has a direction, Softnet was in that mode before, and sand passes your entries as written. An entry that matches a built-in one is passed once. What the rewrite cannot keep is that an allowed range is now tracked, so traffic to it that Softnet cannot track, such as IP fragments or ICMP other than ping, is dropped. That also covers a connection the guest opened to an allowed range, such as a GitHub Enterprise Server on a private address: if the guest sends nothing on it for 5 minutes, its flow expires, and the guest's next packet on it is dropped, because only the side that started a flow keeps it fresh ([tcp.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs), [README](https://github.com/openai/softnet/blob/0.26.0/README.md)). Traffic to the internet that no allow entry names is not affected. This is read from source and has not been tried. When none of your entries has a direction, a block on a range that covers the gateway, such as `10.0.0.0/8`, used to cut off name lookups and sand's own SSH, and with the key and the rewrite both work. To close name lookups as well, add the two port 53 rules above to `softnetBlock`, where they cancel the built-in allows.

Softnet 0.26.0 is the only version known to work with the key, because it is the only one that has been read and run. Softnet learned protocols and ports in 0.25.0, but no release note mentions `@host`, so the first release that understands every built-in rule is not known ([release notes](https://github.com/openai/softnet/releases)). `softnet --version`, which came in 0.23.0, shows which one a host has. Softnet reads the rules when it starts and gives up on one it cannot parse ([main.rs](https://github.com/openai/softnet/blob/0.26.0/src/main.rs)), so on an older Softnet a VM with the key is expected not to boot at all rather than run unprotected. The key also needs Tart 2.30.0 or later, because sand passes the built-in rules with `--net-softnet-block`, which came in that release ([Tart releases](https://github.com/openai/tart/releases/tag/2.30.0)). Only Tart 2.42.0 has been read and run, and an older Tart is expected to reject the option, so the VM does not boot. Neither has been tried.

### Directory mounts

To share a host directory with a runner's VMs, list it under `vm.mounts`:

```
runners:
  - name: runner-1
    vm:
      mounts:
        - host: ~/ci-data   # host directory
          name: data        # optional; defaults to the directory name
          mode: ro          # ro or rw; defaults to rw
```

A mount without `mode` is read-write, so later jobs see the files earlier jobs leave there, and `sand validate` warns about it.

`sand validate` also warns when a writable mount contains a GitHub runner's cache (`vm.cache.host`, by default `~/.cache/sand/actions-runner`), since a job could then replace the runner that later VMs use. With `vm.cache.share` on, that is an error, and so is a writable mount inside the cache folder, because later VMs run the unpacked runner there.

### Caching

Dependency caching (`actions/cache`, the `cache:` input of the setup actions) works on sand runners as it does anywhere else.

Tools are different. Every VM starts with an empty tool cache, so `setup-node`, `setup-python` and the like download their tool on every job. To avoid that, share a host directory read-only and copy it in before the runner starts:

```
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

#### Tool cache disk

A tool cache disk does the same job without a copy and without anything a job can share with the next one. It is a disk image that holds tools (Node, Python, Go and the like, as the setup actions install them) and the archives of actions. Every macOS VM gets its own copy-on-write clone of the image, which sand attaches to the VM, and the tools and archives on it are linked into the guest's own folders before the job starts. Linux guests are not covered and boot as before. sand reads the guest's system from the VM's own Tart config, and a VM whose system it cannot tell is treated as macOS.

```
defaults:
  vm:
    toolCache:
      image: ~/.cache/sand/tool-cache.img   # a disk image holding one APFS volume named SandToolCache
      enabled: true                         # on when image is set; false turns the cache off for a VM
```

`vm.toolCache` works in `defaults.vm`, in a runner type's `vm` and in a `runners` entry's `vm`. Like every other `vm` key, a type that sets it replaces the defaults block as a whole. `sand validate` refuses an empty path, a path with a `:` in it (Tart reads it as the start of disk options), a directory, an image inside a writable `vm.mounts` folder of any VM, and `enabled: true` without an image. An image that does not exist yet is only a warning: VMs boot without the cache and the log says the cache is not ready. `sand doctor` says for each image whether it exists and whether it can be cloned to where the clones go.

How a VM uses it:

- After Tart clones the VM and before it boots, sand clones the image into the VM's own Tart folder (`~/.tart/vms/<vm>/sand-tool-cache.<ext>`, with the image's extension, or under `TART_HOME`) with `clonefile` and passes it with `--disk <clone>:sync=none`. A clone takes no extra space until something writes to it, and it only works on the same volume as the image ([Apple](https://developer.apple.com/documentation/foundation/about-apple-file-system)), so the image must sit on the same volume as Tart's VMs. sand never falls back to a full copy: when the clone fails, the VM boots without the cache and the log says why, and when `tart run` ends at once with the disk attached, sand starts the VM again without it, and when that start gets an address, leaves that image off until the file changes or sand starts again. A clone keeps the image's permissions, and Tart opens a disk for writing unless it is given `ro` ([Tart](https://github.com/cirruslabs/tart/blob/2.42.0/Sources/tart/Commands/Run.swift)), so sand makes each clone writable for its owner. The image itself can therefore be read-only (`chmod 444`), which keeps anything on the host from changing it by mistake. `tart delete` removes a VM's whole folder ([Tart](https://github.com/cirruslabs/tart/blob/2.42.0/Sources/tart/VMDirectory.swift)), so the clone goes with the VM however it ends.
- Once SSH answers and before `preRun`, sand runs one fixed script in the guest. It waits up to 30 seconds for the volume to appear at `/Volumes/SandToolCache`, and only if it has not appeared, tries `diskutil mount SandToolCache`, with `sudo -n` if needed. When a folder it needs is missing and the SSH user cannot make it, the script makes it with `sudo -n` and gives it to that user. A folder the image already has is never taken from its owner. It uses the tool cache folder and the action archive folder that the guest's bash login shell already names (`RUNNER_TOOL_CACHE`, then `AGENT_TOOLSDIRECTORY`, and `ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`). When it names none, the script uses `/Users/runner/hostedtoolcache` and `/Users/runner/actionarchivecache` (the home folder when `/Users/runner` does not exist) and appends the exports once to the first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` that exists, the order in which bash reads them ([bash manual](https://www.gnu.org/software/bash/manual/html_node/Bash-Startup-Files.html)). sand starts the runner through a bash login shell, and the runner takes its tool folder from those variables ([runner](https://github.com/actions/runner/blob/main/src/Runner.Common/HostContext.cs)).
- For every `<tool>/<version>` on the disk that the guest's folder does not have, the script adds a link to it, and it does the same for each action archive. What the image already has is left alone, so on a clash the image wins, and a second patch version of Node or Go sits next to the image's own. The setup actions accept a version when `<tool>/<version>/<arch>` and the `<arch>.complete` file next to it exist, and they follow links ([actions/toolkit](https://github.com/actions/toolkit/blob/main/packages/tool-cache/src/tool-cache.ts)). The runner copies an action's archive from `<folder>/<owner>_<repo>/<sha>.tar.gz` when it is there and downloads it otherwise ([runner](https://github.com/actions/runner/blob/main/src/Runner.Worker/ActionManager.cs)).
- Nothing in the cache ever fails a job. A missing volume, a disk without the marker file, or a folder that cannot be made or written to is one warning that says the cache is not available for this job and why, and the setup actions download as they do without it.

What a job can and cannot change: the links point into the VM's own clone, so `pip install` or `npm i -g` through a linked tool writes to that clone, and a version a job installs itself lands in the guest's own folder. Either way, the change goes when the VM is deleted. The image itself is never attached to a VM, so no job can change what the next job gets. Every job can read everything on the image, though, so put nothing on it that every repository using the runner may not see.

What Python needs: GitHub's macOS builds of Python are installer packages. They put the interpreter into `/Library/Frameworks/Python.framework/Versions/<x.y>`, and the tool cache entry only links into it. Installing one also removes the entries of other patch versions of the same `x.y` ([actions/python-versions](https://github.com/actions/python-versions/blob/main/installers/macos-pkg-setup-template.sh)). On macOS, `setup-python` looks only in `/Users/runner/hostedtoolcache` ([actions/setup-python](https://github.com/actions/setup-python/blob/main/src/setup-python.ts)). So the disk carries the framework too, and the script links it into the guest's `/Library/Frameworks` with `sudo -n`. It links only `Python.framework` and `PythonT.framework`, the names GitHub's builds install for the regular and the free-threaded interpreter ([actions/python-versions](https://github.com/actions/python-versions/blob/main/builders/macos-python-builder.psm1)), so no other framework on a disk somebody prepared reaches the guest's system-wide framework path. That needs passwordless sudo for the SSH user and a `/Users/runner` folder, which the Cirrus Labs images provide as a link to the admin user's home ([macos-image-templates](https://github.com/cirruslabs/macos-image-templates/blob/main/templates/base.pkr.hcl)). Without either, the script leaves Python out with a warning and links everything else. When the image has its own framework version of the same `x.y`, the image wins, and the disk's entries for that version are left out.

The layout of the image, for preparing one by hand:

```
SandToolCache                                   an APFS volume with exactly this name
├── .sand-tool-cache                            a file holding the layout version: 1
├── hostedtoolcache/<tool>/<version>/<arch>/    with <arch>.complete next to <arch>, e.g. node/24.23.0/arm64
├── Library/Frameworks/Python.framework/        only with Python: the framework the Python entries link into
│                                               (PythonT.framework for free-threaded builds; no other framework is read)
└── actionarchivecache/<owner>_<repo>/<sha>.tar.gz
```

One way to make it is a throwaway VM:

1. On the Mac, create an empty image file (`mkfile -n 20g ~/.cache/sand/tool-cache.img`), clone a macOS VM for the job (`tart clone ghcr.io/cirruslabs/macos-tahoe-base:latest cache-builder`) and boot it with the image attached (`tart run cache-builder --disk ~/.cache/sand/tool-cache.img`).
2. In the guest, find the new disk with `diskutil list` and format it with `diskutil eraseDisk APFS SandToolCache GPT /dev/diskN`.
3. Install each tool the way GitHub's own image build does ([actions/runner-images](https://github.com/actions/runner-images/blob/main/images/macos/scripts/build/Install-Toolset.ps1)): extract the tarball from `actions/node-versions`, `actions/python-versions` or `actions/go-versions` and run its `setup.sh` there with `RUNNER_TOOL_CACHE` and `AGENT_TOOLSDIRECTORY` both set to `/Volumes/SandToolCache/hostedtoolcache`. For Python, copy the framework onto the disk afterwards with `ditto /Library/Frameworks/Python.framework /Volumes/SandToolCache/Library/Frameworks/Python.framework`.
4. Put each action archive at `actionarchivecache/<owner>_<repo>/<sha>.tar.gz`, for example from `https://api.github.com/repos/actions/checkout/tarball/<sha>`.
5. Write the marker with `printf '1\n' > /Volumes/SandToolCache/.sand-tool-cache`, shut the guest down from inside (`sudo shutdown -h now`) so that everything reaches the image, and delete the VM. Then make the image read-only with `chmod 444`.

To replace the image later, prepare the new one next to it and move it over the old one with `mv`. Running VMs keep their clones, and the next VM clones the new file.

The log says what happened for each VM: `VM <vm> tool cache: <clone> cloned from <image>` for the clone, `VM <vm> tool cache linked: tools 1, python 1, frameworks 1, actions 1, kept 0, failed 0` for what the guest step linked, with `tool cache volume:` and `tool cache folders:` lines next to it, and a warning that starts with `VM <vm> boots without the tool cache` or `VM <vm> tool cache is not available for this job` for each reason to run without it.

sand does not build the image yet. Building and refreshing it from GitHub's own list of cached tools is the next step.

Full configurations keys can be found at [fixtures/sample_full_config.yml](fixtures/sample_full_config.yml) or [fixtures/sample_on_prod.yml](fixtures/sample_on_prod.yml)

## Acknowledgements

- https://github.com/openai/tart - doing all the heavy lifting interacting with VMs.
- https://github.com/traderepublic/Cilicon - sand is heavily inspired by Cilicon
