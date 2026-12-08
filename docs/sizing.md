# Sizing runners and hosts

Use this page to choose `hardware`, `diskSizeGb` and `maxRunners` for each runner type on a host. The figures come from testing with the public `ghcr.io/cirruslabs/macos-tahoe-base` and `ghcr.io/cirruslabs/ubuntu` images, at sizes up to each image's default and with short jobs. Larger sizes, jobs that need a lot of memory and long busy jobs were not measured.

## Rules

1. **At most two macOS VMs run on a Mac at once,** because Apple's licence for macOS allows two. Warm and on-demand macOS VMs share the two slots, and a guest whose operating system sand cannot tell counts as macOS, as the README's [VM source](../README.md#vm-source) section describes. A job that finds both slots taken waits, and sand logs `no free macOS slot (held by ...)` until one of the two VMs stops.
2. **A guest keeps all the memory it has touched until it stops.** A macOS guest touches all of its memory while it boots. A Linux guest touches less while it is idle, but count it at its full size, because a busy one with memory to spare was not measured. Then leave room for the host itself. sand counts each of its VMs at 1.05 times the memory it is given and boots a VM only when the sum stays within the Mac's memory less what is in use outside its guests and less `host.memory.reserve`; a job whose VM does not fit waits in GitHub's queue.
3. **Disk is the cached images plus the full disk of every guest that can run at once.** A new clone costs the host about 1 GB, but a guest can fill its whole disk. sand boots and pulls nothing that would leave less than `host.disk.reserve` free, but it cannot stop a guest that fills its disk after it boots.
4. **Set `maxRunners` on every Linux runner type.** Without a cap, a burst of jobs would boot one VM for each job, so `sand validate` refuses an on-demand Linux route that has no cap anywhere. A macOS route needs no cap of its own, because the two slots already bound it.
5. **Cores can add up to more than the host has, but busy guests then slow each other down.** Two busy macOS guests that shared all of the host's cores each took about twice as long to write a file as one guest alone. sand limits the cores it gives its VMs only when you set `host.cores`.

sand limits the memory given to all of its VMs together and keeps disk space free, as the [Host limits](#host-limits) section describes, and limits their cores when you ask. You set the number of VMs with `maxRunners`:

- On a runner type, it is one cap over all of that type's VMs on this Mac, across every server and target.
- On a `github` entry, it caps the VMs for that server's jobs, across types.
- In an `overrides` entry, it caps that one route, warm VMs included.
- On a type that sets `warm`, the type's routes boot on demand only into what its cap leaves once every route's warm VMs are counted, and without a cap they boot none on demand.

A route boots only when every cap that applies to it has room.

## Host limits

sand counts every VM it runs at the memory it is given: `vm.hardware.ramGb` when you set it, and otherwise the size the image gives its guest, times 1.05. A macOS guest took within about 35 MiB of its size in testing, so the factor is a margin. Warm VMs, those of `script` entries included, count from the start, in config order. A job whose VM does not fit waits in GitHub's queue, and the log says why, for example `needs 4.2 GB for ubuntu on work, but 2.5 GB is in use outside sand's guests on this Mac, which leaves 19.5 GB for guests now with host.memory.reserve 2 GB on top, and 16.8 GB of it is held by VMs that stay; it waits until that drops`. The oldest job that waits only for memory or cores goes first, so younger jobs wait behind it.

The `host` section sets the limits. `host.memory.reserve` keeps memory back on top of what macOS and other apps use, and defaults to 2GB. `host.memory.use` caps what guests are given together, as a size or a share of the Mac. `host.memory: unlimited` turns the limit off, for Linux guests that you mean to add up to more than the Mac has because they stay well below their size.

macOS itself counts as memory in use outside sand's guests, about 2.5 GB on an idle Mac in testing. So a 24 GB Mac gives its guests about 19.5 GB with the defaults: two macOS guests of 8 GB fit, and a Linux guest of 4 GB beside them waits. On a 16 GB Mac, guests get about 11.5 GB and only one macOS guest of 8 GB runs; give them `ramGb: 5` to run two, or set `host.memory: unlimited`. Run `sand doctor` on the host to see what guests get there and how many of each type fit; `sand validate --host-memory-gb` works it out for another Mac. Set `ramGb` on warm VMs too, since on-demand VMs wait until sand knows a warm VM's size, which without `ramGb` is only once its image is pulled.

`host.memory.liveCheck: onDemand` lets warm VMs boot without checking what is in use outside sand's guests, and `off` counts only what guests are given. Leave `host.disk.reserve` at 5GB or more: a clone costs about 1 GB at once, a job wrote 2 GB in testing, and macOS keeps its swap files on the same disk. What counts, and when, is in [How sand works](how-sand-works.md#host-limits).

## What a guest takes

| Guest | Memory | Disk while it runs | Cores |
| --- | --- | --- | --- |
| macOS | All of the memory it is given, from the time it boots | About 1 GB, plus what the job writes | Half to three quarters of its cores while it starts, and all of them while a job keeps it busy |
| Linux | Less than it is given while idle, except at 1 GB, where it takes all of it | About 0.7 GB, plus what the job writes | A tenth to a half of its cores while it starts, and all of them while a job keeps it busy |

A guest that only waits uses a few percent of its cores. The disk space comes back when sand deletes the VM. The cached images take about 30 GB for `macos-tahoe-base` and about 5 GB for `ubuntu`. Each [tool cache](../README.md#tool-cache-disk) adds one image for macOS and one for each Ubuntu version, sparse files of about 64 GB that take as much as has been built into them. The first build of one needs 20 GB free, plus the builder's memory and 10 GB or `host.disk.reserve`, whichever is larger. _How sand works_ has the details under [Where a build takes its VM](how-sand-works.md#where-a-build-takes-its-vm).

Starting up is where guests get in each other's way. Two macOS guests that booted at the same moment each took about twice as long to be ready as one alone: about 76 and 94 seconds against 42 with the [runner share](../README.md#sharing-the-unpacked-runner), and 106 and 109 against 64 without it. Two that started a minute and a half apart took no longer than one alone. A Linux guest had its runner listening within about 20 seconds of booting, at every size tried.

## The smallest sizes

Without `hardware` or `diskSizeGb`, a guest keeps its image's size: 4 cores, 8 GB of memory and a 50 GB disk for `macos-tahoe-base`, and 4 cores, 4 GB and a 20 GB disk for `ubuntu`. `ramGb` is a whole number of gigabytes, so 1 GB is the smallest memory you can ask for. sand passes the sizes to `tart set` after it clones the VM and before it boots it.

Each of these sizes got one short job:

| Guest | Cores | Memory | Result |
| --- | ---: | ---: | --- |
| Linux | 4 | 4 GB | ran the job |
| Linux | 2 | 2 GB | ran the job |
| Linux | 1 | 2 GB | ran the job |
| Linux | 1 | 1 GB | ran the job |
| macOS | 4 | 8 GB | ran the job |
| macOS | 2 | 6 GB | ran the job |
| macOS | 2 | 4 GB | ran the job |
| macOS | 2 | 3 GB | refused by Tart, no VM booted |
| macOS | 1 | 6 GB | refused by Tart, no VM booted |

The smallest sizes that worked, a Linux guest with 1 core and 1 GB and a macOS guest with 2 cores and 4 GB, also ran a job that kept every core busy for 90 seconds. Whether they are enough for a long busy job or one that needs a lot of memory is not known. Tart itself gives a new macOS VM at least 4 cores, because with fewer the VMs often freeze, so treat 2 cores as the floor for a macOS guest and not as a default.

Tart holds a macOS guest to the smallest size that Apple's requirements give for its version of macOS, and it does not hold a Linux guest to any. A `diskSizeGb` larger than the image's disk is fine, because both images grow their file system to fill the disk when they boot. With a [tool cache disk](../README.md#tool-cache-disk) attached, sand grows a macOS guest's disk instead, which needs passwordless sudo in the image. A smaller one is refused. These are the messages Tart gave for the two macOS sizes above and for a disk smaller than the image's:

```text
Error: LessThanMinimalResourcesError: VM should have 4294967296 bytes of memory at minimum (requested 3221225472)
Error: LessThanMinimalResourcesError: VM should have 2 CPU cores at minimum (requested 1)
new disk size of 10 GB should be larger than the current disk size of 20 GB
```

sand logs such a refusal once as an error that names the key to change, such as `tart refuses vm.hardware.ramGb: "<Tart's message>"`. The route then boots nothing until you fix the config and reload it, or restart sand. An on-demand route's jobs stay queued meanwhile, and a warm runner gives up its macOS slot.

## Working out a config for a host

For the most runners of each type that can run at once, add up the memory and the cores that each guest is given, and the full disk of each guest. `sand validate` and `sand doctor` show these sums for the Mac they run on. The most VMs of a type that can run at once is its `maxRunners`, or fewer when the caps of the servers that offer it are lower, and macOS VMs of every type together never number more than two. Each warm VM of a `script` entry adds its runner type's sizes on top, outside the type's `maxRunners`.

Here is a made-up config for a Mac with 8 cores and 24 GB of memory, with macOS runners at 6 GB and smaller Linux runners. It leaves out network settings. For an unattended install on AWS, add the `run` line from the [example in unattended-install.md](unattended-install.md#an-example-config) to both types.

```yaml
runnerTypes:
  - name: ubuntu
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }
      guest: linux
      hardware: { ramGb: 2, cpuCores: 2 }
      diskSizeGb: 40
    maxRunners: 2
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      guest: macos
      hardware: { ramGb: 6, cpuCores: 2 }
    maxRunners: 2

github:
  - name: work
    serverUrl: https://example.ghe.com
    clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
    runnerGroup: sand
```

The sums for it on that Mac:

| | Memory | Cores | Disk |
| --- | ---: | ---: | ---: |
| Two macOS runners | 2 × 6144 = 12288 MiB | 2 × 2 = 4 | 2 × 50 = 100 GB |
| Two Linux runners | 2 × 2048 = 4096 MiB | 2 × 2 = 4 | 2 × 40 = 80 GB |
| All guests | 16384 MiB | 8 | 180 GB |
| The host | 24576 MiB | 8 | 237 GiB, about 254 GB, free with both images cached |
| Left for the host | 8192 MiB | none | about 74 GB if every guest filled its disk |

The 8 GB left over is more than the host used on its own in testing, which was about 2.5 GB on average and 5.6 GB at most, so with the defaults all four guests fit at once, each counted at 1.05 times its size. The cores add up to exactly what the host has, so four guests that each keep both of their cores busy leave none for the host and slow each other down. Four busy guests at once were not tried.

## A host that boots many VMs a day

The Mac hands each VM an address from a pool of about 253 for a day, and keeps it for that day after the VM is gone. A host that boots more than about 253 VMs a day, such as one that serves many short jobs, therefore runs out of addresses. On such a host, shorten the lease to 10 minutes:

```sh
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 600
```

The command uses `-dict-add` because `-dict` would replace the other keys in `bootpd`. The setup script of the unattended install sets the same lease on every host it sets up. To go back to the day-long lease, set it to a day:

```sh
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 86400
```

## Measuring your own host

To see what one guest takes, run these on the Mac as the user that runs sand, while exactly one guest is running. Take a reading when the runner starts listening, one in the middle of the job and one near the end, then run `df` once more after the VM is deleted to see that the space came back.

```sh
vm=your-vm-name                                                 # a name from `tart list --source local`
pid=$(pgrep -f 'com\.apple\.Virtualization\.VirtualMachine')    # the VM's process, of which there is one
tart get "$vm"                                                  # the cores and memory the VM was given
footprint --noCategories -f bytes -p "$pid"                     # phys_footprint is the memory the guest has taken
ps -o pcpu=,time=,etime= -p "$pid"                              # processor time and time since the process started
df -k /System/Volumes/Data                                      # free space on the data volume, in KiB
```

The share of the guest's cores between two readings is the difference in processor time, divided by the difference in elapsed time and by the cores.

To see the host as a whole, with any number of guests, take these every 15 seconds or so:

```sh
memory_pressure -Q                                              # the free memory percentage
sysctl vm.swapusage vm.loadavg                                  # swap in use and the load average
vm_stat                                                         # compressed memory is "Pages occupied by compressor" times the page size
ps -axo pcpu=,comm= | grep 'com\.apple\.Virtualization\.VirtualMachine'   # each VM process, where 100 is one core
df -k /System/Volumes/Data                                      # free space on the data volume, in KiB
```

The [measurements behind this page](notes/sizing-measurements.md) have every reading, the runs with several guests at once, and the sources for the rules above.

## References

| What it shows | Source |
| --- | --- |
| macOS may run in up to two additional virtual machines on each Mac | [macOS Tahoe licence, section 2B(iii)](https://www.apple.com/legal/sla/docs/macOSTahoe.pdf) |
| Tart refuses fewer cores or less memory than an image's minimum only for macOS guests | [Tart 2.42.0, `Sources/tart/VMConfig.swift`](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VMConfig.swift) |
