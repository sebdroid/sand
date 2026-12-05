# sand

Self-hosted macOS CI Runners powered by Tart - Apple's Virtualization framework.

## Requirements

- macOS 15+ running on Apple Silicon machines.
- Tart installed and available in PATH
- sand uses tart. it helps understanding tart before using sand (https://tart.run/quick-start/)

## Caveats

macOS DHCP leases last 24 hours by default, causing IP exhaustion if you run more than ~253 VMs per day. To reduce lease time to 10 minutes:

```
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict DHCPLeaseTimeSecs -int 600
```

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
sand destroy --config config.yml
sand run --dry-run --config config.yml
sand doctor --config config.yml
sand doctor --jobs --config config.yml
```

## Local test suite

To run the local bash e2e tests (no CI):

```
./Tests/run
```

These tests spin up real VMs and require `tart` and `ssh` on your machine. See `Tests/README.md` for environment overrides (image, timeout, SSH creds, etc).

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

New log files are created with mode 0600. An existing log file keeps its mode.

Control characters in log messages are written as `\xNN` escapes, so output from a VM cannot act on a terminal that is following the log.

sand keeps only the last 1 MiB of stdout and of stderr from each command it runs in the VM. Longer output starts with a `[sand: dropped N bytes of earlier output]` line.

## Configuration

Create a `config.yml` and run the CLI with `--config`. 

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

`always` pulls before every VM creation, which some registries count toward their rate limits. An interval pulls on the first VM creation after it has passed. If a pull fails, sand keeps using the cached image and tries again later. Runners that share an image share one schedule.

Existing local Tart VM, referenced by name (as shown by `tart list`):

```
vm:
  source:
    type: local
    name: expo-runner
```

For `local` sources sand skips the registry pull and clones the named VM directly (`tart clone <name> <ephemeral>`), so the VM must already exist in `~/.tart/vms`.

`vm.guest` (`macos` or `linux`) sets the guest's operating system. Without it sand reads it from the `config.json` Tart keeps for a pulled image or a local VM. `sand validate` and `sand doctor` warn when more than two warm VMs are macOS guests, since a Mac runs at most two macOS VMs at a time. A `runners` entry whose guest sand cannot tell is not counted, but a runner type whose guest it cannot tell counts as macOS.

If more than two warm VMs boot macOS guests, `sand run` starts two of them and the others wait for a free slot instead of failing to boot. Warm `runners` entries come first in config order, then the warm VMs of runner types. A VM whose image still has to be pulled joins that line only once the pull is done, because only then can sand tell which guest it boots. Each one keeps its slot until it stops, so a waiting VM starts only after one of the first ones ends, for example after its `stopAfter` runs. A VM whose guest sand still cannot tell after the pull is treated as macOS. On-demand VMs share whatever slots the warm ones leave free.

### GitHub Actions setup

1) Create a GitHub App and grant `Self-hosted runners` permission set to `Read & Write` at the organization level. https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app
2) Install the app on the organization or the specific repository you want to run against.
3) Download the private key and set `clientId`, `organization`, `repository` (optional), and `privateKeyPath` in your config. Keep the key private with `chmod 600`; `sand validate` warns when group or other users can read it.
   The client ID is on the App's settings page, and GitHub [recommends it over the App ID](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app) as the issuer of the token that sand signs to authenticate as the App. `appId` with the numeric App ID still works in its place. sand cannot tell that an App ID and a client ID belong to the same App, so entries that name one App both ways share no token and no rate-limit hold, and `sand validate` warns about it.
4) Optionally set `runnerGroup` to register organization-level runners into a runner group (requires omitting `repository`).

Each VM boot registers the runner as `<runnerName>-<5 hex chars>` so a VM killed mid-session never collides with the next boot's GitHub session. Sand deletes that registration from GitHub when it tears the VM down.

Each runner gets its own single-use just-in-time config from GitHub, so the VM never sees a registration token. Sand sets its labels to `self-hosted`, the OS, the architecture, `sand`, then `extraLabels`. Set `registration: token` to register with `config.sh` and a registration token instead.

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

The GitHub App has to be registered on that instance. sand still downloads the runner from github.com, so the host needs to reach it. An instance with a private CA must be trusted by the host's System keychain and by the VM image. [fixtures/sample_ghes_config.yml](fixtures/sample_ghes_config.yml) has a config with a github.com runner and an enterprise one.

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

Sand downloads the Actions runner on the host, checks it against the SHA-256 digest GitHub publishes for the release, and copies the verified tarball into each VM over `scp`. The guest never downloads the runner and never gets write access to the cache, so a job cannot tamper with the runner used by later VMs.

Verified tarballs are kept in `vm.cache.host` (default `~/.cache/sand/actions-runner`), with a `.sha256` file next to each and the three newest versions retained per platform. Sand checks for a new runner release once a day; if GitHub is unreachable it falls back to the newest verified tarball in the cache.

Common pitfalls:
- `vm.cache.host` must be a directory (missing paths are created; file paths are rejected).
- `vm.cache` is ignored unless the provisioner type is `github`.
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

Each type takes whatever it leaves out from `defaults`. A server offers every type unless `offers` lists some, so the github.com entry here offers three types, and `work` offers all four. An `overrides` line changes one type on one server and never takes a type away: on `work`, macos-27 registers in its own runner group with an extra label and runs one VM at most, and macos-15 keeps one VM warm for `ios`. The App has to be installed on every organization under `organizations`. Sand will watch the repositories of those organizations for queued jobs and register each VM in the organization of the job it was booted for, so one type serves all of them. A repository under `repositories`, such as `someone/tool`, gets a repository runner instead.

Every runner of a type carries the labels `self-hosted`, the OS, `ARM64`, `sand` and the type name, followed by any `extraLabels`. `sand validate` prints each type on each server with its targets, labels, warm VMs and caps. To limit a Mac to some types and `runners` entries, pass `--only <name>` once for each. A `runners` entry can also move to on demand with `warm: 0`, or keep one VM warm and allow more with `maxRunners`.

A warm VM of a type runs the same loop as a warm `runners` entry. It is named `<type>-warm<n>`, numbered from 1 for each type across the whole file, so `--only` never renumbers it, and its runner registers as `<type>-<5 hex chars>` with exactly the labels of its route. `sand destroy` removes these VMs along with those of the `runners` entries, and `sand validate` refuses another name that could clash with these VM names. [fixtures/sample_runner_types_full_config.yml](fixtures/sample_runner_types_full_config.yml) sets every key and says what each one does. Because `defaults`, `runnerTypes`, `github` and `pollInterval` are now sections of their own, a YAML anchor kept under one of those names has to move under a key that starts with `x-`.

### On-demand runners

If a route has no warm VMs, or allows more VMs than it keeps warm, sand boots its VMs only when GitHub has a queued job for them. It reads each server's queue at most every `pollInterval`, gives each queued job to the one route whose labels hold all of the job's labels, and lets idle or booting sand runners take the oldest jobs first. A job that is left over gets a VM if its route has room under every cap that applies and a macOS slot is free. When several routes wait for one slot, the route whose oldest job has waited longest gets it. Just before it boots, sand reads the job again and boots only if it is still queued. Every boot, stop and waiting job is logged with its reason.

An on-demand VM boots only once its image is on the Mac, and an image that is already there can be used as soon as sand starts. Sand downloads the missing images one at a time, starting with the one a waiting job needs, so that job does not wait for images that no job has asked for yet.

Each on-demand VM is named `<type>-od<n>`, or `<name>-od<n>` for a `runners` entry, and registers a [just-in-time runner](https://docs.github.com/en/rest/actions/self-hosted-runners) at the scope of the job it was booted for, so it runs one job and goes. GitHub, not sand, picks which runner takes a job, so a VM may run another matching job than the one it was booted for. A VM that takes no job is removed after its `idleTimeout`, or after one minute when another route waits for the slot it holds. When sand removes a runner it deletes the registration first and stops the VM only once GitHub agrees. If GitHub answers that the runner is running a job, the VM keeps running until the job ends.

Some queued jobs cannot start yet, for example the held legs of a matrix with `max-parallel`. A VM booted for such a job is removed idle, and each such boot delays the next boot for the same labels on that route by one minute, doubling up to ten, until a runner of that route finishes a job. A type whose VMs fail to boot, or whose registration fails at a scope, backs off from 10 seconds, doubling up to five minutes, while the slot goes to the next route.

Sand records every on-demand VM in `~/.local/state/sand/on-demand.json` before it creates it, and only one `sand run` with on-demand routes can use that file at a time, so a second one on the same Mac refuses to start. A config with only warm `runners` entries never takes this lock unless the file exists, and then only to clean up what an earlier run left. At start, sand removes the registration and then the VM of every recorded runner, while the warm runners start at once. A recorded VM whose runner may still be running a job is kept, and it holds its slot until GitHub lets sand delete the registration. `sand destroy` does the same for every record, then exits 1 if a record stays or another `sand run` holds the file. If the file cannot be read, a `sand run` with on-demand routes refuses to start and says how to recover.

On shutdown, sand deletes the registration of every idle on-demand runner first and then stops every VM. As with warm runners, a job that is still running is lost.

### Checking the job queue

If you want to see what sand reads from GitHub to boot runners on demand, run `sand doctor --jobs --config config.yml`. Once the config passes its checks, sand reads the queue once for every server and App that a `github` entry or a `runners` entry with a GitHub provisioner names, the way the scheduler will. A `runners` entry reads with the `github` entry of the same server and App when there is one. For each App installation it prints whether it is reachable, the permissions it was granted next to the ones sand needs, how many repositories it watches, the runner groups the routes use, and every queued job with the route it would get or the reason it gets none.

It also estimates how long one round through all the watched repositories takes at the server's `pollInterval`, and warns when that is longer than five minutes, because a queued job can wait that long before sand sees it. Narrowing the App's repository selection shortens the round.

The check fails when a server cannot be reached, the App is not installed on a target, an installation is suspended or lacks a permission, GitHub asks sand to wait, a watched repository cannot be read, or a route names a runner group that does not exist. A job that matches no route is not a failure, since jobs for GitHub-hosted runners and other self-hosted runners wait in the same queue. Every installation needs Actions read, organizations need Self-hosted runners write, and repositories with a repository runner need Administration write, as [permissions required for GitHub Apps](https://docs.github.com/en/rest/authentication/permissions-required-for-github-apps) lists for the endpoints sand uses.

The check changes nothing on GitHub. Apart from the installation token that every sand run requests, it only sends GET requests to the [workflow runs](https://docs.github.com/en/rest/actions/workflow-runs), [workflow jobs](https://docs.github.com/en/rest/actions/workflow-jobs) and [runner groups](https://docs.github.com/en/rest/actions/self-hosted-runner-groups) endpoints.

When a `sand run` has left a state file on this Mac, the check also prints its recorded on-demand runners, boot delays and backoffs, and adds to a job's line what holds its boot back. Delays and backoffs only matter while that `sand run` is running, so when it has stopped the check says so and leaves them out.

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

`mode: rw` avoids the copy, but lets one job change what the next one runs.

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

Set `stopAfter: N` on a runner to stop after `N` runs instead of starting a fresh VM forever. A run that ends early (no IP, SSH never ready, a failed health check or stage) exits sand with code 1 instead of counting as a run. When the config also has on-demand routes, `sand run` keeps serving them after every `stopAfter` entry has finished, and a run that ends early stops every other runner as a shutdown would before sand exits with code 1.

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
```

Set `nested: true` to boot the VM with `tart run --nested`, enabling nested virtualization inside the guest. This requires an Apple Silicon host and guest that support it (see the [Tart docs](https://tart.run/)).

Set `rootDiskOpts` to tune the root disk with `tart run --root-disk-opts`. Since runner VMs are thrown away after each job, `caching=cached,sync=none` trades crash consistency for much faster guest fsync.

Set `softnet: true` to boot the VM with `tart run --net-softnet`. [Softnet](https://github.com/openai/softnet) keeps the VM away from other VMs and from private addresses. It needs macOS 26 on the host and the `softnet` binary with the SUID bit set (or passwordless sudo). `softnetAllow` and `softnetBlock` take CIDRs; anything a job needs on a private address, such as a GitHub Enterprise Server instance, needs an allow entry.

### Directory mounts

```
runners:
  - name: runner-1
    vm:
      mounts:
        - host: ~/ci-data   # host directory
          name: data        # optional; defaults to the directory name
          mode: ro          # ro or rw; defaults to rw
```

`sand validate` warns when a mount has no `mode`: it is then read-write, and files a job leaves there are seen by later jobs.

It also warns when a writable mount contains the runner cache (`vm.cache.host`), since a job could then replace the runner that later VMs use.

Full configurations keys can be found at [fixtures/sample_full_config.yml](fixtures/sample_full_config.yml) or [fixtures/sample_on_prod.yml](fixtures/sample_on_prod.yml)

## Acknowledgements

- https://github.com/cirruslabs/tart - doing all the heavy lifting interacting with VMs.
- https://github.com/traderepublic/Cilicon - sand is heavily inspired by Cilicon
