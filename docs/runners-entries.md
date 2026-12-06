# Runners entries, the form from before runner types

This page is for a config that already has `runners` entries, the form from before runner types. Such a config keeps working unchanged. A new config uses `runnerTypes` and `github`, as the [README](../README.md) shows, which keep the VM and the GitHub registration apart. A `runners` entry describes both in one place, with the registration in its `provisioner` block. A new config runs its own commands with a top-level `script` entry in place of the `script` provisioner, and sets `stopAfter` on a runner type, as _How sand works_ describes under Script entries. [Moving from runners entries to runner types](moving-from-runners.md) shows each kind of entry in the newer form and how to switch a Mac over, and every command that checks the config warns once about a `runners` section with that page's path.

## An entry

An entry has a `name`, a `vm` and a `provisioner`, and it takes `preRun`, `postRun` and `healthCheck` as a runner type does. Its `vm` takes every key that a runner type's `vm` takes, `vm.toolCaches` included. An entry keeps one VM warm unless it sets `warm`:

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

## The GitHub provisioner

A `github` provisioner registers each VM as an Actions runner, with the GitHub App that its `config` names:

| Setting | Description | Default |
| --- | --- | --- |
| `clientId` or `appId` | The App's client ID, or its numeric App ID. Set one of them. | **Required.** |
| `privateKeyPath` or `privateKeyCommand` | The App's key file, or the command that prints the key, as on the key store page. Set one of them, not both. | **Required.** |
| `organization` | The organization the runner registers in. | **Required.** |
| `repository` | A repository of that organization, which gets a repository runner instead. | None |
| `runnerName` | The runner's name, to which sand adds `-` and 5 hex characters. | **Required.** |
| `extraLabels` | Labels the runner carries after `self-hosted`, the OS, the architecture and `sand`. | None |
| `runnerGroup` | The organization's runner group. `sand validate` refuses it next to `repository`. | The default group |
| `serverUrl` | The web URL of a GitHub Enterprise Server or GHE.com instance, as on a `github` entry. | `https://github.com` |
| `registration` | `jit` for a single-use runner, or `token` for one that registers with `config.sh` and a reusable token. Only an entry that boots nothing on demand can use `token`, and `sand validate` warns about it. | `jit` |

An entry that names an `organization` and no `repository` needs the App's organization permission `Self-hosted runners`, and an entry that names a `repository` needs the repository permission `Administration`, both read and write.

Entries that use the same App can share its settings with a YAML anchor. Keep the anchor under a top-level key that starts with `x-`, which sand ignores without a warning. Any other top-level name is either a setting or an unknown key that sand warns about:

```yaml
x-app: &app
  serverUrl: https://github.example.com
  clientId: Iv23liExampleClient0
  organization: platform
  privateKeyPath: ~/.config/sand/github-app.pem

runners:
  - name: mac-1
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-runner:tahoe } }
    provisioner:
      type: github
      config: {<<: *app, runnerName: mac-1}
  - name: mac-2
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-runner:tahoe } }
    provisioner:
      type: github
      config: {<<: *app, runnerName: mac-2}
```

## The script provisioner

A `script` provisioner runs your own commands in the VM over SSH instead of an Actions runner, and a config that uses only `script` provisioners needs no GitHub App key:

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

A running `script` command counts as a running job when sand stops now, so sand exits 128 + N. sand sends the command no signal before it stops the VM.

## Stopping after a number of runs

Set `stopAfter: N` on an entry to stop it after `N` runs instead of booting fresh VMs forever. A run that ends early, because the VM gets no IP address, SSH never becomes ready, or a health check or stage fails, does not count: the entry ends and sand exits 1. With on-demand routes, sand stops its other runners at once, as a shutdown would. Without them, it first lets the other entries end, so those with `stopAfter` finish their runs, and an entry without `stopAfter` keeps sand running. When the config also has on-demand routes, `sand run` keeps serving them after every `stopAfter` entry has finished. `stopAfter` keeps counting the runs that completed before a reload.

Once every `stopAfter` entry has finished and nothing else is served, sand exits 0. The launch agent of _Running sand when you sign in_ then leaves it stopped until your next sign-in or Start, and `launchctl kickstart gui/$(id -u)/dev.sand.agent` starts it again.

When every warm entry has `stopAfter`, nothing boots on demand, and an entry's VM can never fit on this Mac, sand exits 1 once the others have finished, with one line that names the entry. The launch agent then starts sand again, at most once every 30 seconds, and each start runs the other entries' runs over again from 0 before the entry parks again, until the config changes.

## Warm and on-demand entries

| Setting | Description | Default |
| --- | --- | --- |
| `warm` | VMs the entry keeps booted and registered. `0` boots a VM only when a job for its one target is queued. | `1` |
| `maxRunners` | The most VMs at once, warm ones included. A value above `warm` boots the rest on demand. | `1` |
| `idleTimeout` | How long an on-demand VM waits for a job before sand removes it. | `5m` |
| `parkAfter` | How many failed VMs in a row park the entry, or `never`. | `3` |
| `parkFor` | How long a park lasts: `reload`, or an interval such as `30m`. | `reload` |

An entry whose VMs keep failing is parked like a runner type, as [How sand works](how-sand-works.md#parked-runner-types) describes, but it never takes `parkAfter` or `parkFor` from `defaults`.

A warm entry's VM is named after the entry, and an on-demand one `<name>-od<n>`. `sand validate` refuses an entry whose name could clash with the VM names of a runner type, such as `macos-26-od1`.

## How sand treats entries

- `sand run --only <name>` and `sand prepare --only <name>` take an entry's `name` as they take a runner type's.
- A start and `sand validate` only warn about a key that sand does not know anywhere in an entry, so that files that load today keep loading. A reload refuses a config with such a key, so while the running config has one, every reload is refused until you fix it.
- In the check of more than two warm macOS VMs, an entry whose guest sand cannot tell counts as macOS, as a runner type's does, but only toward the warning that asks for `vm.guest`, never toward the error. When more than two warm VMs turn out to boot macOS, the warm entries take the slots first, in config order, before the warm VMs of runner types.
- A config with only warm entries takes the lock on `~/.local/state/sand/on-demand.json` only when the file exists, and then only to clean up what an earlier run left.
- `sand doctor --jobs` reads the queue of every server and App that an entry with a GitHub provisioner names, with the `github` entry of the same server and App when there is one.
- On an EC2 Mac, put `@RUNNER_PREFIX@` in `name` and `runnerName`, and the setup replaces it with the host's `RUNNER_PREFIX`, so that names are unique across hosts.
