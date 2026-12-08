# Moving from runners entries to runner types

This page is about sand's older `runners` section. To replace GitHub's own runner application on a Mac, see [Replacing a self-hosted runner](headless-mac.md#replacing-a-self-hosted-runner).

Older versions of sand read a `runners` section, where each entry describes a VM and its registration in one place. sand no longer reads it: every command that reads the config stops with one error that names this page, whatever else the file holds. The newer form keeps the two apart: `runnerTypes` describes each kind of VM, `github` each GitHub server and App, and `script` each command of your own that runs in VMs of a type. This page shows each kind of entry in the newer form, what you will notice after the move, and how to switch a Mac that is serving jobs.

The folder [fixtures/moving-from-runners](../fixtures/moving-from-runners) holds every kind of entry in both forms. The tests check that each newer file serves what the older one did, and that each older file gets that error. A file that ends in `.refused.yml` is one that `sand validate` refuses, written the way the older form allowed.

## Where each setting goes

| Setting of an entry | In the newer form |
| --- | --- |
| `name` | The runner type's `name`, or for a script provisioner the `script` entry's `name`. |
| `vm` | The type's `vm`. What several types share can go in `defaults.vm`. |
| `preRun`, `postRun`, `healthCheck`, `parkAfter`, `parkFor` | The type, or `defaults`. |
| `stopAfter` | The type. |
| `warm` | The type, for each organization and repository it reaches, the type's entry under `overrides` of the `github` entry, or the `script` entry's `warm`. |
| `maxRunners` | The type, the `github` entry or an `overrides` entry. |
| `idleTimeout` | The type, `defaults` or an `overrides` entry. |
| `provisioner.type: script` and its `run` | A `script` entry with `runnerType` and `run`. |
| `provisioner.type: github` | A `github` entry. |
| `clientId`, `appId`, `privateKeyPath`, `privateKeyCommand`, `serverUrl` | The same keys on the `github` entry. |
| `organization` | `organizations: [my-org]` on the `github` entry. |
| `organization` with `repository` | `repositories: [my-org/my-repo]` on the `github` entry. |
| `runnerGroup` | The `github` entry, the type, or an `overrides` entry. |
| `registration` | The `github` entry, or an `overrides` entry. |
| `extraLabels` | `labels.add` on the type, in `defaults`, on the `github` entry or in an `overrides` entry. |
| `runnerName` | The type's `runnerName`. |
| `vm.cache.host` | `host.caches.runner`. |

## A warm GitHub entry

This entry keeps one VM warm for a repository, names its runners `mac-runner-<5 hex>` and registers them with a token:

```yaml
runners:
  - name: sandrunner-1
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-runner:tahoe }
      guest: macos
      hardware: { ramGb: 6 }
    provisioner:
      type: github
      config:
        appId: 2614375
        organization: my-org
        repository: my-repo
        privateKeyPath: ~/.config/sand/github-app.pem
        runnerName: mac-runner
        extraLabels: [xcode]
        registration: token
    healthCheck:
      command: "pgrep -fl /Users/admin/actions-runner/run.sh"
      interval: 30
      delay: 60
```

The same runner as a runner type and a `github` entry:

```yaml
runnerTypes:
  - name: sandrunner-1
    runnerName: mac-runner
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-runner:tahoe }
      guest: macos
      hardware: { ramGb: 6 }
    labels: { add: [xcode] }
    healthCheck:
      command: "pgrep -fl /Users/admin/actions-runner/run.sh"
      interval: 30
      delay: 60
github:
  - appId: 2614375
    privateKeyPath: ~/.config/sand/github-app.pem
    repositories: [my-org/my-repo]
    registration: token
    overrides:
      sandrunner-1:
        warm: 1
```

The type's entry under `overrides` is what keeps the VM warm, and `warm: 1` on the type would do the same here, since the type reaches only this repository. Without either, the type boots its VMs only when a job asks for them. Two warm entries with the same VM become one type with `warm: 2`, as in `02-two-warm-entries.new.yml`.

## An on-demand entry

An entry with `warm: 0` boots a VM when a job is queued, at most one at a time unless it sets `maxRunners`:

```yaml
runners:
  - name: lin
    warm: 0
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
    provisioner:
      type: github
      config: { clientId: Iv23liExampleClient0, organization: my-org, privateKeyPath: ~/.config/sand/github-app.pem, runnerName: lin }
```

A type has no cap of its own, so write `maxRunners: 1` to keep the old one. `sand validate` refuses an on-demand Linux type without a cap:

```yaml
runnerTypes:
  - name: lin
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
    maxRunners: 1
github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
```

## GitHub and script entries in one file

An entry with a `script` provisioner runs your command in fresh VMs:

```yaml
runners:
  - name: mac
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-runner:tahoe }, guest: macos }
    provisioner:
      type: github
      config: { clientId: Iv23liExampleClient0, organization: my-org, privateKeyPath: ~/.config/sand/github-app.pem, runnerName: mac }
  - name: agent
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
    provisioner: { type: script, config: { run: ./agent start } }
```

In the newer form the command moves to a `script` entry, and its VM to a type of its own:

```yaml
runnerTypes:
  - name: mac
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-runner:tahoe }, guest: macos }
  - name: linux-agent
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
github:
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
    offers: [mac]
    overrides:
      mac: { warm: 1 }
script:
  - { name: agent, runnerType: linux-agent, run: ./agent start }
```

`offers` is optional here: a `github` entry offers a type that a `script` entry uses only when its `offers` lists it, and `sand validate` notes each such type. A type that only script entries use installs no Actions runner, so it gets no runner cache checks.

## What changes

- **VM names.** A warm VM is `<type>-warm<n>`, an on-demand one `<type>-od<n>` and a script entry's `<entry>-<n>`, where a warm entry's VM was named after the entry. The log uses the new names.
- **Runner names.** A runner is named `<runnerName>-<5 hex>`, after the type's `runnerName`, which is the type's name unless you set it.
- **Labels.** Each runner also carries its type's name as a label. A job that matched before still matches, since the labels only grow, except that the OS label waits for the image's pull unless the type sets `vm.guest`, and a Linux image no longer takes jobs that ask for `macOS`. `labels: { name: false }` on the type leaves the name out.
- **Warm VMs.** An entry kept one VM warm unless it said otherwise. A type keeps VMs warm with its own `warm`, for each organization and repository it reaches, or with `warm` in its `overrides` entry for the targets that entry covers.
- **Registration.** Both forms register a single-use just-in-time runner unless `registration: token` is set, so a file written for a sand that always registered with a token needs `registration: token` to keep doing so.
- **Parking and `stopAfter`.** A type parks as one, on every server that offers it, and takes `parkAfter` and `parkFor` from `defaults`. `stopAfter` counts the runs of all the type's VMs together. Give each entry a type of its own to keep its own count, as `04-script-stop-after.new.yml` does, or put entries on one type with the sum of their counts, as `04b-script-stop-after-shared.new.yml` does. A reload that moves an entry to a type starts its count again. A type with `stopAfter` cannot be one that a server boots on demand, so keep its VMs warm with `warm` under `overrides` on each server that offers it, as `14-stop-after-beside-on-demand.new.yml` does, or leave it out of that server's `offers`.
- **`stopAfter: 0`.** A type refuses it. To keep a script entry in the file without running it, give it `warm: 0`.
- **One target, two runner groups.** Two `overrides` entries for one type cannot cover the same organization or repository, so the same VM in two runner groups, or with two sets of labels or registrations, needs two types with an entry each, as `22-two-runner-groups.new.yml` shows.
- **An organization and one of its repositories.** When they get different VMs, use two `github` entries with a `name` and `offers` each, as `17-org-and-repository.new.yml` does. Two entries on one server always need a `name` each.
- **A registration token beside on-demand VMs.** Set `registration: token` in the `overrides` entry that keeps the VMs warm, as `18-token-beside-on-demand.new.yml` does.
- **Two Apps on one organization.** Two `github` entries can list the same target as long as each only keeps warm runners there, as `16-two-apps-one-org.new.yml` does. When one of them boots VMs on demand for it, another entry may list it only with the same App, because sand reads each App's queue on its own, and an organization in one entry counts as listing each of its repositories that an entry of another App lists. Give each such target one App.
- **Script commands.** A `script` entry's command gets `SAND_VM_NAME` and reads its secrets from standard input, where a script provisioner's command shared sand's standard input.
- **Names and keys.** A type's or script entry's name, and a type's `runnerName`, take only letters, digits, `-`, `_` and `.`, so an entry whose `runnerName` has a space or another character needs a new one. A key sand does not know in those sections is an error rather than a warning.
- **`--only`.** `sand run --only` and `sand prepare --only` take a type's or script entry's name, so a launch agent or script that passes an entry's name needs the new one.

## Switching a Mac over

### With a reload

Before you upgrade, while the sand you run still reads both forms, a reload can move a Mac without stopping it. The upstream project and fork builds without runner types or reloads cannot do this, so switch those [with sand stopped](#with-sand-stopped).

1. Write the new config to another file and check it with `sand validate --config <new file>`, run from the new sand binary where you downloaded it, before you install it.
2. Put it in place of the old file. With `--watch-config`, sand reloads by itself. Otherwise `pkill -HUP -x sand` reloads it. A reload keeps the arguments sand started with, so if they include `--only`, switch [with sand stopped](#with-sand-stopped) instead and give it the new names.
3. Upgrade sand once the reload has taken the new file.

The reload checks the new file first and keeps serving the old one if the check fails. Once it passes, sand lets running jobs finish, removes the old warm VMs and boots the new ones.

### With sand stopped

1. Drain sand to a stop with `pkill -USR1 -x sand`.
2. While the older sand is still installed, run `sand destroy --config <old file>` to remove any VM left under an entry's name. `sand destroy` with the new file does not know the old names.
3. Upgrade sand and put the new file in place of the old one.
4. Under launchd, delete the request the drain left, as the README's [Draining to a stop](../README.md#draining-to-a-stop) section says, or the new sand serves nothing. Then start sand again.

### After upgrading

sand refuses the old file at start, so write the new one before you start it again. Under launchd, sand starts again every 30 seconds and logs the same error each time until the file is replaced. A running sand checks each reload with the binary it would restart into, so after the binary is replaced it keeps serving the old file rather than take one that the new binary refuses.

A sand of this project that recorded its warm runners lets the next `sand run` whose config names the same App remove the runners an old GitHub entry left, and their VMs. Anything else named after an old entry stays, such as a script entry's VM, or a VM that the upstream sand left after it was killed or the Mac lost power. `tart list` shows them, `tart delete <name>` removes each one, and a GitHub runner they registered is removed in the runner settings of its organization or repository. A leftover macOS VM that is still running takes one of the Mac's two macOS VM slots until you delete it.
