# Keeping jobs away from the Mac

A CI job runs in a Tart VM, but the VM sits on a small network that the Mac itself is part of. So the question this page answers is whether a job can keep its access to the internet, and to the local network where that is wanted, while being kept away from services that run on the Mac: a dev server, a database, file sharing, or the Mac's own Remote Login.

The short answer: on Softnet runners, sand does it for you, because `vm.run.softnetBlockHost` is on whenever `softnet: true` is, unless you set it to `false`. On Tart's default network, sand has no setting for it, and the options are to bind the Mac's services to loopback or to set up a firewall rule yourself, as described at the end of this page.

Where this page says something was measured, it was tested on an EC2 Mac (M2, macOS 26.7, Tart 2.42.0, Softnet 0.26.0) with a test listener on the Mac and jobs in Linux and macOS guests. For those tests the six rules were written into the config by hand, before `softnetBlockHost` existed, so what was measured is the rules and not the key that now writes them. Everything else was read from the source or documentation it links to, and anything that only a test on a real Mac can settle is marked as not verified.

## What a guest can reach

Apple's `vmnet.h` in the macOS SDK says that an interface in vmnet's shared mode or host mode can communicate with the native host, which is the Mac ([vmnet](https://developer.apple.com/documentation/vmnet)). Tart's default network shares the Mac's connection through NAT ([VZNATNetworkDeviceAttachment](https://developer.apple.com/documentation/virtualization/vznatnetworkdeviceattachment)), and Softnet filters a guest's packets in front of the same kind of network ([Softnet](https://github.com/openai/softnet/blob/0.26.0/README.md)). So any filter has to sit either in Softnet or on the Mac.

| From the guest, to | Tart's default network | Softnet with `softnetBlockHost: false` | Softnet with `softnetBlockHost`, the default |
| --- | --- | --- | --- |
| A service on the Mac at the gateway address | Yes, measured | Yes, measured. Softnet lets the gateway through so that SSH into the VM works ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)) | No, measured on TCP port 18081, from a Linux and from a macOS guest |
| Name lookups through the gateway | Yes, measured | Yes, measured | Yes, measured |
| The Mac's LAN, VPN or Tailscale address | Yes, measured at the address of the Mac's own network interface, where a guest reached the test listener. The Mac accepts packets for any of its addresses while IP forwarding is on ([ip_input.c](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/netinet/ip_input.c)). A VPN or Tailscale address was not tried | No unless a range you allow contains that address, read from source: Softnet drops destinations that are not globally routable, apart from the gateway ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs), [is_global](https://github.com/JakubOnderka/ip_network/blob/master/src/ipv4_network.rs)) | No, measured at the address of the Mac's own network interface. A range you allow that contains such an address opens it again, which is read from source and not verified |
| The Mac over IPv6 | Likely, not verified | No, read from source: Softnet forwards only ARP and IPv4 from the guest ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)) | No, read from source |
| Multicast listeners on the Mac, such as mDNS | Not verified | Passes Softnet, read from source, because `is_global` does not exclude 224.0.0.0/4 ([ipv4_network.rs](https://github.com/JakubOnderka/ip_network/blob/master/src/ipv4_network.rs)). Whether the Mac receives it is not verified | No, read from source: the built-in `out 224.0.0.0/4` block |
| A service bound only to 127.0.0.1 or ::1 | No, because the packet arrives on the VM's bridge and not on loopback. Not verified on a real host | No, as on the default network. Not verified on a real host | No. Not verified on a real host |
| Another guest | No, measured | No, measured | No. Measured toward a guest on Tart's default network, also with that network's range allowed. Read from source for another Softnet guest |
| Other machines on the LAN | Yes, read from docs: through the Mac's NAT ([VZNATNetworkDeviceAttachment](https://developer.apple.com/documentation/virtualization/vznatnetworkdeviceattachment)). Not verified on a real host | No unless allowed, read from source ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)) | No unless allowed, read from source |
| The internet | Yes, measured | Yes, measured | Yes, measured on `github.com`, `ghcr.io`, `1.1.1.1` and `1.0.0.1` on port 443 |
| EC2 instance metadata at 169.254.169.254 | Blocked only with sand's pf rules from [ec2-mac.md](ec2-mac.md#blocking-guests-from-the-metadata-address), as that page describes. Not measured for this page | Blocked, measured: a job in a Linux and in a macOS guest got no answer. Read from source, it is Softnet that drops the request, because a link-local address is not globally routable | Blocked, measured in the same way |

Two channels to the Mac are not network traffic at all, and nothing on this page touches them: directory mounts (`vm.mounts`, especially with `mode: rw`) and the clipboard. "Away from the Mac" here means away from the Mac's network services.

## Softnet runners: `softnetBlockHost`

With `softnet: true` under `vm.run`, and unless you also set `softnetBlockHost: false`, sand puts these rules in front of your own Softnet entries:

```
softnetBlock: ["out @host", "out proto tcp @host port 1:65535", "out proto udp @host port 1:65535", "out 224.0.0.0/4"]
softnetAllow: ["out proto udp @host port 53", "out proto tcp @host port 53"]
```

`@host` is the gateway address Softnet picks for each boot, so the rules never need to know it in advance ([rules.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs)). Softnet ranks a rule with a port above one without, then a longer prefix, then a rule with a protocol, then a narrower port range, and a block wins a tie ([rules.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs), [Softnet's help](https://github.com/openai/softnet/blob/0.26.0/src/main.rs)). That is why the block comes in the port-range form: a plain `out @host` has no port, so a broad allow such as `out proto tcp port 443` would outrank it and open that port on the Mac. With `port 1:65535` on the gateway's own address, the block outranks every broader allow, while the narrower port 53 allows still win for name lookups. The multicast block is there because Softnet would otherwise let multicast through.

On the EC2 Mac, with exactly these rules, sand reached Linux and macOS guests over SSH, and the runners registered and ran their jobs: a Linux job started 20 seconds after it was created and a macOS job 89 seconds after. Name lookups worked, and `github.com`, `ghcr.io`, `1.1.1.1` and `1.0.0.1` answered on port 443. The test listener on the Mac gave no answer to either guest, at the gateway or at the address of the Mac's own network interface, while jobs on Tart's default network reached it at both. A job that did nothing for seven minutes ended normally on each guest, a job on the macOS guest that used `actions/checkout` and `actions/upload-artifact` passed, and three Softnet VMs with different rule sets ran side by side.

Next to entries of your own, the rules behaved as Softnet's ranking says. With `out proto tcp port 18081` allowed, the Mac's listener on that port stayed out of reach. With `out proto tcp @host port 18081` allowed, the guest reached it, and the listener's log showed that guest only. Address ranges without a direction (`1.1.1.1/32` allowed, `1.0.0.0/24` and `1.1.1.0/24` blocked) gave the same result next to the rules as they do alone. In that test the ranges were passed as written, not with `out` in front as sand passes them when the key is in force, so the rewritten form was not part of what was measured.

What the rules keep, read from Softnet's source:

- The internet, and DHCP, which Softnet answers itself before any rule applies ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)).
- sand's SSH into the guest. A connection the Mac starts meets no incoming rule, so Softnet lets it in and tracks it, and the guest's replies match the tracked flow before any block is checked ([host.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/host.rs), [vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)).
- Whatever listens on the gateway's port 53, which is normally the Mac's DNS proxy. A resolver you run yourself on all addresses of the Mac is reachable too.

What they change, also read from the source:

- Any rule with a direction switches Softnet to its stateful mode for the whole VM ([rules.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs)). In that mode Softnet tracks the guest's flows in a table of at most 32,768 entries ([flows/mod.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/mod.rs)). An idle TCP flow expires after 5 minutes and an unanswered connection attempt after 60 seconds ([tcp.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs)), and only the side that started a flow keeps it fresh ([README](https://github.com/openai/softnet/blob/0.26.0/README.md)). sand's SSH sends a keepalive every 30 seconds, so its own sessions stay fresh.
- Traffic to a range you allow is tracked from then on, so packets Softnet cannot track, such as IP fragments or ICMP other than ping, are dropped there ([vm.rs](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs)). The same goes for a connection the guest opened to a range you allow, such as a GitHub Enterprise Server on a private address: if the guest sends nothing on it for 5 minutes, its flow expires and the guest's next packet on it is dropped, because only the side that started a flow keeps it fresh. Traffic to the internet that no allow entry names is not affected. This is read from source and has not been tried.
- A rule without a direction applies to incoming traffic as well in the stateful mode. sand handles that for you: when none of your entries has a direction, it puts `out` in front of each one, which keeps the outgoing rule and leaves out the copy for incoming traffic. When one of your entries already has a direction, Softnet was in the stateful mode before, so sand passes your entries as written.

To let jobs use one service on the Mac, add an allow entry for its port, such as `out proto tcp @host port 8080`. It outranks the built-in block because its port range is narrower, and it opens only TCP on that port. A range such as `out proto tcp @host port 8000:8100` works the same way. A TCP or UDP allow on `@host` without a port, or with every port, opens nothing, and `sand validate` warns about it. `out proto icmp @host` does open ping to the Mac, because the port blocks do not apply to ICMP and a rule with a protocol outranks the plain `out @host` block. To close name lookups as well, add `out proto udp @host port 53` and `out proto tcp @host port 53` to `softnetBlock`, where they cancel the built-in allows. An allow with a port that also covers multicast addresses, such as `out proto udp port 5353`, reopens multicast on that port, because the built-in multicast block has no port.

What the rules do not cover:

- An address of the Mac that is globally routable, on any interface. Softnet's own rules let the guest reach global addresses, so each such address needs its own block, such as `out 203.0.113.10/32`.
- An address of the Mac inside a range you allow, for example the VPC's range on an EC2 Mac, allowed so that jobs reach a GitHub Enterprise Server in the same VPC. The allow lets the guest's packets through to that address, and the Mac accepts them for any of its addresses while IP forwarding is on ([ip_input.c](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/netinet/ip_input.c)). Such an address needs its own block, such as `out 10.0.1.5/32`, and if you also allow a port broadly, a block in the same form as the built-in ones, such as `out proto tcp 10.0.1.5/32 port 1:65535`. This is read from source and not verified.
- A guest that connects to the instance's public IP. That connection leaves through the Mac's NAT and comes back in, a path that Softnet and these rules do not see, so security groups or the router decide it. Not verified.

Softnet 0.26.0 is the only version known to work with these rules, because it is the only one that has been read and run. Protocols and ports came in 0.25.0, but no release note mentions `@host`, so the first release that understands every built-in rule is not known ([release notes](https://github.com/openai/softnet/releases)). `softnet --version`, which came in 0.23.0, shows which one a host has. Softnet gives up when it cannot parse a rule ([main.rs](https://github.com/openai/softnet/blob/0.26.0/src/main.rs)), so on an older Softnet a VM with these rules is expected not to boot at all, rather than to run without them. The rules also need Tart 2.30.0 or later, because sand passes them with `--net-softnet-block`, which came in that release ([Tart releases](https://github.com/openai/tart/releases/tag/2.30.0)). Only Tart 2.42.0 has been read and run, and an older Tart is expected to reject the option, so the VM does not boot. Neither has been tried.

## Any network: bind the Mac's services to loopback

A service that listens only on 127.0.0.1 or ::1 cannot take a connection that arrives from a VM, because the connection arrives on the VM's bridge and not on loopback, and this needs no filter at all. That has not been tested on a real host. Some tools do that by default, for example [Vite](https://vite.dev/config/server-options) and [PostgreSQL](https://www.postgresql.org/docs/current/runtime-config-connection.html). Others listen on every address unless told otherwise, for example `next dev` ([Next.js CLI](https://nextjs.org/docs/app/api-reference/cli/next), use `-H 127.0.0.1`) and ports published by Docker ([port publishing](https://docs.docker.com/engine/network/port-publishing/), use `-p 127.0.0.1:8080:80`).

This also cuts off phones and other machines on the LAN that the service was meant for. It does not work for the Mac's own sharing services: Remote Login, File Sharing and Screen Sharing are started by launchd on every address, and their launchd definitions in `/System/Library/LaunchDaemons` set no address to listen on (`ssh.plist`, `com.apple.smbd.plist` and `com.apple.screensharing.plist`, as read on a Mac; see `SockNodeName` in `man launchd.plist`).

## Tart's default network: a firewall recipe

This recipe has never run on a real host. sand does not install it, and it is written down here as a starting point for someone who wants to try it, not as a tested setup.

The idea is a pf anchor next to the metadata block from [ec2-mac.md](ec2-mac.md#blocking-guests-from-the-metadata-address), loaded with `pfctl -a com.apple/051.sand-guest-host -f <file>`, that drops what a guest sends to any address of the Mac while letting through name lookups, DHCP and ping to the gateways. Apple says pf is not an API for software that is distributed widely, and lists use "as an advanced feature for users, site admins" ([TN3165](https://developer.apple.com/documentation/technotes/tn3165-packet-filter-is-not-api)).

```
guest_ifs = "{ bridge100 bridge101 bridge102 }"

table <sand_self> persist file "/private/var/db/sand/host-addrs"
table <sand_gw> persist file "/private/var/db/sand/guest-gateways"
table <sand_guest_nets> persist file "/private/var/db/sand/guest-nets"

pass out quick on $guest_ifs all

pass in quick on $guest_ifs inet proto udp from any port 68 to { <sand_gw> 255.255.255.255 } port 67
pass in quick on $guest_ifs proto { udp tcp } from any to <sand_gw> port 53
pass in quick on $guest_ifs inet proto icmp from any to <sand_gw> icmp-type echoreq
pass in quick on $guest_ifs inet6 proto ipv6-icmp from any to { fe80::/10 ff02::/16 } icmp6-type { routersol neighbrsol neighbradv 143 }

block drop in quick on $guest_ifs from any to <sand_gw>
block drop in quick on $guest_ifs from any to <sand_self>
block drop in quick on $guest_ifs from any to <sand_guest_nets>
block drop in quick on $guest_ifs inet from any to { 127.0.0.0/8 224.0.0.0/4 255.255.255.255 }
block drop in quick on $guest_ifs inet6 from any to { ::1 fe80::/10 ff00::/8 }
```

`guest_ifs` lists the VM bridges by name, because pf on macOS matches an interface by its exact name and has no interface groups ([pf_if.c](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/pf_if.c)). It must never name `bridge0`, which is Thunderbolt Bridge, or the Mac's own uplink. The `pass out` rule gives a connection the Mac starts toward a guest, such as sand's SSH, a state that its replies match, so the blocks do not catch them. The `pass in` rules allow DHCP, name lookups and ping, and IPv6 neighbour discovery, to the gateways only. The example lists only three bridges, but a bridge that is not in the list is not filtered at all, so list as many as the Mac may create; the research behind this page planned `bridge100` to `bridge131`. The anchor only does anything while pf is enabled. The metadata block's job turns pf on with `pfctl -E` when it is off, and on a Mac without that job something else has to. And it applies to every vmnet guest on the Mac, not only sand's, so VMs from other apps such as UTM lose access to the Mac's services too.

The three tables have to follow the Mac's addresses, which change when a VM starts, when the Mac gets a new DHCP lease, or when a VPN connects. The idea for keeping them current is a script that a root launchd job runs every few seconds, as the metadata block's job does. It reads `ifconfig` and writes three files: every IPv4 and broadcast address and every IPv6 address of the Mac that is not link-local, the IPv4 address of each `bridge1NN` interface (the gateways), and each bridge's network address with its prefix length. It writes the network address, such as `192.168.64.0/24`, and not the gateway with a prefix, because pf rejects a table entry with host bits set ([pf_table.c](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/pf_table.c)). It then loads the whole file when the anchor is empty, and otherwise swaps each table's contents with `pfctl -a <anchor> -t <table> -T replace -f <file>`, and checks every gateway with `-T test`, so that it fails loudly when one is missing.

Questions that are still open and matter to anyone who tries this:

- Whether Apple's `pfctl` accepts rules that name bridges that do not exist yet, and whether `icmp6-type 143` parses. Apple's `pfctl` source is not published, so `pfctl -nvf <file>` with only `bridge100` present is the first thing to check.
- Whether anything vmnet or Internet Sharing adds to pf, such as an `rdr` rule on a bridge or an anchor outside `com.apple`, runs before this anchor or changes what it sees. `pfctl -sn` and `pfctl -s Anchors -v` with a VM running would show it.
- Whether a guest on the default network can reach the Mac's LAN, Tailscale or IPv6 addresses at all before the rules. The source says it can, but that has not been measured.
- How long a new address goes unprotected before the next run of the script adds it to the tables, and whether a script driven by address change events is needed.
- Whether a guest can reach the Mac through its public address or a router's port forward, which this anchor does not see.
- Whether NAT sends guest traffic over the Mac's VPN or Tailscale routes, so that "the rest of the network" includes those networks.

A mistake in a firewall rule can cut off the Mac's own network access, including the SSH or Session Manager session you would use to fix it. Try this first on a machine you can reach another way, such as through a console or a second session, never on a Mac you can only reach over the network. Never run `pfctl -f /etc/pf.conf`, `pfctl -F all` or `pfctl -d` from a script that does this, because they remove or turn off every anchor Apple loads, including the metadata block.
