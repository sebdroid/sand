# How sand works

This page covers behaviour that the [README](../README.md) leaves out because few setups need it.

## Finding the config

Without `--config`, every command uses `./sand.yml` when that file exists, and otherwise `config.yml` in sand's config folder. That folder is `$XDG_CONFIG_HOME/sand` when `XDG_CONFIG_HOME` is set to an absolute path, and `$HOME/.config/sand` otherwise. Only the config folder follows `XDG_CONFIG_HOME`. The record of on-demand runners is always in `~/.local/state/sand`, and the runner downloads are in `~/.cache/sand/actions-runner` unless `vm.cache.host` names another folder.

When sand finds the file this way, `run` and `destroy` log its full path, `validate` names it in its first line, and `doctor` lists it with its checks. If neither file exists, the error names both places. A path given with `--config` is used as it is, and sand never looks elsewhere when that file is missing. A reload keeps the file sand started with, because sand adds `--config` with the full path of a config it found without one, so the restarted sand runs the same file.

## Exit codes and error messages

The README's exit code table gives the meaning of each code. These cases need a little more detail:

- `destroy` exits 1 when a recorded on-demand runner stays, for example because another `sand run` holds the state file.
- A `run` whose routes all keep their VMs warm only logs a state file that another `sand run` holds or that cannot be read, and carries on.
- A key that sand loads only to remove recorded runners is logged when it cannot be loaded, and never stops `run` or `destroy`, as [The state file](#the-state-file) explains.
- `run` exits 64 when an `--only` name is not in the config. `validate` reports the same name as an error and exits 1.
- Without `--config`, the config counts as missing when neither default file exists, so `run` and `destroy` exit 78.
- SIGHUP never changes the exit code, because it starts a reload instead of stopping sand.

When a command fails, sand prints an `Error:` line for each problem, naming the file or key at fault. The exceptions are `doctor`, which lists every problem it finds, and `validate` once it has loaded the config. Only a bad command line also prints the usage text.

## Logs

sand writes control characters in a log message as `\xNN` escapes, so output from a VM cannot act on a terminal that follows the log. From each command it runs in a VM, sand keeps only the last 1 MiB of standard output and of standard error. Output that was cut starts with a `[sand: dropped N bytes of earlier output]` line.

## Reloading the config

The README's [Reloading the config](../README.md#reloading-the-config) says how to start a reload and what it does. This section covers the cases it leaves out.

### What counts as a change

With `--watch-config`, touching the file does nothing, and a file that is missing or half written for a moment is not a change. Any change to the content starts a reload, even one that changes no setting, such as a new comment. sand then logs `no change to runner types, runners entries, servers or defaults` and reloads all the same.

A comment is therefore a way to force a reload when you cannot send a signal, for example when a timer copies the config from a store such as Parameter Store. Add the comment to the config in the store, so that the timer's next run puts it in the file. A comment added only to the file on the Mac does not last, because the timer puts the store's content back. If the reload is still waiting for jobs at that point, sand calls it off, because the file matches the running config again.

### The check before a reload

sand checks the new config the way a start would. That includes running `sand validate` with the program it will restart, and loading each GitHub App key the new config needs. If the check fails, sand logs the problems once, with the texts `sand validate` prints, and looks again when the file changes or it gets SIGHUP. A problem that can clear by itself, such as a missing tool, a key it cannot read or another `sand run` holding the state file, is checked again every minute.

A reload refuses a config that has a key sand does not know, wherever the key is in the file. A start only warns about such a key at the top level or in a `runners` entry, so that files that load today keep loading. A mistyped key would quietly fall back to its default, though, so a reload does not go ahead with one. sand logs each unknown key with its place, the way `sand validate` names it, and keeps serving. Top-level keys that start with `x-` never count. When the program sand will restart is a different version, a key that either version does not know refuses the reload. If the file gains an unknown key after the last check, while sand stops its VMs before the restart, sand restarts on the config it checked and logs the file as not applied.

A running config that already has an unknown key, which a start accepts with a warning, refuses every reload, SIGHUP included, until the key is fixed or removed. Restarting the service still starts sand on that config.

sand also asks the program it will restart for its `sand run --help`, and calls the reload off when that help does not list every option on the command line it would pass. An older sand that does not know `--watch-config` would otherwise exit on the option. The launch wrapper of the EC2 setup makes the same test before it passes `--watch-config`. Like a missing tool, this is checked again every minute, so installing a newer sand at the same path lets the reload go ahead.

### Keys during a reload

A reload is how sand picks up a rotated key, whether it is a file or comes from `privateKeyCommand`. sand runs such a command when it checks the new config, again in the last check before the restart, and once more when the restarted sand starts. A command that fails is treated like a missing key file: sand logs its exit status, keeps serving with the key it has, and tries again every minute.

If the key loads during the checks but not when the restarted sand starts, sand exits 78, as any start does that cannot load a key. The drain has already stopped the runners, so no running job is lost, but nothing is served until sand starts again. The launchd job of the headless, signed-in and EC2 setups starts sand again, at most once every 30 seconds, until the key loads.

Between reloads, sand loads a key again only when GitHub rejects the App's token with a 401, which happens once the key in use has been deleted on GitHub. It then reads the file or runs the command once, retries the request if the key has changed, and does this at most once every five minutes. So a new key that is added to the store while the old one still works is used only after the next SIGHUP or restart.

### The drain

While it drains, sand takes no new jobs and removes idle runners from GitHub with the same rule it uses to stop on-demand runners. A VM that is still booting finishes its boot and is removed before its `preRun`, its runner install or its registration starts. If GitHub has not confirmed an idle runner's removal after 5 minutes, sand stops waiting for it and leaves it to the shutdown before the restart.

Once nothing runs, sand checks the file once more, stops its VMs as a shutdown would and restarts itself with the same process ID. If the file goes back to the running config or turns invalid before then, sand calls the reload off and serves as before, without a restart. `stopAfter` keeps counting the runs that completed before a reload.

The log says when sand sees a change and what it changes, how many jobs it still waits for (at most once a minute), and when it restarts or calls the reload off. SIGINT and SIGTERM still stop sand at once during a drain.

## Image pulls and macOS slots

Runners that share an image share one pull schedule, and the most frequent `refresh` among them wins. `sand run --dry-run` only pulls images that are missing.

`sand validate` and `sand doctor` warn when more than two warm VMs are macOS guests. In that check, a `runners` entry whose guest sand cannot tell is not counted, but a runner type whose guest it cannot tell counts as macOS.

If more than two warm VMs boot macOS guests, `sand run` starts two of them, and the others wait for a free slot instead of failing to boot. Warm `runners` entries come first in config order, then the warm VMs of runner types. A VM whose image still has to be pulled joins that line only once the pull is done, because only then can sand tell which guest it boots, and a VM whose guest sand still cannot tell after the pull counts as macOS. Each VM keeps its slot until it stops, so a waiting VM starts only after one of the first ones ends, for example after its `stopAfter` runs. On-demand VMs share whatever slots the warm ones leave free.

## Runner registration

By default, each VM registers a single-use just-in-time runner, so the VM never gets a registration token, and sand removes the runner when it removes the VM. A runner of a type is named `<type>-<5 hex characters>` and carries the labels `self-hosted`, the OS, the architecture, `sand`, the type name and any `extraLabels`. A runner of a `runners` entry is named `<runnerName>-<5 hex characters>` and carries the same labels without a type name.

A `github` entry whose routes all keep their VMs warm, or a `runners` entry that boots nothing on demand, can set `registration: token` instead. Its VMs then register with `config.sh` and a reusable registration token, and `sand validate` warns about it. A route that boots VMs on demand needs the default, `jit`.

`runnerGroup` applies only to runners that register in an organization. `sand validate` refuses it on a `github` entry or `overrides` line that covers only repositories, and on a `runners` entry that names a `repository`. In an entry or line that covers both, the repository runners join each repository's default group. An organization's default group is open to every private repository in the organization unless an owner restricts it, and public repositories are left out by default.

## GitHub Enterprise

`serverUrl` is the instance's web URL without a path, such as `https://github.example.com` or `https://example.ghe.com`, and sand works out the API address from it. A `runners` entry takes `serverUrl` under `provisioner.config` in the same way. Whatever server a route serves, sand looks up the newest Actions runner on api.github.com and downloads it from github.com, so the Mac needs to reach both. If the instance uses a private CA, both the Mac's System keychain and the VM image need to trust it.

## VM names

A warm VM of a runner type runs the same loop as a warm `runners` entry. It is named `<type>-warm<n>`, numbered from 1 for each type across the whole file, so `--only` never renumbers it. An on-demand VM is named `<type>-od<n>`, or `<name>-od<n>` for a `runners` entry. `sand destroy` removes these VMs along with those of the `runners` entries, and `sand validate` refuses another name that could clash with them, such as a `runners` entry or a local source VM called `macos-26-od1`.

## On-demand runners

The README's [On-demand runners](../README.md#on-demand-runners) gives the settings. This section says how sand uses them.

### Which job gets a VM

sand reads each server's queue at most every `pollInterval`, and gives each queued job to the one route whose labels include all of the job's labels. The idle or booting sand runners of that route take the oldest jobs first. A job that is left over gets a VM if its route has room under every cap that applies and a macOS slot is free when it needs one. When several routes wait for one slot, the route whose oldest job has waited longest gets it. Just before it boots a VM, sand reads the job again and boots only if the job is still queued. sand logs every boot, stop and waiting job with its reason.

An on-demand VM boots only once its image is on the Mac, and an image that is already there can be used as soon as sand starts. sand pulls missing images one at a time, starting with the one a waiting job needs, so that job does not wait for images that no job has asked for yet.

### Removing runners

Each on-demand VM registers a just-in-time runner at the scope of the job it was booted for. A VM that takes no job is removed after its `idleTimeout`, or after one minute when another route waits for the slot it holds. To remove a runner, sand deletes its registration first and stops the VM only once GitHub agrees. If GitHub answers that the runner is running a job, the VM keeps running until the job ends.

### Backoffs

Some queued jobs cannot start yet, for example the held legs of a matrix with `max-parallel`. A VM booted for such a job is removed idle, and each such boot delays the next boot for the same labels on that route by one minute, doubling up to ten minutes, until a runner of that route finishes a job. A type whose VMs fail to boot, or whose registration fails at a scope, backs off from 10 seconds, doubling up to five minutes, while the slot goes to the next route.

### The state file

sand records every on-demand VM in `~/.local/state/sand/on-demand.json` before it creates it, and only one `sand run` with on-demand routes can use that file at a time. A config with only warm `runners` entries takes the lock only when the file exists, and then only to clean up what an earlier run left.

At start, sand removes the registration and then the VM of every recorded runner, while the warm runners start at once. A recorded VM whose runner may still be running a job is kept, and it holds its slot until GitHub lets sand delete the registration. `sand destroy` does the same for every record, and exits 1 if a record stays or another `sand run` holds the file. If the file cannot be read, a `sand run` with on-demand routes refuses to start, says how to recover, and exits 78.

A recorded runner may belong to an App that none of the served routes use, for example after `--only` or a change to the config. So when sand serves on-demand routes or finds runners that an earlier run recorded, it also loads the keys of the config's other Apps, and `sand destroy` does the same. A key that cannot be loaded this way is only logged, and sand keeps the records of that App's runners until it can load the key.

### Shutdown

On shutdown, sand deletes the registration of every idle on-demand runner first and then stops every VM. A job that is still running is lost. GitHub refuses to delete a runner while it believes the runner has a job, so that runner stays listed as offline and busy until GitHub fails the job. sand keeps the runner in its record, asks again after its next start until GitHub agrees, and logs `deleted runner` when it has. `sand destroy` removes such a runner the same way.

## Checking the job queue

`sand doctor --jobs` reads the queue of every server and App that a `github` entry or a `runners` entry with a GitHub provisioner names. A `runners` entry reads with the `github` entry of the same server and App when there is one. Apart from the installation token that every sand run requests, the check sends only GET requests.

The check fails when a server cannot be reached, the App is not installed on a target, an installation is suspended or lacks a permission, GitHub asks sand to wait, a watched repository cannot be read, or a route names a runner group that does not exist. Next to each installation's permissions, the check prints the runner groups that the routes use.

For the warning about a slow round, the check works out how many polls at the server's `pollInterval` it takes to read every watched repository once, and warns when that comes to more than five minutes. Narrowing the App's repository selection shortens the round.

When a `sand run` has left a state file on this Mac, the check also prints its recorded on-demand runners, boot delays and backoffs, and adds to a job's line what holds its boot back. Delays and backoffs matter only while that `sand run` is running, so when it has stopped, the check says so and leaves them out.

## Softnet rules

When `softnetBlockHost` is on, sand puts its built-in rules in front of your `softnetAllow` and `softnetBlock` entries, and passes an entry that matches a built-in one only once. When none of your entries has a direction, sand puts `out` in front of each, so that they keep the meaning they had before the built-in rules switched Softnet to its stateful mode. sand logs the lists it passes for each Softnet VM. [Keeping jobs away from the Mac](guest-host-isolation.md) lists the built-in rules and explains how Softnet ranks them.

## References

| What it shows | Source |
| --- | --- |
| A just-in-time runner takes at most one job and is then removed | [Secure use reference, using just-in-time runners](https://docs.github.com/en/actions/reference/security/secure-use#using-just-in-time-runners) |
| By default, only private repositories can use the runners in a runner group | [Managing access to self-hosted runners using groups](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) |
