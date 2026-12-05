# Sizing runners and hosts

This page is for deciding how many cores, how much memory and how much disk to give each runner type, and how many runners to allow on one Mac. It goes through what limits a host, what a macOS and a Linux runner took from the host in testing, the smallest sizes the guests accept, what happened when several runners ran at once, how to add it up for a config, and how to take the same readings on your own host.

Every figure here comes from testing on one host: a Mac with an Apple M2, 8 cores, 24 GB of memory and macOS 26.7.3, with Tart 2.42.0. Its guests ran the public images `ghcr.io/cirruslabs/macos-tahoe-base:latest`, which reported macOS 26.6.2 inside the guest, and `ghcr.io/cirruslabs/ubuntu:latest`. Most figures are of a guest that had booted and was running a short job: either a 180-second job that prints facts about the guest and then waits, or a 30-second job that prints a greeting. The heavy work that was measured is a load job, which keeps every core of its guest busy for 90 seconds while it writes 2 GiB to the guest's disk and then waits 30 seconds, and two real Swift builds. Sizes larger than an image's default, a job that needs a lot of memory, jobs that keep every core busy for longer than 90 seconds, more than two loaded guests at the same moment, and more than five VMs at once were not measured, so this page does not say what they cost. Treat the figures as what one host showed, not as limits.

## What limits how many runners a host can run

### macOS guests

Apple's licence for macOS Tahoe allows "up to two (2) additional copies or instances" of macOS in virtual machines on each Mac that already runs macOS, for the purposes the licence lists ([macOS Tahoe licence](https://www.apple.com/legal/sla/docs/macOSTahoe.pdf), section 2B(iii)). On a leased Mac, either the lessor or the lessee may run those copies, but not both (the same licence, section 3D). Tart's own documentation calls this "internal Apple EULA limit for macOS virtualization" when it explains why a host takes only one more macOS VM ([Orchard CLI docs](https://github.com/openai/tart/blob/2.42.0/docs/orchard/using-orchard-cli.md)).

sand counts two macOS slots per Mac. Warm and on-demand macOS VMs share them, and a guest whose operating system sand cannot tell counts as macOS, as the README's [VM source](../README.md#vm-source) section describes. A job that finds both slots taken waits: sand logs `no free macOS slot (held by ...)` with the names of the two VMs that hold them, and boots nothing until one stops.

The Virtualization framework also has its own limit on how many virtual machines run at the same time, and starting one more fails with `virtualMachineLimitExceeded` ([VZError.Code.virtualMachineLimitExceeded](https://developer.apple.com/documentation/virtualization/vzerror/code/virtualmachinelimitexceeded)). Apple's page does not give the number or say which guests count toward it, and no public source was found that says whether Linux guests do. On the test host, five VMs, two macOS and three Linux, ran at the same moment without that error, although one of the five never got an IP address, as [Five VMs at once](#five-vms-at-once) describes.

### Memory

A guest's memory is "a contiguous block of virtual memory that the host system reserves, but doesn't allocate immediately", and the guest takes pages from it as it needs them ([memorySize](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/memorysize)). Apple says the guest's memory size changes only through a memory balloon device ([the same page](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/memorysize), [VZVirtioTraditionalMemoryBalloonDevice](https://developer.apple.com/documentation/virtualization/vzvirtiotraditionalmemoryballoondevice)), and Tart 2.42.0 sets up none: it sets the guest's processor count and memory size and nothing else for either ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)). So plan for a guest to keep whatever memory it has touched until it stops. On the test host, every macOS guest had touched all of its memory by the time its runner was listening, while idle Linux guests had touched less than they were given, except at 1 GB.

sand does not add up the memory of the VMs it may run, and it does not compare their sizes with the host's memory. Only Tart checks a size, and only against the image's minimum, as described under [The smallest sizes](#the-smallest-sizes).

### Processor cores

Apple documents a lowest and a highest processor count for one VM, and a default based on the number of processors in the host ([cpuCount](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/cpucount)). It does not say whether the cores of all running VMs together may add up to more than the host has, and no public source was found that says so either way. On the 8-core test host, three VMs with 12 cores between them ran for minutes at a time, and five VMs with 20 cores between them ran for about three minutes, all with short jobs. Two loaded guests with 8 cores between them kept nearly every core they were given busy, as [Several runners under load](#several-runners-under-load) shows.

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

The memory figure that matters is the process's footprint, which `footprint` reports as `phys_footprint`. The man page says it emphasizes memory "considered "dirty" by the operating system kernel for purposes of accounting", and that a process's footprint "is equal to the total of all Dirty memory associated with that process", which includes memory the kernel has compressed or swapped out ([footprint(1)](https://keith.github.io/xcode-man-pages/footprint.1.html)). The resident size that `ps` reports was larger than the footprint in every reading, by about 1,850 to 2,660 MiB for macOS guests and 780 to 1,120 MiB for Linux guests. With three guests running, two macOS guests at 8 GB and one Linux guest at 4 GB, the resident sizes added up to 24,085 MiB on a host with 24,576 MiB, while swap stayed at 20 MiB. So the resident size is not a figure to add up, and this page uses the footprint.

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

A macOS guest took within about 35 MiB of the memory it was given, at every size. An idle Linux guest took less than it was given, except at 1 GB, where it took all of it and 14 MiB more. Under load, the guests that were read took no more than this, as [A busy guest](#a-busy-guest) shows.

The host also needs memory of its own. With no VM running, the host's active and wired memory together read between 1,152 and 5,683 MiB over the whole of the testing, 2,498 MiB on average, by `vm_stat` every 15 seconds. sand's own resident size stayed at or below 245 MiB.

The free percentage from `memory_pressure` fell to between 84 and 86 in the run with [five VMs at once](#five-vms-at-once) and the minutes after it, and to between 82 and 89 in the load mix of two macOS guests and one Linux guest under [Several runners under load](#several-runners-under-load). In every other reading, with up to four VMs, it stayed between 91 and 96 percent, even with two macOS guests that took about 8,160 MiB each. It did not follow what the guests took, so it is not a figure to size a host by.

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

With jobs that only wait, a guest that is starting up is what kept the host busy. With a single VM running, the highest reading of all VM processes together was 428% of one core, while a macOS guest was starting up and its runner was not listening yet. A guest busy with a job uses far more, as [A busy guest](#a-busy-guest) shows.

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

### A busy guest

The figures above are of guests whose job only waited. To see a busy guest, a load job started one shell loop per core that kept that core busy for 90 seconds, wrote 2 GiB from `/dev/urandom` to a file on the guest's disk while the loops ran, and then waited 30 seconds. It ran once in a guest alone at three sizes, with the same readings as above: one when the runner started listening, one 45 seconds later, inside the busy 90 seconds, and one 100 seconds after the first, when the busy part was over. The busy columns below come from the second reading, and the idle columns from the facts job in the tables above, at the end of the job for the footprint and over its last 90 seconds for the processor:

| Guest | Footprint idle, MiB | Footprint busy, MiB | Share of cores idle | Share of cores busy | Free space lost idle | Free space lost busy |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 2 cores, 6144 MiB | 6110 | 6110 | 9.0% | 99.9% | 1.0 GiB | 3.0 GiB |
| macOS, 2 cores, 4096 MiB | 4122 | 4117 | 10.1% | 89.3% | 1.0 GiB | 3.0 GiB |
| Linux, 1 core, 1024 MiB | 1038 | 1038 | 3.3% | 100.8% | 0.7 GiB | 2.7 GiB |

The busy share of cores is the processor time of the VM process between the first and the second reading, divided by the elapsed time and by the cores, so it starts a few seconds before the job's busy part. The footprint hardly moved under load: the macOS guests read 6,110 to 6,111 and 4,117 MiB at all three readings, and the Linux guest read 1,038 MiB at the first two (it had stopped by the third). These three guests had already taken all of their memory while idle. The free space lost while busy was 2.0 GiB more than while idle at each size, the size of the file the job wrote, and all of it came back once the VM was deleted. Inside the Linux guest, the root file system went from 5 GB in use to 6.8 GB.

The footprint of a busy Linux guest that had memory to spare while idle (4 cores and 4 GB, 2 and 2, 1 and 2) was not read. The resident size of a 4-core, 4 GB Linux guest rose from 2,891 MiB when idle to 6,929 MiB under load, more than the 4,096 MiB it was given, so it includes host memory that is not the guest's and cannot show how much the guest itself took, as the [memory figures](#memory-1) of one guest explain. Count all of a Linux guest's memory.

The same job in a guest alone at the image defaults, with the host read every 15 seconds, kept the VM process at up to 405% of one core for 4 cores given, for both macOS and Linux, and cost 3.0 GiB of free space for macOS and 2.7 GiB for Linux, as the first rows of the table under [Several runners under load](#several-runners-under-load) show.

## The smallest sizes

sand passes `vm.hardware.cpuCores`, `vm.hardware.ramGb` and `vm.diskSizeGb` to `tart set` after the clone and before the boot. `ramGb` is a whole number, and sand gives Tart `ramGb` × 1024 megabytes, so `ramGb: 6` is 6144 MiB and the smallest memory sand can ask for is 1 GB. None of the three keys has a default in sand: when a type sets none of them, sand passes no size to `tart set`, and the guest keeps the size its image records. The two images recorded these:

| Image | Cores | Memory, bytes | Smallest cores recorded | Smallest memory recorded, bytes |
| --- | ---: | ---: | ---: | ---: |
| `macos-tahoe-base` | 4 | 8589934592 | 2 | 4294967296 |
| `ubuntu` | 4 | 4294967296 | 4 | 4294967296 |

For a macOS VM, Tart takes the smallest size from Apple's requirements for that version of macOS when it creates the VM ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)), and Apple says that running macOS with less memory than that "results in undefined behavior" ([minimumSupportedMemorySize](https://developer.apple.com/documentation/virtualization/vzmacosconfigurationrequirements/minimumsupportedmemorysize)). Tart refuses fewer cores or less memory than the recorded minimum only for macOS guests ([VMConfig.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VMConfig.swift)). The Linux figures are what Tart writes for every Linux VM it creates ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)), and Tart does not hold a Linux guest to them. Tart also gives a new macOS VM at least 4 cores, with the comment "allocate at least 4 CPUs because otherwise VMs are frequently freezing" ([VM.swift](https://github.com/openai/tart/blob/2.42.0/Sources/tart/VM.swift)). The 2-core macOS guests on the test host ran their short jobs and a load job that kept both cores busy for 90 seconds, but that says nothing about a long one.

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

A Linux guest below 1 GB cannot be asked for, and macOS at 2 GB and 1 GB was not tried once 3 GB had been refused. The smallest sizes that worked, a Linux guest with 1 core and 1 GB and a macOS guest with 2 cores and 4 GB, also passed the load job of [A busy guest](#a-busy-guest), as did a macOS guest with 2 cores and 6 GB. That job keeps the cores busy and writes a file, but it was not made to use much memory, so whether 1 GB is enough for a job that needs memory is still open.

Tart refused the two macOS sizes, and a disk smaller than the image's, with these messages:

```
Error: LessThanMinimalResourcesError: VM should have 4294967296 bytes of memory at minimum (requested 3221225472)
Error: LessThanMinimalResourcesError: VM should have 2 CPU cores at minimum (requested 1)
new disk size of 10 GB should be larger than the current disk size of 20 GB
```

sand logs such a refusal once as an error, naming the key to change, and stops booting VMs for that route until the config is reloaded or sand restarts. For an on-demand route the line reads `tart refuses vm.hardware.ramGb: "<Tart's message>"; <route> boots no on-demand VM until the config is reloaded or sand restarts, and its jobs stay queued`, with `vm.hardware.cpuCores` or `vm.diskSizeGb` in place of `vm.hardware.ramGb` when that is the key Tart refused. A warm runner logs `tart refuses <key>: "<Tart's message>"; <VM name> boots no VM until the config is reloaded or sand restarts` and gives up its macOS slot. The build that ran on the test host was older and kept trying a refused size, backing off 10, 20 and then about 40 seconds after each refusal, until the job was cancelled after its third attempt.

## Several runners at once

The largest mix that ran on the test host for minutes at a time was two macOS guests with 4 cores and 8 GB each and one Linux guest with 4 cores and 4 GB, so 12 cores and 20 GB given to guests on an 8-core host with 24 GB. A larger one, with five VMs, ran for about three minutes, as [Five VMs at once](#five-vms-at-once) describes. The three ran together for about two minutes with short jobs, and two macOS guests of that size ran next to a Linux guest for another two minutes later on. Readings every 15 seconds while three guests were running:

| Reading | The first window | The second window |
| --- | --- | --- |
| Swap in use | 20.00 MiB throughout | 20.00 MiB throughout |
| Compressed memory, highest | 757 MiB | 451 MiB |
| One-minute load average | 1.95 to 4.80 | 3.39 to 4.49 |

The jobs in these mixes overlapped only briefly: the two macOS jobs of the first window ran together for 32 seconds, and the Linux job had finished before either of them started. So these readings show that the three guests fit in memory side by side while booted and nearly idle. Busy guests are under [Several runners under load](#several-runners-under-load). At one moment four VMs ran together, two macOS and two Linux, when an older build of sand booted one Linux VM more than it needed, and swap stayed at 20.06 MiB then too.

Starting up is where guests got in each other's way. From the moment sand reached a macOS guest over SSH to the moment its runner was listening took 47 to 52 seconds in four starts on its own and 89 to 93 seconds in four starts where two macOS guests started together, all at 4 cores and 8 GB. In the size trials, a macOS guest alone took 28.8 to 52.6 seconds, one start per size. A Linux guest took 6.3 to 7.3 seconds from boot to SSH and 9.3 to 12.3 seconds more until its runner was listening, at every size tried.

When three macOS jobs came in for two slots, the third one waited and was not refused. In two tries with one warm macOS runner and room for two macOS VMs, the three jobs waited 1, 113 and 136 seconds, and 1, 93 and 131 seconds, and all of them passed.

### Several runners under load

The load job of [A busy guest](#a-busy-guest) also ran in guests at the image defaults, macOS with 4 cores and 8 GB and Linux with 4 cores and 4 GB, in five mixes, each started only once no VM was left from the one before. The host was read every 15 seconds, by summing the `%cpu` that `ps` reports for every VM process, by `vm_stat` for compressed memory, by `sysctl` for swap and the one-minute load average, and by `df` for the data volume's free space. The `%cpu` of `ps` is "a decaying average over up to a minute of previous (real) time" ([ps(1)](https://keith.github.io/xcode-man-pages/ps.1.html)), and 100% is one core. The table uses only the readings taken while every guest of the mix was in its busy 90 seconds, from one second after the last guest printed its core count to 88 seconds after the first one did, which gave five or six readings per mix:

| Mix | Cores given | VM processes, highest | One-minute load average, highest | Compressed memory, highest | Swap | Free space, lowest |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| One Linux | 4 | 405% | 4.27 | 290 MiB | 0.00 MiB | 235.4 GiB |
| Two Linux | 8 | 746% | 10.43 | 290 MiB | 0.00 MiB | 232.8 GiB |
| One macOS | 4 | 405% | 5.15 | 290 MiB | 0.00 MiB | 235.1 GiB |
| Two macOS | 8 | 753% | 9.08 | 289 MiB | 0.00 MiB | 232.1 GiB |

With no VM running, the host read 290 MiB of compressed memory, no swap and 238.1 GiB free, and it read 238.1 GiB free again after each mix, once its VMs had been deleted. So one or two busy guests did not add to compressed memory or swap, even two macOS guests with 16 GB between them, and the free percentage from `memory_pressure` stayed at 94 or 95. A busy guest kept all four of its cores busy, and two busy guests with 8 cores between them kept the VM processes at 746% and 753% of one core on the 8-core host. Running two at once showed in how long the job took to write its 2 GiB, from its own log: 15.9 seconds in a macOS guest alone and 30.5 and 30.3 seconds in two at once, and 4.1 seconds in a Linux guest alone and 5.0 and 5.5 seconds in two at once. The two guests of a pair shared both the host's cores and its disk, and these readings cannot tell which of the two slowed the write. The two Linux guests also had all 8 cores between them, yet their writes were only 22 to 34 percent slower. Each job's busy loops stop after 90 seconds by the clock, so every job took 121 to 123 seconds whatever the mix, and its length says nothing about how much it was slowed.

The fifth mix was two macOS guests and one Linux guest, started together, but it never had a moment when all three were loaded. The Linux guest was ready first, and its busy 90 seconds were over before either macOS guest began its own, so the summary of the mix has no readings with all three busy. While the Linux guest was busy, both macOS guests were starting up, and the readings showed up to 716% for the VM processes, a one-minute load average of up to 26.45 and compressed memory of up to 2,877 MiB. In the one reading taken with both macOS guests busy and the Linux guest still running, after its busy part, the VM processes read 768%, compressed memory 3,358 MiB and the free percentage 82. Once the Linux VM had gone, compressed memory stayed between 1,623 and 1,769 MiB while the two macOS guests were busy. Swap stayed at 0.00 MiB throughout, the lowest free space was 232.1 GiB, and all three jobs passed.

### Five VMs at once

To find where the host stops coping, a run kept two warm macOS runners at 4 cores and 8 GB and started Linux guests at 4 cores and 4 GB in steps, each with a job that held its runner for 180 seconds and did little else. It was to stop at the first sign of trouble: the free percentage from `memory_pressure` under 10, swap over 8,000 MiB, an `ssh` command that took more than 30 seconds, or a VM that failed to start. Readings came every 30 seconds:

| Step | VMs running | Free percentage, lowest | Compressed memory, highest | Swap, highest | VM processes, highest |
| --- | --- | ---: | ---: | ---: | ---: |
| Two warm macOS runners | 2 | 96 | 0 MiB | 0.00 MiB | 78% |
| One Linux job | 3 | 94 | 305 MiB | 0.00 MiB | 435% |
| Three Linux jobs | up to 5 | 84 | 2,708 MiB | 0.00 MiB | 525% |

At the third step, five VMs ran: the two macOS ones and three Linux ones, with 28 GB and 20 cores between them on a host with 24 GB and 8. The third Linux VM booted, and Tart reported it as running, but it never got an IP address. sand asked Tart for the address three times, waiting up to three minutes each time, got `no IP address found` each time, and then logged `failed during boot: the VM got no IP address`, stopped the VM and deleted it. It then booted a replacement for the same job, which got its address at once and had its runner listening 16 seconds after it began to boot. The job had waited 586 seconds, nearly ten minutes, in GitHub's queue, and it passed, as did the other two. The records do not show why that VM got no address, and no `ssh` command took longer than 3 seconds. Because a VM had failed to start, the run stopped there, so five Linux guests next to the two macOS ones, seven VMs in all, were not tried. sand now waits once, for at most 90 seconds, or 120 seconds on Softnet where the address comes from the guest agent, and then replaces the VM.

### Two Swift builds at the same time

The closest the testing came to a heavy job was `swift build -c release` of sand itself in a macOS guest with 4 cores and 8 GB, once alone and once in two such guests at the same time:

| Build | Wall time | User time | Waited for a runner |
| --- | ---: | ---: | ---: |
| Alone | 1m44.705s | 2m3.866s | 1 s |
| Together, the one that started first | 2m16.926s | 2m38.547s | 12 s |
| Together, the one that started second | 2m7.877s | 2m41.391s | 95 s |

The two builds took 22 and 31 percent longer than the one alone. Their release steps overlapped for only 55 seconds, by GitHub's step times, which have a resolution of one second. Both jobs were queued at the same moment, and the second one waited 95 seconds for a runner, so a second macOS guest was most likely starting up during the first minute and a half of the first build, and these figures cannot separate the effect of the other build from the effect of that start-up. User time was only about 1.2 times wall time in the build alone, so the build kept little more than one of its four cores busy on average. Inside the guest, the build left 533 MB in `.build`, and the guest's data volume went from 9.4 GiB in use and 17 GiB free to 10 GiB in use and 16 GiB free.

The host was read every 15 seconds during the builds, in the same way as under [Several runners under load](#several-runners-under-load). Seven readings fell within the release step of the build alone, and three within the 55 seconds when both release steps ran:

| Release step | Readings | VM processes, highest | Compressed memory | Swap | Free percentage, lowest |
| --- | ---: | ---: | ---: | ---: | ---: |
| The build alone | 7 | 398% | 0 MiB | 0.00 MiB | 96 |
| Both builds at once | 3 | 331% | 0 MiB | 0.00 MiB | 96 |

In the build alone, the VM process read 100 to 214% in six of the seven readings and 398% in the last one, which agrees with the user time above. With both builds running, the two VM processes together read 219 to 331%, less than half of the host's cores. While the first build ran next to the second guest starting up, they read up to 479%. Compressed memory and swap stayed at zero from the start of the build alone to the end of the two together.

## Working out a config for a host

There is no formula from these figures, but the sums below show what to compare. Add up, for the most runners of each type that can run at once:

- Memory: the memory given to each guest. A macOS guest takes all of it from the start. A Linux guest may take less while idle, but count all of it, since the footprint of a busy Linux guest with memory to spare was not read, as [A busy guest](#a-busy-guest) says. Then leave room for the host itself.
- Cores: the cores given to each guest, next to the host's cores. Going over did not stop anything on the test host with short jobs. Two loaded macOS guests with all 8 of the host's cores between them each took about twice as long to write a file as one alone, as [Several runners under load](#several-runners-under-load) describes.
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

The guests measured at these sizes took 6,110 MiB for each macOS guest, idle and busy alike, and up to 1,649 MiB for each idle Linux guest, so 15,518 MiB between them while idle. A busy Linux guest at 2 GB was not read, so with all of its memory counted the four take 16,316 MiB. The 8,192 MiB left is more than the host's own use with no VM running, which averaged 2,498 MiB and was 5,683 MiB at its highest. Two busy macOS guests with 16 GB between them, as much as this config gives all four, added nothing to compressed memory or swap. Mixes that gave their guests 20 GB and 28 GB ran without swapping, but compressed memory rose to 3,358 and 2,708 MiB at their highest, and those guests were not all busy at once. The cores add up to exactly what the host has, so four guests that each keep both of their cores busy leave none for the host itself. Two busy macOS guests with 8 cores between them kept the VM processes at up to 753% of one core, and each took about twice as long to write a file as one alone, so expect busy jobs to slow each other down.

This config allows four VMs at once. The test host ran three for minutes at a time and five for about three minutes, all with jobs that did little, and one of the five never got an IP address, as [Five VMs at once](#five-vms-at-once) describes. Four busy guests at once were not tried, and nothing showed the Virtualization framework's limit on running VMs.

## Measuring on your own host

The readings of one guest above came from a script that only reads, run on the Mac as the user that runs sand while exactly one guest was running. `footprint` needs root only for a process another user owns ([footprint(1)](https://keith.github.io/xcode-man-pages/footprint.1.html)), and on the test host it read the VM processes without `sudo`. These are the commands it ran, in the order it first ran them, leaving out `du` and `top`, which it ran only to cross-check other figures:

```
tart list --source local
pgrep -f 'com\.apple\.Virtualization\.VirtualMachine'
tart get <vm name>
ps -o rss=,pcpu=,time=,etime= -p <pid>
footprint --noCategories -f bytes -p <pid>
df -k /System/Volumes/Data
```

`pgrep` finds the VM's process, and with one guest running there is exactly one. `tart get` shows the cores and memory the VM was given. `footprint` prints `phys_footprint` in bytes, which is the figure in the memory table, and `phys_footprint_peak`. `ps` gives the resident size in KiB, and the processor time and the time since the process started, so the share of the guest's cores between two readings is the difference in processor time divided by the difference in elapsed time and by the cores. `df` gives the data volume's free space in KiB, which is the figure to compare before, during and after a job. Take three readings during a job: when the runner starts listening, in the middle, and near the end. Then take one more `df` after the VM has been deleted, to see that the space came back.

To see the host as a whole, with any number of guests, the readings every 15 seconds came from these, which also show swap and compressed memory:

```
memory_pressure -Q
sysctl vm.swapusage vm.loadavg
vm_stat
ps -axo pcpu=,rss=,comm=
df -k /System/Volumes/Data
```

Compressed memory is the "Pages occupied by compressor" line of `vm_stat` times its page size. The processor figure for the VMs is the sum of the `%cpu` column over the lines of `ps` whose command ends in `com.apple.Virtualization.VirtualMachine`, and since that column is an average over up to a minute, a short burst shows up smaller and a little late.

The load in [A busy guest](#a-busy-guest) came from a job step like this one, which you can run on your own runners to see what your host does with guests that keep every core busy:

```sh
n=$(getconf _NPROCESSORS_ONLN)
echo "cores: $n"
for i in $(seq "$n"); do ( end=$(( $(date +%s) + 90 )); while [ "$(date +%s)" -lt "$end" ]; do :; done ) & done
dd if=/dev/urandom of=fill.bin bs=1048576 count=2048 2> /dev/null
ls -l fill.bin
df -h . | tail -1
wait
sleep 30
```

It was not made to use much memory, so a job of your own that does is the reading this page still lacks.
