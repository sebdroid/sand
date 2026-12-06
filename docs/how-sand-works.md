# How sand works

This page covers behaviour that the [README](../README.md) leaves out because few setups need it.

## Finding the config

Without `--config`, every command uses `./sand.yml` when that file exists, and otherwise `config.yml` in sand's config folder. That folder is `$XDG_CONFIG_HOME/sand` when `XDG_CONFIG_HOME` is set to an absolute path, and `$HOME/.config/sand` otherwise. Only the config folder follows `XDG_CONFIG_HOME`. The record of on-demand runners is always in `~/.local/state/sand`, and the runner downloads are in `~/.cache/sand/actions-runner` unless `host.caches.runner` names another folder.

When sand finds the file this way, `run`, `prepare` and `destroy` log its full path, `validate` names it in its first line, and `doctor` lists it with its checks. If neither file exists, the error names both places. A path given with `--config` is used as it is, and sand never looks elsewhere when that file is missing. A reload keeps the file sand started with, because sand adds `--config` with the full path of a config it found without one, so the restarted sand runs the same file.

sand still reads `runners` entries, the form from before runner types, and [docs/runners-entries.md](runners-entries.md) covers a config that has them.

## Exit codes and error messages

The README's exit code table gives the meaning of each code. These cases need a little more detail:

- `destroy` exits 1 when a recorded on-demand runner stays, for example because another `sand run` holds the state file, when it keeps a warm VM whose runner is still running a job, and while another sand builds a tool cache image.
- A `run` that drained to a stop from a terminal exits 0, whether SIGUSR1 or SIGINT started the drain, or 1 when its VMs did not stop within 45 seconds. Without a terminal it waits instead, and exits 0 when SIGINT or SIGTERM then ends it.
- A stop now exits 128 + N whenever a job was running, even when its runner reported the job in time, and also while sand was still starting or when the stop did not finish.
- SIGQUIT always exits 131. sand's last log line then names the VMs it leaves running, and the next start deals with them.
- Before sand serves, while it still checks its config at start, the first SIGINT stops it at once instead of draining.
- A `run` whose warm loops all have `stopAfter`, with nothing booting on demand, exits 1 once they have all ended if one of them stopped short at a park that only a reload would end, as described under [Stopping after a number of runs](#stopping-after-a-number-of-runs).
- A `run` whose routes all keep their VMs warm only logs a state file that another `sand run` holds or that cannot be read, and carries on.
- A key that sand loads only to remove recorded runners is logged when it cannot be loaded, and never stops `run` or `destroy`, as explained under [The state file](#the-state-file).
- `run` and `prepare` exit 64 when an `--only` name is not in the config. `validate` reports the same name as an error and exits 1.
- Without `--config`, the config counts as missing when neither default file exists, so `run`, `prepare` and `destroy` exit 78.
- SIGHUP never changes the exit code, because it starts a reload instead of stopping sand.

When a command fails, sand prints an `Error:` line for each problem, naming the file or key at fault. The exceptions are `doctor`, which lists every problem it finds, and `validate` once it has loaded the config. Only a bad command line also prints the usage text.

## Logs

sand writes control characters in a log message as `\xNN` escapes, so output from a VM cannot act on a terminal that follows the log. From each command it runs in a VM, sand keeps only the last 1 MiB of standard output and of standard error. Output that was cut starts with a `[sand: dropped N bytes of earlier output]` line.

## Reloading the config

The README's [Reloading the config](../README.md#reloading-the-config) section says how to start a reload and what it does. This section covers the cases it leaves out.

### What counts as a change

With `--watch-config`, touching the file does nothing, and a file that is missing or half written for a moment is not a change. When the content changes, sand checks the new file first. If it passes and sand would serve it exactly as it serves the running config, sand takes it as the running config without a drain or a restart, logs `no change to what sand serves; running it without a reload`, and then logs the `running config` line that a start logs, with the new file's SHA-256 and `without a reload:` in front, since taking it replaces no VM. That covers comments, layout, quoting, top-level `x-` keys, and a `defaults` setting that every runner type replaces with its own.

Any other change reloads sand, even one that only moves an entry, changes a cap, an interval, `stopAfter`, a key's path, a `host` limit or where a secret is read from, or touches any key of a `script` entry or of `toolCaches`. A `host` value counts as it is written, so `2048MB` in place of `2GB` reloads sand too. Entries that `--only` leaves out count too, `script` entries among them, because sand compares the whole file: it matches each job against every route in it. A newer sand installed at the path sand started from also reloads sand when the file changes, even if the config would serve the same. sand compares that program's content with the program it started from, not its path or date.

Adding a comment to the config therefore does not restart sand. To force a reload, send SIGHUP, which drains and restarts sand whatever the file holds. A key or a `script` entry's secret rotated at the same path needs no restart: change the config file, for example with a comment, and sand takes the new key or value in place. If the file changes again while a reload that a file change started waits for jobs, and the new content serves what runs, sand calls the reload off and runs the new file, and the idle runners that the drain removed boot again.

A change that sand runs without a reload keeps a [parked](#parked-runner-types) runner type parked, because the type would meet the same failure. The one exception is a `script` entry whose secret gets a new value, which boots again at once. SIGHUP clears every park.

### The check before a reload

sand checks the new config the way a start would. That includes running `sand validate` with the program it will restart, and loading each GitHub App key and each secret of a `script` entry that the new config needs. If the check fails, sand logs the problems once, with the texts `sand validate` prints, and looks again when the file changes or it gets SIGHUP. A problem that can clear by itself, such as a missing tool, a key it cannot read or another `sand run` holding the state file, is checked again every minute.

A reload refuses a config that has a key sand does not know, wherever the key is in the file. A start refuses such a key under `defaults`, `runnerTypes` and `github` too, but only warns about one at the top level, so that files that load today keep loading. A mistyped key would quietly fall back to its default, though, so a reload does not go ahead with one. sand logs each unknown key with its place, the way `sand validate` names it, and keeps serving. Top-level keys that start with `x-` never count. When the program sand will restart is a different version, a key that either version does not know refuses the reload. If the file gains an unknown key after the last check, while sand stops its VMs before the restart, sand restarts on the config it checked and logs the file as not applied.

A running config that already has an unknown key, which a start accepts with a warning, refuses every reload, SIGHUP included, until the key is fixed or removed. Restarting the service still starts sand on that config.

sand also asks the program it will restart for its `sand run --help`, and calls the reload off when that help does not list every option on the command line it would pass. An older sand that does not know `--watch-config` would otherwise exit on the option. The launch wrapper of the EC2 setup makes the same test before it passes `--watch-config`. Like a missing tool, this is checked again every minute, so installing a newer sand at the same path lets the reload go ahead.

### Keys during a reload

sand reads each key again, from its file or its `privateKeyCommand`, each time it checks a config, after the file changes or on SIGHUP. It runs such a command in that check, again in the last check before a restart, and once more when the restarted sand starts. A command that fails is treated like a missing key file: sand logs its exit status, keeps serving with the key it has, and tries again every minute.

A changed config that needs no reload still loads the keys in its check. When a key differs from the one in use, sand signs with the new key from then on and logs `loaded a new key from` with the setting that names it and the entry that uses it, without a restart. A request already signed with the old key that GitHub rejects is sent again with the new one, and installation tokens minted with the old key are used until they are due for renewal. So you can pick up a key rotated at the same path, or a new output of `privateKeyCommand`, by changing the config file, for example with a comment, as well as with SIGHUP.

If the key loads during the checks but not when the restarted sand starts, sand exits 78, as any start does that cannot load a key. The drain has already stopped the runners, so no running job is lost, but nothing is served until sand starts again. The launchd job of the headless, signed-in and EC2 setups starts sand again, at most once every 30 seconds, until the key loads.

Otherwise, sand loads a key again only when GitHub rejects the App's token with a 401, which happens once the key in use has been deleted on GitHub. It then reads the file or runs the command once, retries the request if the key has changed, and does this at most once every five minutes. So a new key that is added to the store while the old one still works is used only after the next change to the config file, SIGHUP or restart.

### The drain

While it drains, sand takes no new jobs and removes idle runners from GitHub with the same rule it uses to stop on-demand runners. A warm VM that is still booting finishes its boot and is removed before its `preRun`, its runner install or its registration starts. An on-demand VM that is still cloning, booting, running its `preRun` or installing its runner is removed at once, and its job stays in GitHub's queue. If GitHub has not confirmed an idle runner's removal after 5 minutes, sand stops waiting for it and leaves it to the shutdown before the restart.

Once nothing runs, sand checks the file once more, stops its VMs as a shutdown would and restarts itself with the same process ID. If the file goes back to the running config or turns invalid before then, sand calls the reload off and serves as before, without a restart.

The log says when sand sees a change and what it changes, how many jobs it still waits for (at most once a minute), and when it restarts or calls the reload off. SIGTERM still stops sand at once during the drain, and SIGINT or SIGUSR1 turns it into a [drain to a stop](#draining-to-a-stop).

## Draining to a stop

The README's [Draining to a stop](../README.md#draining-to-a-stop) compares the ways to end a running sand. This section covers how a stop now ends jobs and how the drain behaves.

### Stopping now

A stop now tells the runner of every VM that is running a job to stop, all at the same moment, by sending `Runner.Listener` SIGINT over SSH (`pkill -INT -x Runner.Listener`). The runner cancels the running step, skips the steps after it, writes `The runner has received a shutdown signal` into the job's log and reports the job as failed. The message is the runner's own, so sand cannot choose its words. sand waits up to 25 seconds for those reports, and then gives each VM at most 10 seconds to shut down, so that the whole stop fits in 45 seconds.

Some jobs are still lost, and GitHub fails them about ten minutes later: a job whose runner has not reported it within 25 seconds, a job in a guest without `pkill`, and a job that a warm runner took in the instant before the stop, before it logged `Running job`. One more signal during the wait exits at once and leaves the VMs running, and the runners that were told go on reporting their jobs in them.

### The drain

The drain is the reload's own. sand takes no new jobs, so queued jobs stay in GitHub's queue, removes idle runners from GitHub, removes VMs that are still booting as a reload does, and lets running jobs finish. If GitHub has not confirmed an idle runner's removal after 5 minutes, sand stops waiting for it. Once nothing runs, sand stops its VMs as a shutdown would.

While sand drains to a stop, it does not reload. It logs and ignores a SIGHUP, and with `--watch-config` it logs a changed config once without applying it, so the next start reads it. A SIGUSR1 or SIGINT during a reload takes over that reload's drain, and the reload is dropped. A SIGUSR1 or SIGINT that comes in the last instant before a reload replaces the process can be lost, so if no `drain to stop` line follows a SIGUSR1, send it again.

From a terminal, sand then exits. Without a terminal, as under launchd, it holds no VM, runner or lock, logs once an hour that it waits, and stays until SIGINT or SIGTERM ends it, because launchd starts a job whose `KeepAlive` is true again whenever it exits.

### The request file

sand writes `~/.local/state/sand/drain-to-stop` as soon as SIGUSR1 or SIGINT comes. A sand that starts while the file is there, including one started by a reload, drains to a stop at once and serves nothing, so a crash, a kill, a restart of the launchd job or a reboot, during the drain or after it, cannot put the host back into service. A sand started from a terminal was started by hand, so it deletes the file and serves, and it also deletes the file when it exits, whether its drain ended or a second Control-C, a SIGTERM or a SIGQUIT ended it first.

### Log lines

Every line about the drain starts with `drain to stop`: `drain to stop: started by SIGUSR1` when it starts (or `started by SIGINT`, which adds that a second Control-C stops now, or `started by the request an earlier sand left`), `drain to stop waiting for N running jobs` at most once a minute, and `drain to stop: done; the VMs are stopped` at the end. When something that can still hold a job stays, the last line names it instead: a VM that still runs, such as a warm VM that a reload's restart left to this sand, or a runner that the state file still records, such as one whose GitHub App the config no longer names. If the VMs do not stop within 45 seconds, sand logs `drain to stop: incomplete`.

## Image pulls and macOS slots

Runners that share an image share one pull schedule, and the most frequent `refresh` among them wins. `sand prepare` only pulls images that are missing, and like `sand run` it starts no pull that would leave less than `host.disk.reserve` free; it leaves that image out with the reason instead of waiting, pulls the rest and exits 75. `sand run --dry-run`, the upstream project's name for it, still works and logs that it is now `sand prepare --no-tool-caches`.

More than two warm VMs that are known to boot macOS, from `vm.guest` or from Tart's copy of the image, is an error. `sand validate` and `sand doctor` report it, `sand run` and `sand prepare` refuse to start, and a reload refuses the config. When the count passes two only because sand cannot tell some guests yet, which counts each of them as macOS, it is a warning that asks you to set `vm.guest`. A config that only warned at its first start, before its images were pulled, is refused at a later start once sand can tell that they boot macOS. So is a config where the warm macOS VMs take both slots while on-demand macOS runners are configured, since those never boot while the warm VMs run.

A warm VM whose guest sand could not tell at the start waits for a free slot when it turns out to boot macOS and both slots are taken. A VM whose image still has to be pulled joins that line only once the pull is done, because only then can sand tell which guest it boots, and a VM whose guest sand still cannot tell after the pull counts as macOS. Each VM keeps its slot until it stops, so a waiting VM starts only after one of the others ends. On-demand VMs share whatever slots the warm ones leave free.

## Runner registration

By default, each VM registers a single-use just-in-time runner, so the VM never gets a registration token, and sand removes the runner when it removes the VM. A runner of a type is named `<type>-<5 hex characters>`, or after the type's `runnerName` when it sets one, and carries the labels `self-hosted`, the OS, the architecture, `sand`, the type name and any `extraLabels`. `runnerName` changes only the name, so Macs that share a config can tell their runners apart in GitHub's settings, for example with `@RUNNER_PREFIX@` in it on an EC2 Mac.

A `github` entry whose routes all keep their VMs warm can set `registration: token` instead. Its VMs then register with `config.sh` and a reusable registration token, and `sand validate` warns about it. A route that boots VMs on demand needs the default, `jit`. An `overrides` line can set `registration` for its own VMs: `token` on a line that keeps every VM warm, so that a runner that registers with a token can sit beside an on-demand type of the same entry and App, or `jit` on a line of an entry set to `token`. The entry's rule then counts only the routes whose line sets no `registration`.

`runnerGroup` applies only to runners that register in an organization. `sand validate` refuses it on a `github` entry or `overrides` line that covers only repositories. In an entry or line that covers both, the repository runners join each repository's default group. An organization's default group is open to every private repository in the organization unless an owner restricts it, and public repositories are left out by default.

## GitHub Enterprise

`serverUrl` is the instance's web URL without a path, such as `https://github.example.com` or `https://example.ghe.com`, and sand works out the API address from it. Whatever server a route serves, sand looks up the newest Actions runner on api.github.com and downloads it from github.com, so the Mac needs to reach both. If the instance uses a private CA, both the Mac's System keychain and the VM image need to trust it.

## VM names

A warm VM of a runner type is named `<type>-warm<n>`, numbered from 1 for each type across the whole file, so `--only` never renumbers it. An on-demand VM is named `<type>-od<n>`. `sand destroy` removes these VMs, and `sand validate` refuses another name that could clash with them, such as a local source VM called `macos-26-od1`.

## On-demand runners

The README's [On-demand runners](../README.md#on-demand-runners) section gives the settings. This section says how sand uses them.

### Which job gets a VM

sand reads each server's queue at most every `pollInterval`, and gives each queued job to the one route whose labels include all of the job's labels. The idle or booting sand runners of that route take the oldest jobs first. A job that is left over gets a VM if its route has room under every cap that applies, a macOS slot is free when it needs one, its VM's memory and cores fit beside the VMs already running, and the disk keeps its reserve. Memory and cores go to the oldest waiting job first. When several routes wait for one slot, the route whose oldest job has waited longest gets it. Just before it boots a VM, sand reads the job again and boots only if the job is still queued. sand logs every boot, stop and waiting job with its reason.

An organization or repository can be listed in more than one `github` entry on a server, so that another entry keeps warm runners there, but at most one of them may boot VMs on demand for it. sand reads each App's queue on its own and counts only that App's runners as the ones that serve it, so beside the entry that boots on demand, another entry may list the target only with the same App. An organization that one App's entry lists counts as listing each of its repositories that an entry of another App lists, since that App's queue gives their jobs to the organization. A job whose labels fit routes of several entries goes to the one with the fewest labels, then the type listed first, then the route that boots on demand, and an idle warm runner of another of those routes still takes it first. `sand validate` shows each shared target and the entry that boots VMs for its jobs.

An on-demand VM boots only once its image is on the Mac, and an image that is already there can be used as soon as sand starts. sand pulls missing images one at a time, starting with the one a waiting job needs, so that job does not wait for images that no job has asked for yet.

### Host limits

Sizes take B, KB, MB, GB or TB, or the letter alone as in `15G`, in any case and with or without a space; KiB to TiB are binary for memory and disk alike, and 0 needs no unit. sand adds up the memory given to every VM it runs, times 1.05, and keeps the sum within the Mac's memory less what is in use outside its guests and less `host.memory.reserve`, and within `host.memory.use` when it is set. A VM's size is `vm.hardware.ramGb` when it is set, and otherwise the `memorySize` in the `config.json` that Tart keeps beside the pulled image, read again after every pull. The factor is a margin over the host memory a VM takes beyond its guest, which was within about 35 MiB for a macOS guest in testing.

At each boot sand reads the memory in use outside its guests: anonymous memory that is not purgeable, wired memory and the pages the compressor occupies, less the footprint of every VM process of this user that may be Tart's. File cache does not count, because macOS frees it when it needs to, so a render that reads footage holds nothing back. The figure includes macOS itself, other apps, and any host memory sand's VMs use beyond what their guests hold. The reserve comes on top of it, because macOS can start background work at any time. When the figure cannot be read, sand counts only what its guests are given.

An on-demand VM counts from the moment sand chooses it until Tart no longer lists it, at the size its route had then. A warm VM counts from the start, in config order, and keeps its memory between VMs, and a `script` entry's VMs count the same way, at the size of their runner type. A warm VM whose guest sand could not tell at the start, and that turns out to boot macOS while both slots are taken, counts only once it has a slot. A warm VM that does not fit waits for the ones before it, logs `waiting for memory`, and boots once they end; one that needs more than the whole budget boots nothing until a reload. A warm VM that fits the budget but not what is free now waits before its clone, logs `waiting before boot`, and reads the figure again every 15 seconds. A VM kept from before a restart counts at the size in its own `config.json`, so a reload never stops a running VM for memory. A running Tart VM that sand did not start counts against on-demand VMs only. A tool cache builder counts as a VM of the runner it boots from, as the section [Where a build takes its VM](#where-a-build-takes-its-vm) says.

The oldest job that waits only for memory or cores, and would fit once the on-demand VMs end, keeps every younger job from booting. A job that only less use outside sand's guests would let fit holds nobody back. Idle on-demand runners of other routes are stopped for the oldest job after one minute, one per pass, when together they free enough. Until a warm VM's size is known, which without `ramGb` is once its image is pulled, on-demand VMs wait, unless the pull fails. An image that has left Tart's cache is pulled again, and one whose `config.json` gives no size boots nothing, with a reason that names the file.

Cores count only when `host.cores` sets `use` or `reserve`, at `vm.hardware.cpuCores` or the image's `cpuCount`, on the same rules as memory. sand does not watch the Mac's load, because cores shared with other work slow a job down but never make it fail.

sand boots nothing, warm or on demand, that would leave less than `host.disk.reserve` free on the volume of Tart's home, counting 1 GiB, which the log shows as 1.1 GB, for each boot until its runner, or a `script` entry's command, starts. The runner cache folder, `~/.cache/sand/actions-runner` unless `host.caches.runner` names another, needs the reserve on its own volume too. A first pull needs the same 1 GiB above the reserve, since an image's size is known only once it is pulled, and a refresh needs room for a second copy beside the cached one. A pull holds that room until it ends, so two pulls, or a pull and a boot, never count the same space. A pull that does not fit starts nothing and is no failure: a refresh keeps the cached image, and an on-demand VM whose image has left Tart's cache sends its job back to wait for the image. `host.disk.use` caps what sand takes as measured: Tart's cached images, the VMs it booted at what deleting them would free, and its runner and tool caches, with the downloads and the template of an image it builds. A guest can still fill its disk after it boots. sand deletes no image; Tart removes the least recently used cached images by itself when a pull or a clone needs the space.

`sand validate` and `sand doctor` only warn about these limits, and a reload or `sand run` is never refused over them.

### Removing runners

Each on-demand VM registers a just-in-time runner at the scope of the job it was booted for. A VM that takes no job is removed after its `idleTimeout`, or after one minute when another route waits for the slot it holds. To remove a runner, sand deletes its registration first and stops the VM only once GitHub agrees. If GitHub answers that the runner is running a job, the VM keeps running until the job ends.

### Backoffs

Some queued jobs cannot start yet, for example the held legs of a matrix with `max-parallel`. A VM booted for such a job is removed idle, and each such boot delays the next boot for the same labels on that route by one minute, doubling up to ten minutes, until a runner of that route finishes a job. A type whose VMs fail to boot, or whose registration fails at a scope, backs off from 10 seconds, doubling up to five minutes, while the slot goes to the next route. A type that keeps failing is [parked](#parked-runner-types).

### The state file

sand records every on-demand VM in `~/.local/state/sand/on-demand.json` before it creates it, and only one `sand run` with on-demand routes can use that file at a time.

At start, sand removes the registration and then the VM of every recorded runner, while the warm runners start at once. A recorded VM whose runner may still be running a job is kept, and it holds its slot until GitHub lets sand delete the registration. `sand destroy` does the same for every record, and exits 1 if a record stays or another `sand run` holds the file. If the file cannot be read, a `sand run` with on-demand routes refuses to start, says how to recover, and exits 78.

A recorded runner may belong to an App that none of the served routes use, for example after `--only` or a change to the config. So when sand serves on-demand routes or finds runners that an earlier run recorded, it also loads the keys of the config's other Apps. `sand destroy` loads an App's key only when it asks GitHub about one of that App's runners. A key that cannot be loaded this way is only logged, and sand keeps the records of that App's runners until it can load the key.

### Shutdown

On shutdown, sand tells the runner of every on-demand VM that is running a job to stop, deletes the registration of every idle runner, and then stops every VM. A job that the runner reports within 25 seconds fails at once with the runner's message, and sand then tries once to delete that runner. Otherwise the job is lost. GitHub refuses to delete a runner while it believes the runner has a job, so that runner stays listed as offline and busy until GitHub fails the job. sand keeps the runner in its record, asks again after its next start until GitHub agrees, and logs `deleted runner` when it has. `sand destroy` removes such a runner the same way.

## Warm runners after a kill

sand records each warm runner in `~/.local/state/sand/warm/` before it registers it. If sand is killed or crashes while a warm runner is running a job, the next start waits for that job instead of replacing the VM at once. It logs `waiting for runner <name> in leftover VM <vm> to finish its job before booting a new VM`, asks GitHub to delete the runner every 30 seconds, and boots the new VM once the runner is gone or the old VM has stopped. A leftover VM never takes another job. An idle leftover runner is deleted before its VM stops, but, as with the on-demand cleanup, a job that GitHub hands it just before that delete is lost.

A drain to a stop waits for such a job as for any other, with no time limit, and a reload leaves the VM to the restarted sand. A stop now stops it like any other VM and exits as for a job it cut off, since sand cannot tell that runner to stop. Each VM name's records belong to the `sand run` that uses the name, so two warm-only `sand run` processes on one Mac still work if their VM names differ. Records of a name that the config no longer uses are settled by the next `sand run` whose config names their App. `sand destroy` keeps a warm VM whose runner is busy, and a warm VM that a running `sand run` holds from before its first clone, names each one it keeps, and exits 1.

## Parked runner types

A runner type whose own VMs fail three times in a row, with none of them listening in between, is parked: it boots nothing more, warm or on demand, until the config is reloaded with `pkill -HUP -x sand` or sand restarts. Its warm VMs give back their macOS slots and the memory, cores and disk they held, so other types can use them, and its jobs wait in GitHub's queue with the reason in the log. `sand doctor` lists what is parked. If a VM that was already booting listens after all, the park ends at once.

Only a failure from the clone on counts, such as no IP address, SSH that never becomes ready, a failed `preRun` or a runner that cannot be downloaded. A failed image pull, a refused registration, a host limit that does not fit, a drain or a stop never counts, so an outage of the registry or of GitHub keeps its backoff and never parks a type. Nor does a boot that Apple's limit of running macOS VMs refuses while a tool cache build is suspended and the other macOS VMs leave a slot free: sand stops that build part way, as the tool cache section says, and the VM boots again after the usual backoff. With `runnerCache: false`, a VM that cannot reach github.com for the runner is such an outage, while a download whose digest differs or that does not unpack counts. A VM that comes up without its tool cache disk, or with the runner copied in rather than linked, has not failed. Nothing a VM does after it listened counts either. A runner whose `run.sh` ends before it prints `Listening for Jobs` counts toward its type on that server only, so one server cannot park the type on another. An on-demand runner that sand removes idle without that line only backs off.

| Setting | Description | Default |
| --- | --- | --- |
| `parkAfter` | How many failed VMs in a row park the type, or `never`. | `3` |
| `parkFor` | How long a park lasts: `reload`, or an interval such as `30m`, after which the type boots again and its next failure parks it again. | `reload` |

Both go in `defaults` or on a runner type. A server or an `overrides` line takes neither, since the keys belong to the type and apply on every server that offers it. A `runners` entry is parked on its own and takes both keys, and a `script` entry is parked on its own by its runner type's. They apply to a loop with `stopAfter` as to any other, and [Stopping after a number of runs](#stopping-after-a-number-of-runs) says when sand exits instead of waiting for a reload.

## Script entries

The README's [Agents of other CI systems](../README.md#agents-of-other-ci-systems) section shows a `script` entry. This section says what sand does with one.

### What a run is

Each VM of an entry boots from its runner type and runs the type's `preRun`, then the entry's `run` with `/bin/bash -lc` over SSH, then the type's `postRun`. sand then deletes the VM and boots the next one at once. `SAND_VM_NAME` holds the VM's name, such as `buildkite-1`. The type's health check runs while the command runs and stops when it exits. The command's exit already ends the VM, so a check that looks for the agent's process adds nothing and can fail just as a clean run ends. When `defaults` has a check that looks for the Actions runner, give a type made for an agent `echo healthcheck` instead. A server offers the type only when its `offers` lists it, so that a job for `[self-hosted, macOS]` never lands on a VM made for the agent, and `sand validate` notes each such type in an `[info]` line. A type that only script entries use installs no Actions runner, so `sand validate` and `sand doctor` leave it out of their runner cache checks. The type's `extraLabels`, `maxRunners` and `idleTimeout` do not apply to script VMs, which never register with GitHub, and the two macOS slots and the `host` limits are the only caps that they share with GitHub VMs. A type whose `vm` takes a tool cache gives its script VMs the clone and the guest step as well.

Every Mac with the same config gives its VMs the same names, so an agent named only after `SAND_VM_NAME` has the same name on every host. Give each Mac's entry a name of its own, or on an EC2 Mac put `@RUNNER_PREFIX@` in it, which the setup replaces with the host's prefix.

### Failures and backoff

A command that exits non-zero, or a `preRun` or `postRun` that fails, replaces the VM after a backoff that starts at 1 second and doubles up to 60 seconds while the same failure repeats. A clean run resets it. A command that exits 0 is replaced at once, so an agent that exits at once every time loops as fast as sand can clone and boot a VM. Keep an agent's idle timeout, such as Buildkite's `--disconnect-after-idle-timeout`, at a few minutes or more, or leave it out. Whether a failed CI job makes the agent exit non-zero depends on the agent.

A script entry is [parked](#parked-runner-types) on its own by its runner type's `parkAfter` and `parkFor`, and its VM counts as working once its command exits 0 or the type's health check passes while it runs.

### Secrets

Each secret is read on the Mac when sand starts and again each time sand checks a config, after the file changes or on SIGHUP, so either picks up a rotated token. A `command` runs as `privateKeyCommand` does, without a shell and with the same time limit. Trailing line ends are dropped, and a value that is then empty or still holds a line break stops the start with 78, or refuses the reload.

A changed config that needs no reload puts the values its check read in place of the ones in use, and logs `loaded a new value from` with the secret's setting and its entry, never the value, for each one that changed. The next VM of the entry gets the new value, and a command that already runs keeps the one it started with. A secret that can no longer be read refuses the change as it refuses a reload, and sand serves on with the values it has.

sand writes the values to the standard input of `ssh`, one per line, and a few lines that it puts before `run` read them into exported variables, so no value appears in a command line on the Mac or in the guest. The command finds its standard input at its end. sand redacts the values in the output and errors of the command that it logs, and `sand doctor` prints only each value's length.

> [!WARNING]
> Each value is in the environment of the agent, where a job that runs as the same user can read it. Give the agent a token that can do as little as possible, such as a Buildkite agent token of a cluster that holds only this pool's queue, or a registration that lasts for one job.

### Stopping after a number of runs

`stopAfter` on a runner type counts the finished runs of all the type's warm VMs together, those of its script entries and of any warm route. A run is one VM whose command exited cleanly, not one job, so an agent that exits after its idle timeout counts too. Each VM claims a run before it boots, so with `warm: 2` and `stopAfter: 5` exactly five runs start, and a VM that finds none left ends at once and frees its slot and the memory and cores it held back.

A run that ends early is not counted: when the VM gets no IP address, SSH never becomes ready, a health check fails or a stage exits non-zero, sand replaces the VM after the restart backoff and tries the run again. Such a failure counts toward the unit's park as it would without `stopAfter`, so a unit whose VMs keep failing parks after `parkAfter` of them, and with `parkAfter: never` its run is tried again for as long as it fails, which `sand validate` warns about. Once every loop has ended and nothing else is served, sand exits 0, and with on-demand routes of other types it keeps serving them.

A loop stops short of its runs when its unit is parked until a reload, after failed runs or because its VM needs more memory or cores than this Mac gives guests, or a disk that Tart refuses. If every warm loop sand serves has a `stopAfter` and nothing boots on demand, nothing else would end that wait, so once every other loop has ended, sand exits 1 with one line that names each such unit and why. A unit whose other loops used up its runs counts as finished, and sand then exits 0. A unit parked with `parkFor` boots again when its park ends, and sand keeps running until then. With a warm loop that has no `stopAfter`, or an on-demand route, sand keeps serving, and the loop waits for a reload or a restart as a service would. A reload that fixes the unit must start while another loop still has runs left: one that starts during the last of them is dropped when that run ends, and sand exits 1.

A reload keeps the count, a change that applies without one leaves it as it is, and renaming the type starts it again. A restart does not keep it. The launch agent of _Running sand when you sign in_ leaves sand stopped after exit 0 but starts it again after exit 1, and the launchd job of _Running sand at boot_ starts it again whatever its exit status, each time with a count of 0. So `stopAfter` limits one sand process, not a host. After sand exits 1 for a parked unit, each start runs the units that had finished all over again, from a count of 0, before the unit parks again, and this repeats until the config changes. launchd starts sand at most once every 30 seconds, so each round lasts as long as those runs take, and at least 30 seconds.

`sand validate` refuses `stopAfter` on a type that a server boots on demand, because GitHub picks which VM takes each job. A server offers every type that no script entry uses unless its `offers` lists some, and a script entry's type only when `offers` lists it, so keep the type out of each server's `offers`.

### Drains, reloads and stops

When a drain to a stop or a reload begins while the command runs, sand runs the entry's `drain` command in the VM. It runs it again every 5 seconds, each time for at most 30 seconds, until it exits 0, because the agent may still be starting. So the command must exit non-zero when it finds nothing to tell, as `pkill` does. After it exits 0, the command's exit is neither a run nor a failure, whatever its status, so a job that the agent finishes then is not counted. When the reload is called off, sand stops running the `drain` command, but one that already exited 0 has told the agent to finish, so its VM still ends that way and a new one boots in its place. Without `drain`, the drain waits for the command to exit by itself, and an idle agent without an idle timeout holds it up for good.

Buildkite runs each job in a child process of the same program, which a SIGTERM cancels, so the example's `drain` signals only the process whose command line starts with `buildkite-agent start`, and its `run` starts the agent with `exec` so that it has that command line.

A stop now sends the command no signal. A running command counts as a running job, so sand stops the VM and exits 128 + N even when the agent was idle, and the other CI system handles the lost job by its own rules. After a kill, the next start deletes a leftover script VM at once, which cuts off its job, because sand keeps no record of what runs in it.

### The agent's side

These steps set up the README's Buildkite example, which is the recommended path:

1. In a Buildkite cluster, create a queue for the pool, such as `mac`, and an agent token for the cluster. Save the token on the Mac as `~/.config/sand/buildkite-token` with mode 600.
2. Build a VM image with `buildkite-agent` installed and its service off, following Buildkite's install page for [macOS](https://buildkite.com/docs/agent/self-hosted/install/macos) or [Ubuntu](https://buildkite.com/docs/agent/self-hosted/install/ubuntu). Skip the step that writes the token into `buildkite-agent.cfg`, so that the image holds no token. sand passes it as `BUILDKITE_AGENT_TOKEN`, which the agent takes in place of the file's placeholder. `--disconnect-after-job` makes the agent take exactly one job and exit, and the agent needs `--build-path` unless its configuration file in the image sets one.
3. Point the pipeline's steps at the queue with `agents: { queue: mac }`.

If you would rather use GitLab, `gitlab-runner run-single --executor shell --max-builds 1` runs one job and exits, as the [GitLab Runner commands page](https://docs.gitlab.com/runner/commands/) says. This example has no `drain`, so add `--wait-timeout` with a few minutes, after which an idle runner exits by itself and lets a drain or reload go on. Pass the URL and the runner authentication token in the environment variables that `gitlab-runner run-single --help` names, not with `-t`, which would put the token in the guest's process list.

Other agents with a one-job mode fit the same way, such as CircleCI's machine runner with `CIRCLECI_RUNNER_MODE=single-task` and Woodpecker's agent with `WOODPECKER_AGENT_SINGLE_WORKFLOW=true`. A Jenkins or TeamCity agent takes build after build and never exits by itself, so sand would never replace its VM.

## Checking the job queue

`sand doctor --jobs` reads the queue of every server and App that a `github` entry names. Apart from the installation token that every sand run requests, the check sends only GET requests.

The check fails when a server cannot be reached, the App is not installed on a target, an installation is suspended or lacks a permission, GitHub asks sand to wait, a watched repository cannot be read, or a route names a runner group that does not exist. Next to each installation's permissions, the check prints the runner groups that the routes use.

For the warning about a slow round, the check works out how many polls at the server's `pollInterval` it takes to read every watched repository once, and warns when that comes to more than five minutes. Narrowing the App's repository selection shortens the round.

When a `sand run` has left a state file on this Mac, the check also prints its recorded on-demand runners, boot delays and backoffs, and adds to a job's line what holds its boot back. Delays and backoffs matter only while that `sand run` is running, so when it has stopped, the check says so and leaves them out.

## Sharing the unpacked runner

The README's [Sharing the unpacked runner](../README.md#sharing-the-unpacked-runner) section gives the setting. With `vm.runnerCache: linked`, the default, sand unpacks each verified runner archive once on the Mac, next to the archive in `host.caches.runner`, into a folder named after the archive's SHA-256, and shares that folder only once it is complete. It attaches the folder of the VM's version and platform when it starts the VM, and the guest puts the runner together in `~/actions-runner` on its own disk. Registration, `run.sh` and the health check stay as they are.

The guest copies the runner's top-level files and builds a real `bin` folder, in which `Runner.Listener`, `Runner.Worker` and `Runner.PluginHost` are copied with their `.dll`, `.deps.json` and `.runtimeconfig.json`, and every other file is a link into the share. `externals` is a link. `bin` has to be a real folder, because the runner takes its root folder from where `bin` really is and writes its log folder, its `run-helper.sh` and its registration there.

### Its own tag, and the fallback

The share is a virtio-fs device of its own, with the tag `sand-actions-runner`, in both guests. sand mounts it over SSH and knows at once from the exit code whether that worked: a macOS guest mounts it read-only with `mount_virtiofs -r` at `~/.sand/runner-cache`, with `sudo` only when the plain mount is refused, and a Linux guest mounts it with `sudo -n mount -t virtiofs -o ro` at `/mnt/sand-actions-runner`. Tart attaches it read-only on the Mac's side, and the guest's own read-only flag is a second layer. A `preRun` that mounts `com.apple.virtio-fs.automount` for your own folders sees them as before.

When a guest cannot use it, sand tries, in order:
- the shared folder on Tart's default tag, which a macOS guest mounts by itself under `/Volumes/My Shared Files` and which sand waits up to 30 seconds for, but only for a macOS image that needed root for the own tag and only for a VM without a writable `vm.mounts` folder, since there the runner would share a device with that folder;
- the copy, which is always there, so a VM is never left without a runner.

sand remembers per image, in `~/.local/state/sand/images/`, only what the image causes: a macOS image where `mount_virtiofs` needs root without passwordless `sudo` or is missing, or a Linux image without passwordless `sudo`, and only after two boots in a row failed the same way. A device the guest does not see at all is a fault on the Mac's side and is never remembered. sand tries the own tag again when the image changes, when sand changes, and a week later. Each line about this in the log starts with `runner cache:`.

### What a job can change

The share holds only the unpacked runner of one version and platform, and none of the archives or anything else in `host.caches.runner`. Tart attaches it read-only on the Mac's side. In testing, writing to it failed with "Operation not permitted" in both guests, even though the Linux mount reported `rw`; that was with the macOS share still on the default tag, and the same check on the macOS own tag has not run yet. A writable `vm.mounts` folder that contains the cache, or sits inside it, would undo this, so `sand validate` refuses one. It also refuses a `host.caches.runner` that contains `:`, which `tart run --dir` reads as a separator, and a `vm.mounts` entry named `sand-actions-runner`.

An unpacked runner stays while a VM that booted with it still exists, also across a reload or a restart: sand keeps a file per VM in `~/.local/state/sand/runner-trees/` that names its tree.

### What testing measured

In testing on a Mac with 8 cores and 24 GB of memory, a macOS guest took about 50 seconds from SSH being ready to a listening runner without the share, and about 20 seconds with it, on the default tag. A Linux guest took about 8 seconds without the share and about 3 with it. Mounting the own tag took well under a second. Each unpacked runner took about 450 MB for macOS and 470 MB for Linux, so with the three versions that sand keeps for each platform, the share adds about 1.4 GB per platform to the archives.

## SSH host keys and logins

The README's [SSH host keys and logins](../README.md#ssh-host-keys-and-logins) section gives the settings. With `verify: auto` or `required`, sand does this before it opens any SSH connection to a new VM, warm or on demand:

1. It runs `tart exec <vm> true` until it succeeds, for up to `vm.ssh.agentTimeout`, which defaults to `2m` and is written like the other intervals or as a number of seconds. `tart exec` runs a command in the guest through the guest agent.
2. It runs a fixed script through `tart exec` that uses `sudo -n` to make a new ed25519 host key under another name, move it over the image's ed25519 key in one rename, remove the image's other host keys, restart sshd on Linux and print the new public key. sand writes that key into a known-hosts file of this VM alone, under `HostKeyAlias=sand-<vm>`, so that the pin still holds when the VM gets a new address. It connects with `StrictHostKeyChecking=yes`, `HostKeyAlgorithms=ssh-ed25519`, `GlobalKnownHostsFile=/dev/null`, `UpdateHostKeys=no` and `CheckHostIP=no`.
3. It makes an ed25519 key pair for the VM on the Mac, and passes the public key to a second fixed script through `tart exec -i` on standard input, never on its command line, because the agent logs the command line of everything it runs. The script adds the key to the `authorized_keys` of `vm.ssh.user` and checks with `sshd -T` that sshd accepts keys from that file. Only then does it write `/etc/ssh/sshd_config.d/00-sand.conf` with `PasswordAuthentication no` and `KbdInteractiveAuthentication no`. sshd takes the first value it reads for each setting and reads included files in lexical order, so this file comes before an image's own, such as the `50-cloud-init.conf` that cloud-init writes. The script then asks `sshd -T -C user=<vm.ssh.user>,host=sand,addr=192.0.2.1` for the settings that apply to that user and fails when password login is still on, so a `Match` block for an address or a host name is checked only against that placeholder address. On Linux, it restarts sshd as its last step. When the drop-in cannot be written or sshd does not apply it, the script takes it out again, so the fallback finds password login as the image left it.
4. From then on, every `ssh` and `scp` to that VM, including `preRun`, `postRun`, the health check, the runner copy and the runner itself, logs in only with the VM's own key (`IdentitiesOnly=yes`, `IdentityAgent=none`, `PreferredAuthentications=publickey`, `PasswordAuthentication=no` and `BatchMode=yes`), and no password is passed to ssh.

### When a step fails

Each of the two scripts also has to finish within `agentTimeout`. Under `auto`, when the agent does not answer in time, the Mac's Tart has no `tart exec`, the agent's user cannot run `sudo` without a password, or a script fails with its own exit code, sand logs one warning that says which step was skipped and why, and names the image when the agent did not answer. It then runs the VM with `vm.ssh.password` and no host key check. When the agent did not answer, sand first asks Tart whether the VM is running, and when Tart does not say so, it removes the VM with one error line under `auto` too, because the address it has may then be left over from an earlier VM. A script that runs out of time, ends without its own exit code, leaves sshd not restarted, or whose login key step exits without saying it finished, may have left the guest half changed and already refusing the password. sand removes that VM even under `auto`, with one error line, and boots the next one after the usual backoff. A VM whose host key does not match the pin is never retried either: sand logs an error, removes the VM and boots the next one after the backoff.

When `tart run` ends while sand waits for the agent, a script or SSH, sand stops waiting at once and logs Tart's words. An address counts only while `tart run` is going, because a clone keeps its image's MAC address and `tart ip` can answer from a lease that an earlier VM of the image left.

With `required`, a VM that cannot be verified is removed with one error line, and the next boot waits for the restart backoff of a warm runner or the backoff of its runner type. `vm.ssh.password` may then be empty. With `off`, sand never runs `tart exec`. With `auto` or `required`, `vm.ssh.user` has to be a plain user name (letters, digits, `.`, `_` and `-`, starting with a letter or `_`), because sand passes it to the guest.

### Where the keys are kept

sand keeps each VM's known-hosts file and key pair in `~/.local/state/sand/ssh/<pid>-<start time>/<vm>`, in folders that only your user can open. A VM name with characters other than letters, digits, `.`, `_` and `-` has them replaced and a short hash of the name added, so two runners never share a folder. The private key never leaves the Mac. A VM's folder goes when the VM is destroyed, and at start sand removes its own folder and those of sand processes that no longer run. The start time in the name tells a killed sand from a later process that was given the same pid.

`sand doctor` reads `tart --version` when an entry uses `auto` or `required`, because `tart exec` came in Tart 2.27.0 and only 2.27.3 stopped ending every call after one second. An older Tart is a warning for `auto` and an error for `required`.

### What an image needs

- The Tart guest agent serving `tart exec` at boot. The Cirrus Labs Linux images run it as a systemd service as `admin`. The macOS base images run it as a global launch agent, which launchd starts only in a user's session, so a macOS image also needs automatic login, which those images set up. The vanilla macOS images have no agent, so `auto` falls back for them.
- An agent user with passwordless `sudo` that is also `vm.ssh.user`, as `admin` is on the Cirrus Labs images.
- `ssh-keygen`, and an sshd that reads `/etc/ssh/sshd_config.d/*.conf` before its own settings.

When the agent answers, every VM gets a fresh host key and has password login turned off, so a job that logs into its own VM with the image's password, or reads the image's host key, no longer can.

### What it does not close

- Before the setup turns password login off, anything that can reach the VM can log in with the image's password, so a neighbour that is fast enough gets root in that VM for its whole life on the Cirrus Labs images. The setup does not undo such a login: the login key is added next to any key already in `authorized_keys`, and root can change `sudoers`, sshd or the agent.
- Anything that answers on a verified VM's address with another host key makes sand remove that VM, and nothing is sent to it. When that happens during a job, sand opens no new connection to the VM, but removes it only once GitHub lets its runner go.
- sand does not control whether one VM reaches another's SSH port on Tart's default network, and the hardening page's [Tart's default network](guest-host-isolation.md#tarts-default-network) section says what testing found. Softnet keeps a VM away from other VMs and from private addresses, which narrows the window above and the fallback of an image without the agent, but it does not prove which machine answers.
- With Softnet, sand asks the guest agent for the VM's address, so a job with `sudo` controls the address that sand connects to. With a pinned host key, that job can only end its own VM. With `verify: off`, or after an `auto` fallback, sand sends `vm.ssh.password` to whatever address the guest names.

## Softnet rules

When `softnetBlockHost` is on, sand puts its built-in rules in front of your `softnetAllow` and `softnetBlock` entries, and passes an entry that matches a built-in one only once. When none of your entries has a direction, sand puts `out` in front of each, so that they keep the meaning they had before the built-in rules switched Softnet to its stateful mode. sand logs the lists it passes for each Softnet VM. [Hardening a sand host](guest-host-isolation.md) lists the built-in rules and explains how Softnet ranks them.

## The tool cache disk

The README's [Tool cache disk](../README.md#tool-cache-disk) section gives the setting. Each cache is an entry of the top-level `toolCaches` map, keyed by its name, and `vm.toolCaches` in `defaults.vm`, a runner type's `vm` or a `runners` entry lists the caches its VMs take, at most 4. Like every other `vm` key, a list replaces the defaults one as a whole, and `[]` takes none. `github` is built in: GitHub's own list, which every runner type takes unless its list names others, and `github: false` turns it off. A VM attaches every cache it takes, in its list's order. sand builds each cache's image at `<host.caches.tools>/<name>/macos-arm64.img`, as the section [Building the image](#building-the-image) says, and a cache with `image` set is used as it is.

`sand validate` refuses an empty image path, a path with a `:` in it, a directory, an image inside a writable `vm.mounts` folder of any VM, an unknown or repeated name in a list, and a cache that holds nothing. A hand-made image that does not exist yet is only a warning. `sand doctor` says for each image whether it exists and whether it can be cloned to where the clones go, and warns when an image, or the template a build clones, cannot be a raw disk image with a partition map, from its size and the start of its GPT header. sand reads the guest's system from the VM's own Tart config, and treats a VM whose system it cannot tell as macOS.

### How a VM uses it

After Tart clones the VM and before it boots, sand clones each cache's image into the VM's own Tart folder, as `~/.tart/vms/<vm>/sand-tool-cache-<name>.<ext>` or under `TART_HOME`, with `clonefile`, and passes the clones as `--disk <clone>:sync=none` in the VM's order. A clone takes no space until something writes to it, and it works only on the same volume as the image. sand never falls back to a full copy. When a clone fails, the VM boots without that cache and with the others. When `tart run` ends with the disks attached before SSH answers, even after `tart ip` gave an address, sand starts the VM again without the clones Tart's words name, or without all of them when it names none, and, when that start gets an address and its `tart run` keeps going, leaves a named image off for an hour, or until the file changes or sand starts again. When Tart named none of several, later VMs attach one of those at a time until the one Tart refuses is found. A build that renames a new image into place is such a change, so the next VM tries the new image at once. sand makes each clone writable for its owner, so the image itself can be read-only. `tart delete` removes the VM's whole folder, so the clone goes with the VM however it ends.

A VM whose image is attached on this Mac, for example opened in Finder, boots without that cache, since its clone would copy a file the Mac is still writing. So does a VM whose image is not a whole number of 512-byte sectors, which cannot be a raw disk, a cache whose `env` holds the token from `host.caches.dotComTokenPath`, and a cache whose volume did not mount in an earlier VM of the same image, until that image, the cache image or the Mac's macOS changes. The default `github`, which a VM takes when its list names no caches, goes only to images whose earlier boots showed passwordless sudo and a disk that can grow, since with a cache disk attached sand grows the guest's disk in place of Tart's agent. sand tests for a lock on the file, and for an image it builds also asks `hdiutil info`, which counts as nothing attached when it does not answer within 10 seconds. While a built image does not exist yet, the log says whether it is being built.

Once SSH answers and before `preRun`, sand grows the guest's own disk: it finds the disk of the APFS store of `/`, repairs its partition map and grows the container into the space after it, as Tart's agent would without a second APFS disk. It needs passwordless sudo and the container as the last partition, and otherwise the guest keeps its image's disk size. Then sand runs one fixed script in the guest with the caches it attached. It waits up to 30 seconds in all for each volume at `/Volumes/SandToolCache-<name>`, only then tries `diskutil mount SandToolCache-<name>`, and checks that the volume's marker file names that cache when it names one. It uses the tool cache and action archive folders that the guest's bash login shell names (`RUNNER_TOOL_CACHE`, then `AGENT_TOOLSDIRECTORY`, and `ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`). When the shell names none, the script uses `/Users/runner/hostedtoolcache` and `/Users/runner/actionarchivecache`, or the home folder when `/Users/runner` does not exist, and appends the exports once to the first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` that exists. When a folder it needs is missing and the SSH user cannot make it, the script makes it with `sudo -n` and gives it to that user, and it never takes a folder that the image already has from its owner.

For every `<tool>/<version>` that a cache's lock file records, that the guest's macOS can run and that the guest's folder does not have, the script adds a link, and it does the same for each action archive. An image sand did not build has no lock file, so everything on it is linked. On a clash the image wins, then the cache listed first, so a second patch version of Node or Go sits next to the image's own. When several caches hold one action repository, the folder is a real one with a link per archive. The setup actions accept a version when `<tool>/<version>/<arch>` and the `<arch>.complete` file next to it exist, and they follow links. The runner copies an action's archive from `<folder>/<owner>_<repo>/<sha>.tar.gz` when it is there. Nothing in the cache ever fails a job: a missing volume, a disk without the marker file, or a folder that cannot be made or written to is one warning, the other caches are still linked, and the setup actions download as they would without it.

Under its own `# sand: tool cache env` line in the same login file, the script writes each cache's `env` as `export NAME='value'`, with `${volume}` as the cache's mount point, the first cache to set a name winning. A value under `${volume}` that leads out of the volume after following links is left out. Each command in `commands` is linked into `~/.sand/tool-cache-bin`, which loses its old links at every boot, once it leads to an executable file inside the volume, and the login file gets one more line that adds that folder at the end of PATH. A command an earlier cache gave is not added again, and one that an earlier PATH folder already holds is reported, since jobs run that one.

GitHub's macOS builds of Python install into `/Library/Frameworks/Python.framework/Versions/<x.y>`, and their tool cache entry only links into it. So the disk carries the framework too, and the script links `Python.framework` and `PythonT.framework`, and no other framework, into the guest's `/Library/Frameworks` with `sudo -n`, only the versions sand's own Python step installed, by the lock file. With several caches that hold Python, it makes a real framework folder and links each version from the first cache that has it. That needs passwordless `sudo` for the SSH user and a `/Users/runner` folder, because on macOS `setup-python` looks only in `/Users/runner/hostedtoolcache`. Without either, the script leaves Python out with a warning and links everything else. When the image has its own framework version of the same `x.y`, the image wins.

Ruby goes to `/Users/runner/hostedtoolcache/Ruby/<version>` whatever folder the login shell names, because GitHub's builds have that path compiled in and `ruby/setup-ruby` on macOS looks only there. Where `/Users/runner/hostedtoolcache/Ruby` is missing, the script makes it with `sudo -n`, and without sudo it leaves Ruby out with a warning. When the guest lacks a Homebrew formula that a version needs, the script warns and links the version anyway, since a download by `setup-ruby` would need the same formulas.

The log says what happened for each VM: `VM <vm> tool cache <name>: <clone> cloned from <image>` for each clone, `VM <vm> grew its disk` or `VM <vm> keeps its image's disk size`, `VM <vm> tool cache <name>: tools 1, python 1, frameworks 1, actions 1, kept 0, shadowed 0, failed 0` for each cache with a total and a `tool cache folders:` line next to them, and a warning that starts with `VM <vm> boots without the tool cache <name>` or `VM <vm> tool cache <name> is not available for this job` for each reason to go without one.

### Building the image

sand makes the image of every cache that does not set `image`. A build installs the tools GitHub caches on its own macOS runners, and the action archives it publishes, with the config's changes to that list. These keys go under `toolCaches.<name>`:

| Setting | Description | Default |
| --- | --- | --- |
| `from` | Where the list starts: `github` for GitHub's own, `github@<commit>` for GitHub's at a commit of `actions/runner-images`, or `none` for an empty one. | `github` for `github`, `none` for every other cache |
| `tools.add`, `tools.remove` | Version patterns, such as `3.12.*`, to add to the list or take out of it, for `python`, `node`, `go` and `ruby`. | None |
| `actions.add` | Actions to add, as `owner/repo@ref` or `owner/repo/path@ref`. | None |
| `actions.remove` | Repositories, as `owner/repo`, whose archives are left out. | None |
| `steps` | Setup actions, as `{ uses: owner/repo@ref, with: { ... } }`, that run in the builder for tools GitHub publishes no build for. Only JavaScript actions, on the runner's own Node; `with` takes no expressions and no credentials. | None |
| `script` | Shell commands that run in the builder after the steps, for anything the lists cannot say. Every job can read what they put on the image. | None |
| `refresh` | How often sand checks GitHub's list again, as an interval or `never`. | `7d` |
| `buildTimeout` | The longest a build may hold its place, from `10m` to `6h`, counted from the empty image to the rename while the builder runs, not while it is suspended. A job that needs the build's slot may wait this long when the build cannot be suspended. | `90m` |
| `env`, `commands` | What the cache gives jobs: variables, and single programs inside the volume. | None |

`host.caches.dotComTokenPath` names a file holding a github.com token, for an added action or a step's action that the runners' own hosts cannot read, and for a step input whose default is the workflow token, which gets it inside the builder. `sand validate` also refuses Java, a free-threaded Python, `refresh: always`, an image name with a part that sand uses for the files beside it, such as `.lock.json` or `.empty.`, a `remove` on a cache that starts empty, builder keys beside `image`, and `env` names that change how the runner, shells or other programs start. It warns when runners of several owners or hosts take a cache with `actions.add`.

#### When a build runs

sand decides from files alone, so a restart decides the same way and never rebuilds by itself. For each image it builds, it looks at the image and its lock file:

- No image: a build is due. Deleting the image is the way to ask for a rebuild.
- An image without a lock file was made by hand. sand uses it as it is and never builds over it.
- An image whose inode is not the one its lock file records was replaced by hand. sand treats it the same way.
- A lock file with another fingerprint means the config changed, and a build is due. The fingerprint covers `defaults`, the tool and action lists, the steps, the script, `env` for a cache with steps or a script, the platform and the builder's own revision, so a sand upgrade that changes the build steps rebuilds once.
- A served macOS version that the lock file does not list, or one it lists that is no longer served, makes sand resolve the list again on the host. A build is due only when that adds or drops a version or a toolset file. Otherwise the lock file only records the new versions, and the log says `<image>: macOS <major> is now served, which adds nothing to it`.
- Once `refresh` has passed since the last check, sand resolves GitHub's list on the host, with no slot and no VM. A build is due only when the result differs from the lock file. Otherwise only the check time moves. With `refresh: never`, only the first four rules apply.

A failed build waits 10 minutes, then 30 minutes, 1 hour, 3 hours and at most 6 hours before the next try. A build that fails four times at the same step with the same list stops retrying until GitHub's list or the config changes. A failed refresh check keeps the image in use and backs off the same way, and waits for GitHub's rate limit to reset when it has run out.

When another sand process wrote the lock file with other settings and still runs, this process uses the image and builds only once that one has stopped, so two configs never rebuild one image back and forth.

#### Where a build takes its VM

A Mac runs at most two macOS VMs, so the builder never runs as a third one. Everything that needs no VM happens first: resolving the list, checking free space, downloading and preparing the folder the builder reads. Only then does a build take a slot.

- A build never takes a warm runner's slot, idle or not: a slot stays owed to a warm runner from its first boot, between its VMs and through its backoffs.
- A build starts only when the Mac has been idle for 5 minutes, checked on every pass of the scheduler, and any break starts the 5 minutes again. Idle means: no queued job that sand could boot a macOS VM for, as a poll of each server no older than two poll intervals shows (a job of a [parked](#parked-runner-types) type, of a route this run does not serve or that sand refuses, of a route with only warm runners, of a route at its `maxRunners`, or one that no host limit could ever fit holds nothing back, and neither does the poll a server no longer needs while every route it serves is full); no macOS VM booting or registering; a slot that nobody holds, reserves or uses without sand knowing; and no other build or facts boot running. A config with no on-demand route checks the same every 5 seconds from its warm runners' phases. A build or facts boot that is due and cannot start says why in the log, once for each reason, naming the cache and what it waits for. The builder's base image is that of the first served macOS route, in config order, that takes the cache and runs the macOS version the build is made on: the newest served one for a cache with tools, since the builder runs every version it installs, and the oldest for a cache of only a script, since every newer macOS runs what it builds. An image whose facts say passwordless `sudo` works comes before one whose facts do not, and an image known to run another macOS version is never the base. The base image must already be on the Mac, so a build never pulls inside its slot, and the builder takes it as it is, without the pull its runners' `vm.source.refresh` asks for. A cache with a script is built again when the macOS version it is built on changes. The build also needs what a VM of that route would: its memory and cores beside the VMs already running and what is in use outside them. It needs room on disk for what it writes, which is the image it replaces or 20 GB for a first one, and the builder's memory, plus 10 GB or `host.disk.reserve` when that is larger, counted beside what boots and pulls under way were let in for and against `host.disk.use`, on Tart's volume and on that of `host.caches.tools` when it is another. It holds what it has not written yet until it ends, and while the disk is short the log says `tool cache build of <name> waits: <free> free on <volume>, and it needs <need>` once an hour.
- Before a cache's first build, sand needs the macOS version of each image that takes it, so that the first image holds what every served version calls for. An image no VM has booted yet gets a facts boot first, placed the same way as a build but without the 5 minutes, since it takes about a minute: a clone with no shares and no disks, the step every boot runs to read the macOS version and whether `sudo -n` works, then the clone is stopped and deleted. An image only warm runners serve gets none, since its runner's first boot finds the same out. The log says `facts boot of image <source>: macOS <version>, sudo <yes|no> (<s>s)`. A facts boot that fails is not tried again within the hour, and the build waits at most an hour for an image no facts boot can reach, then goes ahead with the versions sand knows. It needs the macOS version of at least one image it serves. A facts boot VM that a stopped sand left is deleted at the next start. With no cache keys, an image whose facts keep the default `github` off it does not count.
- A process runs one build at a time, and a lock in sand's state folder allows one build of an image across processes.
- When the served warm VMs that may boot macOS add up to two, no slot comes free while sand serves. For each cache those warm runners take that has no image, `sand validate`, `sand doctor` and `sand run`, at start and every 6 hours, warn that it cannot be built while sand serves this config and name the warm runners, and `sand run` fetches nothing for it. An image that is due for a rebuild that cannot happen gets a softer line with the reason: a changed config, a newly served macOS version, or a refresh that is due. All three work this out from the image, its lock file and the facts files, with no network.

#### Building with `sand prepare`

Every `sand run` holds `~/.local/state/sand/tool-cache/serve.lock` shared from before it boots anything until it exits, and keeps it across a reload's restart. A sand that has drained to a stop and waits to be stopped serves nothing, so it gives the lock back. `sand prepare` builds only when it can take that lock for itself, so it never builds beside a run of any config. Holding it, prepare cleans up what a stopped build left as a start of `sand run` does, gives each served image whose macOS version sand does not know a facts boot, then builds every image the config needs that is missing or due, one at a time, `github` first and then by name. A backoff does not hold a build back, since you asked for it, and a failure is still recorded for the next `sand run`. Before each facts boot and build it reads `tart list`, and starts nothing while two macOS VMs other than suspended ones run. It loads GitHub App keys only for caches with `actions.add` whose image is missing or due, whose actions it fetches from the runners' own servers. A pull that fails is counted and the other pulls and the builds still run. It ends with one line per image, a line for each one it left and why, and `prepare complete: <n> built, <n> up to date, <n> failed`, with `, <n> left` when it left any.

When a run holds the lock, prepare builds nothing and says, per cache, whether that run builds it at an idle moment or never can because its warm runners hold both slots. When another prepare holds it, prepare says so with that prepare's pid, builds nothing and exits 75. A `sand run` that starts while prepare builds boots nothing: it logs `sand prepare (pid <pid>) is building tool caches on this Mac; this run waits for the build it is running, then prepare stops`, holds `serve.want`, tries again every 10 seconds and says what prepare builds every 5 minutes. prepare sees that before its next facts boot or build, finishes the one it runs, and exits 75. A SIGINT or SIGTERM to prepare stops its build part way, as a stop of `sand run` does. A prepare that is killed leaves its attempt `running`, and the next start settles it as cancelled with no backoff, since a killed prepare is not a failed build. `sand doctor` names a prepare that builds now.

VMs that boot while no image exists run without the cache. VMs that boot during a rebuild get a clone of the old image, and running jobs keep the clones they have.

#### The build

1. sand resolves what to install, as the next section says, and checks that the image's volume has room for the downloads, four times their size for the volume, and 10 GB for the builder, or `host.disk.reserve` when that is larger.
2. It downloads every file into the cache's `downloads` folder, checks it, reads the minimum macOS of each Node, Go and Ruby build from its binary's `LC_BUILD_VERSION` while it streams the archive, and clones the files it needs into a private share folder with `plan.tsv`, `actions.tsv`, the SHA-256 of every file in the action archive folder it will lay out (`archives.sha256`, read from the archives on the Mac) and the SHA-256 of every file in the share (`files.sha256`). That folder is all the builder can read.
3. It makes the empty image with `diskutil image create blank --format RAW --size 64000000000 --volumeName SandToolCache-<name>`. The size is an exact byte count, since diskutil reads sizes in base ten, and the image is sparse. In testing, this also worked when sand ran as a launchd job with nobody signed in. When `<stem>.empty.<ext>` exists, sand clones that template instead and never runs diskutil.
4. It clones the builder from the runner's base image, with the runner's hardware, disk size, run options and SSH settings, but no mounts, no runner and no registration. A pull of that image that would leave less than `host.disk.reserve` free fails the build at `pull`. It boots the builder with the share read-only and the new image attached without `sync=none`, so the builder's writes reach the Mac's disk.
5. Each step in the builder runs detached in a process group of its own, started by one short SSH command and polled every 5 seconds until it leaves its exit status, so a lost connection or a stop of sand never ends a step in the middle of writing. A start or a read that SSH does not answer is sent again, as a poll is, and a start sent again finds the step it already started. Its files are under `~/.sand-tcb` on the builder's own disk.
6. The first step mounts the share itself when the shared folder is missing, copies the whole share into `~/.sand-tcb/in` on the builder's own disk and checks every file against `files.sha256`; every later step reads only that copy. It mounts the volume if it did not mount by itself, gives it to the SSH user, turns Spotlight off for it, and grows the builder's own disk when it has less than 4 GB free. Tart's guest agent skips that when a second APFS disk is attached, so the script repairs the disk's partition map and grows the container as the agent would.
7. It installs each tool with its own `setup.sh`, as GitHub's image build does, and checks it. Python's installer puts its framework into the builder's `/Library/Frameworks`, so the builder's own framework is moved aside first, every installed version is copied onto the volume afterwards, and each one is run from the volume through a link the way a job guest sees it. Python's `setup.sh` fetches pip and certifi from PyPI, so the builder needs HTTPS to pypi.org and files.pythonhosted.org. GitHub's Ruby builds run only from `/Users/runner/hostedtoolcache`, so Ruby is unpacked onto the volume and run through a link there, and the script makes that folder with `sudo -n` where it is missing. Each Ruby version also needs the Homebrew formulas its build was linked against, such as `gmp`, `openssl@4` and `libyaml`, so the script checks for them, loads `openssl`, `psych` and `zlib` in the run check, and the lock file lists what each version needs. A version whose formulas are missing, or that does not run, is skipped with the reason in the lock file and left to the job.
8. It runs the steps, when the cache has any. On the Mac, before the build takes a slot, sand resolves each action's ref to a commit, fetches its archive, and reads its `action.yml`: a composite or container action, a Node version the runner does not bundle, a required input with no value and a condition other than `always()`, `success()`, `failure()`, `cancelled()` or `!cancelled()` fail the build there. An input named `cache` or `package-manager-cache` that defaults to `true` is set to `false`. In the builder a driver runs every pre, then every main, then every post in reverse, with the runner's own Node and the runner's file commands, as the runner starts a JavaScript action. The token goes over SSH standard input into a file on the builder's own disk, which the driver deletes as soon as it has read it, and only inputs that default to it get it. Every action of a build runs as the same user, with sudo, so the steps of one cache should all be ones you trust alike.
9. It runs `script` with `/bin/sh`, in the environment of the SSH user's login shell plus the cache's `env` and what the steps added to PATH and the environment, with no limit of its own beyond what is left of `buildTimeout`. When the script ends, sand stops whatever it left running in its process group.
10. sand is the only writer of the action archive folder, because the runner trusts an archive there by its name alone. So after the script the step checks the builder's copies of `actions.tsv` and `archives.sha256` against the SHA-256 sand sends with the step, since the script ran as the same user, then empties the folder, unpacks the action archives, removes `actions.remove`, adds `actions.add`, and checks every file in it against `archives.sha256`: a file that is missing, one sand did not fetch, a link or another hash fails the build.
11. Before the marker, a check step fails the build when `hostedtoolcache` or one of its entries is a link or, when the token went into the builder, when any file on the volume holds it, plain or in base64. The scan reads the whole volume with sudo and fails the build on a file it cannot read; it catches careless copies of the token, not split or re-encoded ones. It resolves each command, each `${volume}` value and each path the steps asked for after following links, lists the tool-cache entries and the executables in each folder the steps put on PATH, and the lock file records it all with what sand suggests.
12. It writes the marker last, with the cache's name in it, unmounts the volume and shuts the guest down from inside. The build counts only when `tart run` then ends cleanly.
13. On the Mac, the image is synced and made read-only, its lock file is written, and then the image is renamed into place. A kill between those two steps is finished at the next start, and a rename that fails puts the old lock file back.

Any failure removes the builder, the new image, its build record and the share at once, and the image in place stays as it was. A stop removes the builder and the share, and keeps the new image and its build record for the next build to pick up; a builder that is suspended, also one that a drain or a reload suspended, stays so with its share, and the next start resumes it. A free space check runs every 15 seconds while the builder runs, and stops it below 2 GB, since a full disk on the Mac shows inside the guest only as write errors. `host.disk.reserve` decides whether a build starts, and this check whether one that runs goes on. Every guest step, the shutdown and each download has a time limit, and the build has its cache's `buildTimeout`, counted from the empty image to the rename while the builder runs, also across a build picked up after a stop. A build that reaches it is ended like a failure, with the line `tool cache build of <name> (<stem>) passed its <limit> limit at <step> and was ended; raise toolCaches.<name>.buildTimeout if the build is healthy but slow`. A good build logs `done in <time> of its <limit> limit`, and one that used more than three quarters of it gets a warning to raise the limit. A running build is never ended for a job. When a job needs its slot, sand suspends the builder with `tart suspend`, which frees the slot, and resumes it once the Mac has been idle for 5 minutes again. Before a suspend it stops the step's process group; after a resume it looks the builder's address up until SSH answers there and the builder itself is found, for up to a minute, and on macOS asks the guest agent to renew the address only when none answers; then it sets the guest's clock from the Mac's and reads it back, checks the shared folder and mounts it again on a miss, and only then lets the step go on. sand suspends builders only once this Mac has proven the whole order twice on a throwaway clone, for each network mode its builders use, and only after a builder's first step has copied the share onto its own disk; a resume that fails stops the build part way, to be picked up from its record, and suspends no more builders of that kind until sand, Tart or macOS changes. A build may be suspended as often as jobs need its place, and one suspended for more than 24 hours in all while sand serves is ended and tried again after the usual backoff. When Apple's limit refuses a job's VM while a builder is suspended and the other macOS VMs leave a slot, the suspended builder still holds that slot, so sand deletes it with its saved state at once, keeps the new image and build record for a later idle moment or `sand prepare` to pick up, and suspends no more macOS builders on this Mac until sand, Tart or macOS changes. When the build cannot be suspended now, a job that needs its slot waits, and the log says so at once and every 5 minutes, with the reason and how long the build may still run.

#### What is resolved and verified

- Each cache has one macOS image, which holds the union of what the served macOS versions call for. `from: github` reads `toolset-<major>.json` in `actions/runner-images` for each served macOS major, the newest one for a major newer than every file and the oldest, with a warning, for one older than all of them, and `github@<commit>` reads them at that commit. `tools.add` applies to every major. A version whose minimum macOS is newer than every served major that calls for it is left out and recorded with a line such as `ruby 4.0.10 needs macOS 15.0, and the newest macOS served here is 14`, and such a version alone never makes sand build the image again. `sand doctor` names, per image of the VMs that take a cache, the versions they leave out. A guest whose macOS is older than a version's minimum leaves that version out and says so once per cache, as `tool cache <name> left out for macOS <version>: Ruby 4.0.10 (needs 15.0), ...`. Python's minimum is the one python.org states, below every macOS Tart runs.
- The action archive release is the latest one, or the one that was latest at the commit's date. A pinned commit older than the first release builds without archives. A pin fixes the version patterns and the archive release, but each pattern still takes the newest build GitHub publishes today, so `3.12.*` moves and a refresh check can still find something new.
- Each pattern takes the highest version with a darwin/arm64 file, leaving out prereleases, as `Install-Toolset` does. A pattern from `tools.add` that matches nothing fails the build, and one from GitHub's list is left out and recorded. `tools.remove` is applied last. Python keeps one patch per minor version, the one `tools.add` names or else the highest, because its installer deletes the other patches of that minor and the framework has one folder per minor. The others are recorded as skipped.
- ruby-builder's assets and the action archive release carry a SHA-256 digest, which is checked. The tool manifests carry none, so those files rest on TLS, and the lock file records the hash sand computed. A kept download is hashed again before use.
- `actions.add` resolves each ref to a commit, first on the GitHub hosts of the runners that use the image with their App's installation token, then on github.com with `dotComTokenPath` or without a token. An archive must hold one folder with `action.yml`, `action.yaml` or a `Dockerfile`. An action no host can read is skipped and listed.
- Every request goes to GitHub's own hosts. A token goes only to an API host, never along a redirect and never into the guest, and the log names a URL by host and file only.

#### Files

Next to the image, in its folder:

- `<image>.lock.json`: the fingerprint and content key, the image's inode and size, when it was built and last checked, which sand and config wrote it, the platform, the served macOS majors and the toolset file each one read, the builder's base image, macOS version and user, GitHub's commit, every tool with its URL, size, hash, whether a digest was checked, its minimum macOS and the majors that called for it, every tool-cache entry guests may link with its minimum, the Homebrew formulas each Ruby needs, what was removed or skipped, the action archive release, the added and skipped actions, pip's and certifi's versions, the script's hash, the sizes on the volume, and how long the build took: when it started, the seconds of the downloads, the seconds from the empty image to the rename, the seconds of each tool, and the limit that applied.
- `downloads/`: checked downloads kept between builds, one folder for the cache.
- `<stem>.empty.<ext>`: an optional template made once by hand.
- `<stem>.new-*` and `<stem>.share-*`: a build in progress.
- `<stem>.build.json`: the build record of a build in progress, written at each step: its config's fingerprint and content key, the new image, the builder and its base, the steps done and the step that runs with its process id, the guest's address and interface, whether it is suspended with the share it has mounted, how often it was suspended and for how long, and the build's times. While no sand process holds the build lock, it is the claim on the new image: no other writer touches it while the builder it names is suspended. It goes once the image is in place, and its times move into the lock file.

In sand's state folder, `~/.local/state/sand/tool-cache/<id>/` holds the build lock, the image's path and the last attempt that did not finish, with its step, reason and next try. Keeping them there leaves the image's folder as its owner set it.

#### Stops, reloads and destroy

A build is optional work and a drain takes no new jobs, so a drain, a reload or a stop does not wait for a build when it can help it. A reload whose new config still wants the build as it is, with the same image, the same settings and a served image to build it on, stops the build part way at once when the new config's warm macOS VMs need both slots, since the new process could never resume it while it serves: the builder goes, and the new image and its build record stay for `sand prepare` or a later idle moment. The same goes for a build that is already suspended, and for a builder an earlier sand left suspended, whose saved state goes with the builder; a suspend under way finishes first. Otherwise it suspends the builder when it can be suspended now and drains at once, and the new process resumes the builder at its next idle moment. When it cannot be suspended now, the running config serves on until the build ends and the drain begins then, with the line `reload: still waiting for the tool cache build of <name>` every minute, and SIGHUP stops the build part way and drains at once. A reload whose new config no longer wants the build as it is removes its builder, its new image and its build record. A drain to a stop suspends the builder when it can be suspended now, and waits for that, and otherwise stops the build part way, as a stop now does: the builder goes, and the new image and its build record stay. A builder left suspended keeps counting toward its 24 hours while a later sand serves and has not resumed it yet. A change to a `toolCaches` key reloads sand like any change to what it serves, and a change that needs no reload leaves a running build alone. If sand is killed first, the next start removes the builder and the share, keeps the new image when its record matches the config, and counts the build as failed so a crash loop backs off; a builder left suspended stays with its share, and is resumed when its record matches the config. A reload that is called off builds again.

The next build of the same config picks a build stopped part way up on its new image, in a fresh builder: the first step checks the half-built volume with `diskutil verifyVolume`, a version that had not finished, and every Python version until the step that copies their frameworks has run, is removed and installed again, and the steps that finished keep what they reported. A build whose config or list changed since, a cache with `steps` or a `script`, whose half-written output sand cannot judge, and a volume that fails the check start again from an empty image, keeping the downloads.

`sand destroy` removes what a stopped build left, its build record included, under the build lock. It refuses while another sand builds, never deletes the image, its lock file or the downloads, and leaves a new image alone while the builder its record names is suspended.

#### What sand doctor says

For each image sand builds, `sand doctor` says whether it is built and from what, how long its last build took against its limit, what a first build waits for, when the next refresh check is due, whether a build runs and in which process, and what the last failed build was. It also says, for each network mode the builders use, whether suspension is proven on this Mac, or unavailable and why, which `sand validate` says too. For a failure at the empty image it prints the command that makes the template. It warns when the image's folder is not on the same volume as Tart's VMs, when the token file can be read by others, when the volume has less room than the last build used plus 10 GB, or `host.disk.reserve` when that is larger, and when the image or the template cannot be a raw disk image. It makes no network calls for this.

#### What is not covered

Java, versions GitHub publishes no macOS build for, free-threaded Python, and Linux guests are not built. Files on the image belong to the builder's user, so a job that runs as another user can read the tools but not install into them, and the guest step says so.

### Making the image by hand

If you would rather make the image yourself, set `image` to its path, and sand never builds over it. Every job can read everything on the image, so put nothing there that some repository using the runners may not see. It holds one APFS volume with this layout, which a build makes too:

```text
SandToolCache-<name>                            an APFS volume named after the cache
├── .sand-tool-cache                            the layout version, 1, and optionally name=<name>
├── hostedtoolcache/<tool>/<version>/<arch>/    with <arch>.complete next to <arch>, such as node/24.23.0/arm64
├── Library/Frameworks/Python.framework/        only with Python (PythonT.framework for free-threaded builds)
└── actionarchivecache/<owner>_<repo>/<sha>.tar.gz
```

A volume that a guest formats on an attached disk opens only in that guest. So make the image on the Mac and fill it from a throwaway VM without formatting it there, and clones of it then mount by themselves in every guest.

1. On the Mac, create the image with its volume, here of 20 GiB for a cache named `handmade`, clone a macOS VM for the job, and boot that VM with the image attached:

   ```sh
   diskutil image create blank --format RAW --size 21474836480 --volumeName SandToolCache-handmade ~/.cache/sand/tool-cache.img
   tart clone ghcr.io/cirruslabs/macos-tahoe-base:latest cache-builder
   tart run cache-builder --disk ~/.cache/sand/tool-cache.img
   ```

2. In the guest, take ownership of the volume, whose root starts owned by root, with `sudo chown "$USER" /Volumes/SandToolCache-handmade`.
3. Install each tool the way [GitHub's own image build](https://github.com/actions/runner-images/blob/main/images/macos/scripts/build/Install-Toolset.ps1) does: extract the tarball from `actions/node-versions`, `actions/python-versions` or `actions/go-versions` and run its `setup.sh` with `RUNNER_TOOL_CACHE` and `AGENT_TOOLSDIRECTORY` both set to `/Volumes/SandToolCache-handmade/hostedtoolcache`. For Python, copy the framework onto the disk afterwards with `ditto /Library/Frameworks/Python.framework /Volumes/SandToolCache-handmade/Library/Frameworks/Python.framework`.
4. Put each action archive at `actionarchivecache/<owner>_<repo>/<sha>.tar.gz` on the volume, for example from `https://api.github.com/repos/actions/checkout/tarball/<sha>`.
5. Write the marker with `printf '1\nname=handmade\n' > /Volumes/SandToolCache-handmade/.sand-tool-cache`, and shut the guest down from inside with `sudo shutdown -h now`, so that everything reaches the image. On the Mac, delete the VM with `tart delete cache-builder` and make the image read-only with `chmod 444 ~/.cache/sand/tool-cache.img`.

To replace the image later, prepare the new one next to it and move it over the old one with `mv`. Running VMs keep their clones, and the next VM clones the new file.

## References

| What it shows | Source |
| --- | --- |
| Buildkite's agent finishes its running job on SIGTERM, cancels it on SIGQUIT, and cancels a job with SIGTERM | [Buildkite agent lifecycle](https://buildkite.com/docs/agent/lifecycle) |
| Most of the Buildkite agent's options, its token among them, can be set as environment variables | [Buildkite agent configuration](https://buildkite.com/docs/agent/self-hosted/configure) |
| A just-in-time runner takes at most one job and is then removed | [Secure use reference, using just-in-time runners](https://docs.github.com/en/actions/reference/security/secure-use#using-just-in-time-runners) |
| By default, only private repositories can use the runners in a runner group | [Managing access to self-hosted runners using groups](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) |
| The runner takes its root folder from where its `bin` folder really is | [actions/runner, `HostContext.cs`](https://github.com/actions/runner/blob/main/src/Runner.Common/HostContext.cs) |
| Tart passes `ro` on to the shared directory, reads `:` in `--dir` as a separator, and lets a later folder of the same name replace an earlier one | [Tart 2.42.0, `Run.swift`](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Run.swift) |
| The guest agent logs the command line of everything it runs | [tart-guest-agent, `exec.go`](https://github.com/openai/tart-guest-agent/blob/main/internal/rpc/exec.go) |
| Tart 2.27.3 stopped ending every `tart exec` call after one second | [Tart 2.27.3 release](https://github.com/openai/tart/releases/tag/2.27.3) |
| The setup actions accept a cached version when its `.complete` file exists, and follow links | [actions/toolkit, `tool-cache.ts`](https://github.com/actions/toolkit/blob/main/packages/tool-cache/src/tool-cache.ts) |
| GitHub's macOS Python builds install a framework that their tool cache entry links into | [actions/python-versions, `macos-pkg-setup-template.sh`](https://github.com/actions/python-versions/blob/main/installers/macos-pkg-setup-template.sh) |
| GitHub's Ruby builds are built into the runner's tool cache folder, so on macOS they have `/Users/runner/hostedtoolcache/Ruby/<version>/arm64` compiled in | [ruby/ruby-builder, `build.yml`](https://github.com/ruby/ruby-builder/blob/master/.github/workflows/build.yml) |
| `ruby/setup-ruby` on macOS looks for its builds only in `/Users/runner/hostedtoolcache`, whatever `RUNNER_TOOL_CACHE` says | [ruby/setup-ruby, `common.js`](https://github.com/ruby/setup-ruby/blob/master/common.js) |
