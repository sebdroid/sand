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
sand validate --config config.yml
sand doctor --config config.yml
```

`--config` defaults to `./sand.yml`.

Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | success |
| 1 | work failed, or `validate` or `doctor` found an error |
| 64 | bad command line |
| 78 | `run` or `destroy` cannot start: the config, the log file or a required tool is missing or invalid. A restart fails the same way until that is fixed |
| 128 + N | stopped by signal N (130 for SIGINT, 143 for SIGTERM) |

On SIGINT or SIGTERM, sand stops its runners, destroys their VMs and removes their GitHub registrations before it exits (130 or 143). It gives up on cleanup after 45 seconds, and a second signal exits at once.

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

## Start up on boot

If you want sand to start on boot on a headless Mac, [docs/headless-mac.md](docs/headless-mac.md) describes two ways to do it. The usual one is a launchd daemon with no GUI session. The fallback is a launch agent in the run user's GUI session, with automatic login turned on.

| | launchd daemon (no GUI) | launch agent (GUI session) |
| --- | --- | --- |
| Starts | at boot, with nobody logged in | when automatic login signs in the run user |
| Local network access | usually allowed, since daemons are exempt ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)) | needs the local network setting from the guide, since launch agents are not exempt |
| Password | the daemon never uses it | automatic login needs the run user's password |

For EC2 Mac hosts, see [docs/ec2-mac.md](docs/ec2-mac.md).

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

With `always`, sand pulls before it creates each VM, and some registries count every pull toward their rate limits. With an interval, it pulls when it creates the first VM after starting and again once the interval has passed. If a pull fails, sand keeps using the cached image and tries again later. Runners that share an image share one schedule, and the most frequent setting wins. `--dry-run` only pulls missing images.

Existing local Tart VM, referenced by name (as shown by `tart list`):

```
vm:
  source:
    type: local
    name: expo-runner
```

For `local` sources sand skips the registry pull and clones the named VM directly (`tart clone <name> <ephemeral>`), so the VM must already exist in `~/.tart/vms` (or `$TART_HOME/vms`).

### GitHub Actions setup

1) Create a GitHub App and grant `Self-hosted runners` permission set to `Read & Write` at the organization level. https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app
2) Install the app on the organization or the specific repository you want to run against.
3) Download the private key and set `appId`, `organization`, `repository` (optional), `privateKeyPath` and `runnerName` in your config. Keep the key private with `chmod 600`; `sand validate` warns when group or other users have any access to it.
4) Optionally set `runnerGroup` to register organization-level runners into a runner group (requires omitting `repository`).
5) Optionally set `extraLabels` to add labels next to the default `sand` label.

Each VM boot registers the runner as `<runnerName>-<5 hex chars>` so a VM killed mid-session never collides with the next boot's GitHub session. Sand deletes that registration from GitHub when it tears the VM down.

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
    healthCheck:
      command: "pgrep -fl /Users/admin/actions-runner/run.sh"
      interval: 30
      delay: 60
```

Sand downloads the Actions runner on the host, checks it against the SHA-256 digest GitHub publishes for the release, and copies the verified tarball into each VM over `scp`. The guest never gets write access to the cache, so a job cannot tamper with the runner used by later VMs (a runner may still update itself inside its own VM).

Verified tarballs are kept in `vm.cache.host` (default `~/.cache/sand/actions-runner`), with a `.sha256` file next to each and the three newest versions retained per platform. Sand checks for a new runner release once a day; if GitHub is unreachable it falls back to the newest verified tarball in the cache.

Common pitfalls:
- `vm.cache.host` must be a directory (missing paths are created; file paths are rejected).
- `vm.cache` is ignored unless the provisioner type is `github`.
- `scp` must be available on the host.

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

Set `stopAfter: N` on a runner to stop it after `N` runs instead of starting a fresh VM forever. If a run ends early because the VM gets no IP, SSH never becomes ready, or a health check or stage fails, sand exits with code 1 instead of counting it as a run.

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

`sand validate` also warns when a writable mount contains a GitHub runner's cache (`vm.cache.host`, by default `~/.cache/sand/actions-runner`), since a job could then replace the runner that later VMs use.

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

Full configurations keys can be found at [fixtures/sample_full_config.yml](fixtures/sample_full_config.yml) or [fixtures/sample_on_prod.yml](fixtures/sample_on_prod.yml)

## Acknowledgements

- https://github.com/openai/tart - doing all the heavy lifting interacting with VMs.
- https://github.com/traderepublic/Cilicon - sand is heavily inspired by Cilicon
