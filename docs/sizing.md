# Sizing runners and hosts

This page is for deciding how many cores, how much memory and how much disk to give each runner type, and how many runners to allow on one Mac. It goes through what limits a host, what a macOS and a Linux runner took from a real host, the smallest sizes the guests accept, what happened when several runners ran at once, how to add it up for a config, and how to take the same readings on your own host.

Every figure here comes from one host, measured on the night of 4 to 5 December 2026: an EC2 Mac of instance type `mac2-m2.metal` (Apple M2, 8 cores, 24 GB of memory, macOS 26.7.3) with Tart 2.42.0. Its guests ran the public images `ghcr.io/cirruslabs/macos-tahoe-base:latest`, which reported macOS 26.6.2 inside the guest, and `ghcr.io/cirruslabs/ubuntu:latest`. Most figures are of a guest that had booted and was running a short job: either a 180-second job that prints facts about the guest and then waits, or a 30-second job that prints a greeting. Two real Swift builds are the only heavy work that was measured, and only from inside the guests. Memory and processor use under sustained load, disk growth during a heavy job, sizes larger than an image's default, and more than two Linux guests at once were not measured (three Linux guests ran together only briefly, during network tests), so this page does not say what they cost. Treat the figures as what one host showed, not as limits.

## What limits how many runners a host can run

### macOS guests

Apple's licence for macOS Tahoe allows "up to two (2) additional copies or instances" of macOS in virtual machines on each Mac that already runs macOS, for the purposes the licence lists ([macOS Tahoe licence](https://www.apple.com/legal/sla/docs/macOSTahoe.pdf), section 2B(iii)). On a leased Mac, either the lessor or the lessee may run those copies, but not both (the same licence, section 3D). Tart's own documentation calls this "internal Apple EULA limit for macOS virtualization" when it explains why a host takes only one more macOS VM ([Orchard CLI docs](https://github.com/openai/tart/blob/2.42.0/docs/orchard/using-orchard-cli.md)).

sand counts two macOS slots per Mac. Warm and on-demand macOS VMs share them, and a guest whose operating system sand cannot tell counts as macOS, as the README's [VM source](../README.md#vm-source) section describes. A job that finds both slots taken waits: sand logs `no free macOS slot (held by ...)` with the names of the two VMs that hold them, and boots nothing until one stops.

The Virtualization framework also has its own limit on how many virtual machines run at the same time, and starting one more fails with `virtualMachineLimitExceeded` ([VZError.Code.virtualMachineLimitExceeded](https://developer.apple.com/documentation/virtualization/vzerror/code/virtualmachinelimitexceeded)). Apple's page does not give the number or say which guests count toward it, and no public source was found that says whether Linux guests do. On the test host, four VMs, two macOS and two Linux, ran at the same moment without that error.

### Memory

A guest's memory is "a contiguous block of virtual memory that the host system reserves, but doesn't allocate immediately", and the guest takes pages from it as it needs them ([memorySize](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/memorysize)). Apple says the guest's memory size changes only through a memory balloon device ([the same page](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/memorysize), [VZVirtioTraditionalMemoryBalloonDevice](https://developer.apple.com/documentation/virtualization/vzvirtiotraditionalmemoryballoondevice)), and Tart 2.42.0 sets up none: it sets the guest's processor count and memory size and nothing else for either ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)). So plan for a guest to keep whatever memory it has touched until it stops. On the test host, every macOS guest had touched all of its memory by the time its runner was listening, while idle Linux guests had touched less than they were given, except at 1 GB.

sand does not add up the memory of the VMs it may run, and it does not compare their sizes with the host's memory. Only Tart checks a size, and only against the image's minimum, as described under [The smallest sizes](#the-smallest-sizes).

### Processor cores

Apple documents a lowest and a highest processor count for one VM, and a default based on the number of processors in the host ([cpuCount](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/cpucount)). It does not say whether the cores of all running VMs together may add up to more than the host has, and no public source was found that says so either way. On the 8-core test host, three VMs with 12 cores between them ran for minutes at a time, and four VMs with 16 cores between them ran briefly, all with short jobs.

### Disk

A Tart clone is a copy-on-write copy on APFS, so "a cloned VM won't actually claim all the space right away. Only changes to a cloned disk will be written and claim new space" ([Clone.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Clone.swift)). Right after it clones a VM, Tart makes room, if the volume lacks it, for the part of the image's disk that does not yet take space on the host, up to 100 GB by default, by removing the least recently accessed images from its cache ([Clone.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Clone.swift), [Tart FAQ, Automatic pruning](https://github.com/openai/tart/blob/2.42.0/docs/faq.md#automatic-pruning)). It does this once, when it clones, so it does not count other running guests, and it happens before sand applies `vm.diskSizeGb`. A guest can still write its whole disk, so a host should count the full disk of each guest it may run.

### What sand caps

sand has no limit on the total number of VMs, memory or cores on a host. What it does have:

- `maxRunners` on a runner type caps that type's VMs on this Mac, across every server.
- `maxRunners` on a `github` entry caps the VMs for that server's jobs, across types.
- `maxRunners` on an `overrides` line caps that one route, warm VMs included.
- The two macOS slots described above.

A route boots only when every cap that applies to it has room. A runner type has no cap unless you set one, so a burst of Linux jobs could otherwise boot one VM for each job. That is why `sand validate` refuses an on-demand Linux route with no cap anywhere, with `an on-demand Linux route needs a cap, so a burst of jobs cannot boot one VM each; set maxRunners on the type, the server or an overrides line.` A macOS route needs no cap of its own, because the two slots already bound it.

## What a runner takes from the host

Each running guest is one `com.apple.Virtualization.VirtualMachine` process on the Mac. The figures below are of that process, read with only that one guest running.

### Memory

The memory figure that matters is the process's footprint, which `footprint` reports as `phys_footprint`. The man page says it emphasizes memory "considered "dirty" by the operating system kernel for purposes of accounting", and that a process's footprint "is equal to the total of all Dirty memory associated with that process", which includes memory the kernel has compressed or swapped out ([footprint(1)](https://keith.github.io/xcode-man-pages/footprint.1.html)). The resident size that `ps` reports was larger than the footprint in every reading, by about 2,000 to 2,660 MiB for macOS guests and 780 to 1,120 MiB for Linux guests. With three guests running, two macOS guests at 8 GB and one Linux guest at 4 GB, the resident sizes added up to 24,085 MiB on a host with 24,576 MiB, while swap stayed at 20 MiB. So the resident size is not a figure to add up, and this page uses the footprint.

Footprint of one guest alone during the 180-second facts job, read when the runner started listening, about a minute later, and about two and a half minutes later:

| Guest | Cores | Memory given, MiB | Footprint, MiB | Footprint against memory given |
| --- | ---: | ---: | --- | --- |
| macOS, image default | 4 | 8192 | 8160, 8161, 8160 | 31 to 32 MiB below |
| macOS | 2 | 6144 | 6113, 6110, 6110 | 31 to 34 MiB below |
| macOS | 2 | 4096 | 4122 at every reading | 26 MiB above |
| Linux, image default | 4 | 4096 | 1766, 1778, 1779 | 2317 to 2330 MiB below |
| Linux | 2 | 2048 | 1602, 1644, 1649 | 399 to 446 MiB below |
| Linux | 1 | 2048 | 1554, 1581, 1583 | 465 to 494 MiB below |
| Linux | 1 | 1024 | 1038 at every reading | 14 MiB above |

A macOS guest took within about 35 MiB of the memory it was given, at every size. An idle Linux guest took less than it was given, except at 1 GB, where it took all of it and 14 MiB more. A busy Linux guest may touch all the memory it was given, as the 1 GB guest did while it only waited, but no busy guest of either kind was measured.

The host also needs memory of its own. With no VM running, the host's active and wired memory together read between 1,339 and 5,683 MiB over the night, 2,625 MiB on average, by `vm_stat` every 15 seconds. sand's own resident size stayed at or below 245 MiB.

The free percentage from `memory_pressure` stayed between 91 and 96 percent all night, even with two macOS guests that took about 8,160 MiB each. It did not follow what the guests took, so it is not a figure to size a host by.

### Processor

Processor time of the VM process as a share of the cores the guest was given, during the same facts job. The first column is the average from the start of the process to the moment the runner started listening, so it covers the boot. The second is the share over the last 90 seconds of the readings, when the job was only waiting:

| Guest | Cores | Share from start to listening | Share while the job waited |
| --- | ---: | ---: | ---: |
| macOS | 4 | 51% | 3.6% |
| macOS | 2 | 72% | 9.0% |
| macOS | 2 (with 4096 MiB) | 75% | 10.1% |
| Linux | 4 | 10% | 0.8% |
| Linux | 2 | 22% | 1.4% |
| Linux | 1 | 44% | 3.5% |
| Linux | 1 (with 1024 MiB) | 29% | 3.3% |

A guest that is starting up is what kept the host busy in these readings. With a single VM running, the highest reading of all VM processes together was 428% of one core (19:54:29 UTC), while a macOS guest was starting up and its runner was not listening yet. A guest busy with a job was not measured from the host, apart from the builds under [Several runners at once](#several-runners-at-once), which were measured only from inside the guests.

### Disk

What a running guest costs the host's disk is the drop in the data volume's free space, read with `df` before the job and while it ran. Free space was 236.9 GiB before each job:

| Guest | Sizes tried | Free space lost while the job ran | After the VM was deleted |
| --- | --- | ---: | --- |
| Linux | 4 cores and 4 GB, 2 and 2, 1 and 2, 1 and 1 | 0.7 GiB at each size | all of it came back |
| macOS | 4 cores and 8 GB, 2 and 6, 2 and 4 | 1.0 GiB at each size | all of it came back |

Other writes on the host land on the same volume, and changes below about 0.2 GiB are below what these readings can tell apart. `du` and the Size column of `tart list` count the blocks a clone shares with the cached image, so they showed 30 GB and 32 to 33 GB for a running macOS clone, and 5.3 to 5.4 GB and 6 GB for a Linux clone, although the clones had cost the host about 1 GiB and 0.7 GiB.

The images in Tart's cache took 30 GB for `macos-tahoe-base` and 4.9 GB for `ubuntu`, by `du`. Their disks are 50 GB and 20 GB, and that is what a guest gets unless you set `vm.diskSizeGb`. Right after boot, with the runner unpacked, the guests had this much of their own disk in use and free:

| Guest | Disk | In use | Free |
| --- | --- | ---: | ---: |
| Linux, every size | 20 GB image default | 5 GB | 13 GB |
| Linux, 2 cores and 2 GB | `diskSizeGb: 40` | 5 GB | 31 GB |
| macOS, 4 cores and 8 GB | 50 GB image default | 30 GB | 16 GB |
| macOS, 2 cores and 6 or 4 GB | 50 GB image default | 30 GB | 11 GB |
| macOS, 2 cores and 6 GB | `diskSizeGb: 80` | 30 GB | 44 GB |

The macOS figures are the size of the guest's APFS container minus its free space, as `df` reported them for the root volume, because the container is shared by several volumes. Both guests grew their file system to fill the larger disk by themselves. Tart's FAQ says cloud-ready Linux images do this at boot, for example through the `cloud-initramfs-growroot` package on Ubuntu ([Tart FAQ, Disk resizing](https://github.com/openai/tart/blob/2.42.0/docs/faq.md#disk-resizing)).

## The smallest sizes

sand passes `vm.hardware.cpuCores`, `vm.hardware.ramGb` and `vm.diskSizeGb` to `tart set` after the clone and before the boot. `ramGb` is a whole number, and sand gives Tart `ramGb` × 1024 megabytes, so `ramGb: 6` is 6144 MiB and the smallest memory sand can ask for is 1 GB. None of the three keys has a default in sand: when a type sets none of them, sand passes no size to `tart set`, and the guest keeps the size its image records. The two images recorded these:

| Image | Cores | Memory, bytes | Smallest cores recorded | Smallest memory recorded, bytes |
| --- | ---: | ---: | ---: | ---: |
| `macos-tahoe-base` | 4 | 8589934592 | 2 | 4294967296 |
| `ubuntu` | 4 | 4294967296 | 4 | 4294967296 |

For a macOS VM, Tart takes the smallest size from Apple's requirements for that version of macOS when it creates the VM ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)), and Apple says that running macOS with less memory than that "results in undefined behavior" ([minimumSupportedMemorySize](https://developer.apple.com/documentation/virtualization/vzmacosconfigurationrequirements/minimumsupportedmemorysize)). Tart refuses fewer cores or less memory than the recorded minimum only for macOS guests ([VMConfig.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VMConfig.swift)). The Linux figures are what Tart writes for every Linux VM it creates ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)), and Tart does not hold a Linux guest to them. Tart also gives a new macOS VM at least 4 cores, with the comment "allocate at least 4 CPUs because otherwise VMs are frequently freezing" ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)). The 2-core macOS guests on the test host ran their short jobs, but that says nothing about a long one.

Each size below got one facts job, and each guest saw the cores and memory it was given:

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

A Linux guest below 1 GB cannot be asked for, and macOS at 2 GB and 1 GB was not tried once 3 GB had been refused. A Linux guest with 1 GB had used all of its memory on the host while it only waited. No job that needs memory was run on it, so whether 1 GB is enough for real work is still open.

Tart refused the two macOS sizes, and a disk smaller than the image's, with these messages:

```
Error: LessThanMinimalResourcesError: VM should have 4294967296 bytes of memory at minimum (requested 3221225472)
Error: LessThanMinimalResourcesError: VM should have 2 CPU cores at minimum (requested 1)
new disk size of 10 GB should be larger than the current disk size of 20 GB
```

sand logs such a refusal once as an error, naming the key to change, and stops booting VMs for that route until the config is reloaded or sand restarts. For an on-demand route the line reads `tart refuses vm.hardware.ramGb: "<Tart's message>"; <route> boots no on-demand VM until the config is reloaded or sand restarts, and its jobs stay queued`, with `vm.hardware.cpuCores` or `vm.diskSizeGb` in place of `vm.hardware.ramGb` when that is the key Tart refused. A warm runner logs `tart refuses <key>: "<Tart's message>"; <VM name> boots no VM until the config is reloaded or sand restarts` and gives up its macOS slot. The build that ran on the test host was older and kept trying a refused size, backing off 10, 20 and then about 40 seconds after each refusal, until the job was cancelled after its third attempt.

## Several runners at once

The test host's largest mix was two macOS guests with 4 cores and 8 GB each and one Linux guest with 4 cores and 4 GB, so 12 cores and 20 GB given to guests on an 8-core host with 24 GB. The three ran together for about two minutes with short jobs, and two macOS guests of that size ran next to a Linux guest for another two minutes later in the evening. Readings every 15 seconds while three guests were running:

| Reading | 20:28:28 to 20:30:29 UTC | 20:59:11 to 21:01:12 UTC |
| --- | --- | --- |
| Swap in use | 20.00 MiB throughout | 20.00 MiB throughout |
| Compressed memory, highest | 757 MiB | 451 MiB |
| One-minute load average | 1.95 to 4.80 | 3.39 to 4.49 |

The jobs in these mixes overlapped only briefly: the two macOS jobs of the first window ran together for 32 seconds, and the Linux job had finished before either of them started. So these readings show that the three guests fit in memory side by side while booted and nearly idle, and nothing about three busy guests. At one moment four VMs ran together, two macOS and two Linux, when an older build of sand booted one Linux VM more than it needed, and swap stayed at 20.06 MiB then too.

Starting up is where guests got in each other's way. From the moment sand reached a macOS guest over SSH to the moment its runner was listening took 47 to 52 seconds in four starts on its own and 89 to 93 seconds in four starts where two macOS guests started together, all at 4 cores and 8 GB. In the size trials later that night, a macOS guest alone took 28.8 to 52.6 seconds, one start per size. A Linux guest took 6.3 to 7.3 seconds from boot to SSH and 9.3 to 12.3 seconds more until its runner was listening, at every size tried.

When three macOS jobs came in for two slots, the third one waited and was not refused. In two tries with one warm macOS runner and room for two macOS VMs, the three jobs waited 1, 113 and 136 seconds, and 1, 93 and 131 seconds, and all of them passed.

### Two Swift builds at the same time

The closest the night came to a heavy job was `swift build -c release` of sand itself in a macOS guest with 4 cores and 8 GB, once alone and once in two such guests at the same time:

| Build | Wall time | User time | Waited for a runner |
| --- | ---: | ---: | ---: |
| Alone | 1m44.705s | 2m3.866s | 1 s |
| Together, the one that started first | 2m16.926s | 2m38.547s | 12 s |
| Together, the one that started second | 2m7.877s | 2m41.391s | 95 s |

The two builds took 22 and 31 percent longer than the one alone. Their release steps overlapped for only 55 seconds, by GitHub's step times, which have a resolution of one second. Both jobs were queued at the same moment, and the second one waited 95 seconds for a runner, so a second macOS guest was most likely starting up during the first minute and a half of the first build, and these figures cannot separate the effect of the other build from the effect of that start-up. User time was only about 1.2 times wall time in the build alone, so the build kept little more than one of its four cores busy on average. Nothing was read on the host during the builds. Inside the guest, the build left 533 MB in `.build`, and the guest's data volume went from 9.4 GiB in use and 17 GiB free to 10 GiB in use and 16 GiB free.

## Working out a config for a host

There is no formula from these figures, but the sums below show what to compare. Add up, for the most runners of each type that can run at once:

- Memory: the memory given to each guest. A macOS guest takes all of it from the start. A Linux guest may take less while idle, but count all of it, since a busy one was not measured. Then leave room for the host itself.
- Cores: the cores given to each guest, next to the host's cores. Going over did not stop anything on the test host with short jobs, but the guests then share the host's cores when they are busy.
- Disk: the cached images, plus the full disk of each guest, since a guest can write all of it.

The most VMs of a type that can run at once is its `maxRunners`, or fewer when the caps of the servers that offer it are lower, and macOS VMs of every type together never number more than two.

Here is a made-up config for a host like the test host, with macOS runners at the 6 GB size and smaller Linux runners. It leaves out network settings. On an EC2 Mac, add the `run` line from the [example in ec2-mac.md](ec2-mac.md#an-example-config) to both types.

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

The sums for it on the test host:

| | Memory | Cores | Disk |
| --- | ---: | ---: | ---: |
| Two macOS runners | 2 × 6144 = 12288 MiB | 2 × 2 = 4 | 2 × 50 = 100 GB |
| Two Linux runners | 2 × 2048 = 4096 MiB | 2 × 2 = 4 | 2 × 40 = 80 GB |
| All guests | 16384 MiB | 8 | 180 GB |
| The test host | 24576 MiB | 8 | 237 GiB, about 254 GB, free with both images cached |
| Left for the host | 8192 MiB | none | about 74 GB if every guest filled its disk |

The guests measured at these sizes took 6,110 MiB for each macOS guest and up to 1,649 MiB for each idle Linux guest, so 15,518 MiB between them while idle. The 8,192 MiB left is more than the host's own use with no VM running, which averaged 2,625 MiB and was 5,683 MiB at its highest. The night's largest mix gave its guests 20 GB, more than this config does, and ran without swapping, but only with short jobs. The cores add up to exactly what the host has, so four guests that each keep both of their cores busy leave none for the host itself. The test host ran with more guest cores than it has, but only with short jobs, and whether sharing cores slows your jobs depends on how many they keep busy.

This config allows four VMs at once. The test host ran three for minutes at a time and four only for a single reading, so four guests side by side for the length of a job were never tried, and the Virtualization framework's limit on running VMs was neither reached nor measured.

## Measuring on your own host

The readings above came from a script that only reads, run on the Mac as the user that runs sand while exactly one guest was running. `footprint` needs root only for a process another user owns ([footprint(1)](https://keith.github.io/xcode-man-pages/footprint.1.html)), and on the test host it read the VM processes without `sudo`. These are the commands it ran, in the order it first ran them, leaving out `du` and `top`, which it ran only to cross-check other figures:

```
tart list --source local
pgrep -f 'com\.apple\.Virtualization\.VirtualMachine'
tart get <vm name>
ps -o rss=,pcpu=,time=,etime= -p <pid>
footprint --noCategories -f bytes -p <pid>
df -k /System/Volumes/Data
```

`pgrep` finds the VM's process, and with one guest running there is exactly one. `tart get` shows the cores and memory the VM was given. `footprint` prints `phys_footprint` in bytes, which is the figure in the memory table, and `phys_footprint_peak`. `ps` gives the resident size in KiB, and the processor time and the time since the process started, so the share of the guest's cores between two readings is the difference in processor time divided by the difference in elapsed time and by the cores. `df` gives the data volume's free space in KiB, which is the figure to compare before, during and after a job. Take three readings during a job: when the runner starts listening, in the middle, and near the end. Then take one more `df` after the VM has been deleted, to see that the space came back.

To see the host as a whole, the same readings every 15 seconds came from these, which also show swap and compressed memory:

```
memory_pressure -Q
sysctl vm.swapusage vm.loadavg
vm_stat
```

A job that keeps every core busy and writes a few gigabytes to disk is what these readings lack, so if you run one, it would answer what this page cannot.
