# Notes on guest and host isolation

These notes hold the evidence behind [Hardening a sand host](../guest-host-isolation.md) and the metadata block of the unattended install page: what was measured, what was read from source, and a firewall idea for Tart's default network that has never been tested. The versions that were read and run are Tart 2.42.0 and Softnet 0.26.0.

Where these notes say something was measured, it was measured in testing, with a listener on the Mac and jobs in Linux and macOS guests. For those tests the six rules were written into the config by hand, before `softnetBlockHost` existed, so what was measured is the rules and not the key that now writes them. Everything else was read from the source or documentation named here, and anything that only testing can settle is marked as not verified.

## Why a filter has to sit in Softnet or on the Mac

Apple's `vmnet.h` says that an interface in vmnet's shared mode or host mode can communicate with the native host, which is the Mac. Tart's default network shares the Mac's connection through NAT, and Softnet filters a guest's packets in front of the same kind of network. So any filter that keeps a guest away from the Mac has to sit either in Softnet or on the Mac itself.

## How each answer in the reach table is known

| From the guest, to | Tart's default network | Softnet with `softnetBlockHost: false` | Softnet with `softnetBlockHost`, the default |
| --- | --- | --- | --- |
| A service on the Mac at the gateway address | Yes, measured | Yes, measured. Softnet lets the gateway through so that SSH into the VM works (`vm.rs`) | No, measured on TCP port 18081, from a Linux and from a macOS guest |
| Name lookups through the gateway | Yes, measured | Yes, measured | Yes, measured |
| The Mac's LAN, VPN or Tailscale address | Yes, measured at the address of the Mac's own network interface, where a guest reached the test listener. The Mac accepts packets for any of its addresses while IP forwarding is on (`ip_input.c`). A VPN or Tailscale address was not tried | No unless a range you allow contains that address, read from source: Softnet drops destinations that are not globally routable, apart from the gateway (`vm.rs`, `is_global`) | No, measured at the address of the Mac's own network interface. A range you allow that contains such an address opens it again, which is read from source and not verified |
| The Mac over IPv6 | Likely, not verified | No, read from source: Softnet forwards only ARP and IPv4 from the guest (`vm.rs`) | No, read from source |
| Multicast listeners on the Mac, such as mDNS | Not verified | Passes Softnet, read from source, because `is_global` does not exclude 224.0.0.0/4. Whether the Mac receives it is not verified | No, read from source: the built-in `out 224.0.0.0/4` block |
| A service bound only to 127.0.0.1 or ::1 | No, because the packet arrives on the VM's bridge and not on loopback. Not verified in testing | No, as on the default network. Not verified in testing | No. Not verified in testing |
| Another guest | No, measured | No, measured | No. Measured toward a guest on Tart's default network, also with that network's range allowed. Read from source for another Softnet guest |
| Other machines on the LAN | Yes, read from Apple's documentation of NAT attachments. Not verified in testing | No unless allowed, read from source (`vm.rs`) | No unless allowed, read from source |
| The internet | Yes, measured | Yes, measured | Yes, measured on `github.com`, `ghcr.io`, `1.1.1.1` and `1.0.0.1` on port 443 |
| EC2 instance metadata at 169.254.169.254 | Blocked only with sand's pf rules from [unattended-install.md](../unattended-install.md#blocking-guests-from-the-metadata-address). Not measured for these notes | Blocked, measured: a job in a Linux and in a macOS guest got no answer. Read from source, it is Softnet that drops the request, because a link-local address is not globally routable | Blocked, measured in the same way |

## How Softnet ranks the rules

`@host` is the gateway address that Softnet picks for each boot, so the rules never need to know it in advance. Softnet ranks a rule with a port above one without, then a longer prefix, then a rule with a protocol, then a narrower port range, and a block wins a tie. Tart's own help still calls the lists CIDRs and says that the longest prefix wins, which is not how Softnet 0.26.0 ranks them.

That ranking is why the block comes in the port-range form. A plain `out @host` has no port, so a broad allow such as `out proto tcp port 443` would outrank it and open that port on the Mac. With `port 1:65535` on the gateway's own address, the block has a port and the longest prefix, so it outranks every broader allow, while the narrower port 53 allows still win for name lookups. The multicast block is there because Softnet would otherwise let multicast through, as the reach table shows.

The same ranking explains the rest of what the decision page says about opening ports:

- An allow such as `out proto tcp @host port 8080` outranks the built-in block because its port range is narrower, and it opens only TCP on that port. A range such as `out proto tcp @host port 8000:8100` works the same way.
- A TCP or UDP allow on `@host` without a port ranks below the port-range blocks, and one with every port ties with them and loses, so neither opens anything. `sand validate` warns about both.
- `out proto icmp @host` does open ping to the Mac, because the port blocks do not apply to ICMP and a rule with a protocol outranks the plain `out @host` block.
- An allow with a port that also covers multicast addresses, such as `out proto udp port 5353`, reopens multicast on that port, because the built-in multicast block has no port.

## What testing showed

With exactly these rules, sand reached Linux and macOS guests over SSH, and the runners registered and ran their jobs. A Linux job started 20 seconds after it was created and a macOS job 89 seconds after. Name lookups worked, and `github.com`, `ghcr.io`, `1.1.1.1` and `1.0.0.1` answered on port 443. The test listener on the Mac gave no answer to either guest, at the gateway or at the address of the Mac's own network interface, while jobs on Tart's default network reached it at both. A job that did nothing for seven minutes ended normally on each guest, a job on the macOS guest that used `actions/checkout` and `actions/upload-artifact` passed, and three Softnet VMs with different rule sets ran side by side.

Next to entries of their own, the rules behaved as Softnet's ranking says. With `out proto tcp port 18081` allowed, the Mac's listener on that port stayed out of reach. With `out proto tcp @host port 18081` allowed, the guest reached it, and the listener's log showed that guest only. Address ranges without a direction (`1.1.1.1/32` allowed, `1.0.0.0/24` and `1.1.1.0/24` blocked) gave the same result next to the rules as they do alone. In that test the ranges were passed as written, not with `out` in front as sand passes them when the key is in force, so the rewritten form was not part of what was measured.

## What the rules keep

These points were read from Softnet's source:

- The internet stays open, and so does DHCP, which Softnet answers itself before any rule applies (`vm.rs`).
- sand's SSH into the guest keeps working. A connection that the Mac starts meets no incoming rule, so Softnet lets it in and tracks it, and the guest's replies match the tracked flow before any block is checked (`host.rs`, `vm.rs`).
- Whatever listens on the gateway's port 53, which is normally the Mac's DNS proxy, stays reachable. A resolver that you run yourself on all addresses of the Mac is reachable too.

## What the rules change

These two points were read from Softnet's source and have not been tried:

- Any rule with a direction switches Softnet to its stateful mode for the whole VM (`rules.rs`). In that mode Softnet tracks the guest's flows in a table of at most 32,768 entries (`flows/mod.rs`). An idle TCP flow expires after 5 minutes and an unanswered connection attempt after 60 seconds (`flows/tcp.rs`), and only the side that started a flow keeps it fresh (Softnet's README). sand's SSH sends a keepalive every 30 seconds, so its own sessions stay fresh.
- Traffic to a range you allow is tracked from then on, so packets that Softnet cannot track, such as IP fragments or ICMP other than ping, are dropped there (`vm.rs`). The same goes for a connection that the guest opened to a range you allow, such as a GitHub Enterprise Server on a private address. If the guest sends nothing on it for 5 minutes, its flow expires and the guest's next packet on it is dropped, because only the side that started a flow keeps it fresh. Traffic to the internet that no allow entry names is not affected.

In the stateful mode, a rule without a direction applies to incoming traffic as well (`rules.rs`). sand rewrites your entries so that they keep their meaning. When none of them has a direction, sand puts `out` in front of each one, which keeps the outgoing rule and leaves out the copy for incoming traffic. When one of your entries already has a direction, Softnet was in the stateful mode before, so sand passes your entries as written. An entry that matches a built-in one is passed once.

With the key on, a block on a range that covers the gateway, such as `10.0.0.0/8`, does not cut off name lookups or sand's SSH. The built-in port 53 allows have a port, so they outrank the block. After the rewrite the block applies only to outgoing traffic, so it does not stop the Mac from opening sand's SSH, and the guest's replies match the tracked flow before any block is checked.

## What the rules do not cover, and why

- An address of the Mac that is globally routable, on any interface. Softnet lets the guest reach global addresses, so each such address needs its own block.
- An address of the Mac inside a range you allow. The allow lets the guest's packets through to that address, and the Mac accepts them for any of its addresses while IP forwarding is on (`ip_input.c`). That is why such an address needs its own block, and the port-range form as well when a port is allowed broadly. This is read from source and not verified.
- A guest that connects to the instance's public IP. That connection leaves through the Mac's NAT and comes back in, a path that Softnet and these rules do not see. This is not verified.

## Why the version floors are what they are

Softnet 0.26.0 is the only version known to work with these rules, because it is the only one that has been read and run. Protocols and ports came in 0.25.0, but no release note mentions `@host`, so the first release that understands every built-in rule is not known. `softnet --version` came in 0.23.0. Softnet gives up when it cannot parse a rule (`main.rs`), so on an older Softnet a VM with these rules is expected not to boot at all, rather than to run without them.

The rules also need Tart 2.30.0 or later, because sand passes them with `--net-softnet-block`, which came in that release. Only Tart 2.42.0 has been read and run, and an older Tart is expected to reject the option, so the VM does not boot. Neither failure has been tried.

## Loopback and the Mac's sharing services

That a service bound only to 127.0.0.1 or ::1 cannot take a connection from a VM follows from where the connection arrives, which is the VM's bridge and not loopback. It has not been tested.

Remote Login, File Sharing and Screen Sharing cannot be bound that way. launchd starts them on every address, and their job definitions in `/System/Library/LaunchDaemons` (`ssh.plist`, `com.apple.smbd.plist` and `com.apple.screensharing.plist`) set no address to listen on. `SockNodeName` in `man launchd.plist` is the key that would set one.

## Why the metadata rules name no interface

The metadata block in unattended-install.md is two pf rules that name neither an interface nor an address range. Tart's default network and Softnet each get a bridge of their own, and which one becomes `bridge100` depends on which starts first. In testing, Softnet took `bridge100` and the default network moved to `bridge101`. A rule tied to `bridge100` would then miss the default network's guests, and a rule tied to the default network's IPv4 range would still leave them the IPv6 address.

A rule without an interface catches every guest, because a guest's packet reaches pf as incoming on its bridge, whatever the bridge is called. The bridge does not filter its members' traffic by default (`if_bridge.c`). pf applies an `in` rule only to incoming packets, as "in or out" in `man pf.conf` says, so the Mac's own requests to the metadata service, which go out through its own network interface, never match the rules.

A VM started with `tart run --net-bridged` is the exception. Tart attaches it straight to the Mac's physical network interface instead of putting it behind the Mac's NAT, so the Mac does not route its traffic and the rules never see it. sand never starts a VM that way.

## An untested firewall idea for Tart's default network

> [!WARNING]
> A mistake in a firewall rule can cut off the Mac's own network access, including the SSH or Session Manager session you would use to fix it. Try this first on a machine you can reach another way, such as through a console or a second session, never on a Mac you can only reach over the network. Never run `pfctl -f /etc/pf.conf`, `pfctl -F all` or `pfctl -d` from a script that does this, because they remove or turn off every anchor Apple loads, including the metadata block.

This idea has never been tested. sand does not install it, and it is written down as a starting point for someone who wants to try it, not as a tested setup.

The idea is a pf anchor next to the metadata block from unattended-install.md, loaded with `pfctl -a com.apple/051.sand-guest-host -f <file>`, that drops what a guest sends to any address of the Mac while letting through name lookups, DHCP and ping to the gateways. Apple says that pf is not an API for software that is distributed widely, and it lists use "as an advanced feature for users, site admins".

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

`guest_ifs` lists the VM bridges by name, because pf on macOS matches an interface by its exact name and has no interface groups (`pf_if.c`). It must never name `bridge0`, which is Thunderbolt Bridge, or the Mac's own uplink. The `pass out` rule gives a connection that the Mac starts toward a guest, such as sand's SSH, a state that its replies match, so the blocks do not catch them. The `pass in` rules allow DHCP, name lookups, ping and IPv6 neighbour discovery, to the gateways only.

The example lists only three bridges, but a bridge that is not in the list is not filtered at all, so list as many as the Mac may create, for example `bridge100` to `bridge131`. The anchor only does anything while pf is enabled. The metadata block's job turns pf on with `pfctl -E` when it is off, and on a Mac without that job something else has to. The anchor also applies to every vmnet guest on the Mac, not only to sand's, so VMs from other apps such as UTM lose access to the Mac's services too.

The three tables have to follow the Mac's addresses, which change when a VM starts, when the Mac gets a new DHCP lease, or when a VPN connects. The idea for keeping them current is a script that a root launchd job runs every few seconds, as the metadata block's job does. The script reads `ifconfig` and writes three files: every IPv4 and broadcast address and every IPv6 address of the Mac that is not link-local, the IPv4 address of each `bridge1NN` interface (the gateways), and each bridge's network address with its prefix length. It writes the network address, such as `192.168.64.0/24`, and not the gateway with a prefix, because pf rejects a table entry with host bits set (`pf_table.c`). It then loads the whole file when the anchor is empty, and otherwise swaps each table's contents with `pfctl -a <anchor> -t <table> -T replace -f <file>`, and checks every gateway with `-T test`, so that it fails loudly when one is missing.

These questions are still open, and they matter to anyone who tries this:

- Does Apple's `pfctl` accept rules that name bridges that do not exist yet, and does `icmp6-type 143` parse? Apple's `pfctl` source is not published, so `pfctl -nvf <file>` with only `bridge100` present is the first thing to check.
- Does anything that vmnet or Internet Sharing adds to pf, such as an `rdr` rule on a bridge or an anchor outside `com.apple`, run before this anchor or change what it sees? `pfctl -sn` and `pfctl -s Anchors -v` with a VM running would show it.
- Can a guest on the default network reach the Mac's Tailscale or IPv6 addresses before the rules? Its LAN address was reachable in testing, and the source says the others are too, but they have not been measured.
- How long does a new address go unprotected before the next run of the script adds it to the tables, and is a script driven by address change events needed?
- Can a guest reach the Mac through its public address or a router's port forward, which this anchor does not see?
- Does NAT send guest traffic over the Mac's VPN or Tailscale routes, so that "the rest of the network" includes those networks?

## References

| What it shows | Source |
| --- | --- |
| An interface in vmnet's shared or host mode can communicate with the Mac | [Apple, vmnet](https://developer.apple.com/documentation/vmnet) |
| Tart's default network reaches the outside through the Mac's NAT | [Apple, VZNATNetworkDeviceAttachment](https://developer.apple.com/documentation/virtualization/vznatnetworkdeviceattachment) |
| Softnet lets the gateway through for SSH, drops destinations that are not globally routable, forwards only ARP and IPv4, answers DHCP itself and drops packets it cannot track on tracked ranges | [Softnet 0.26.0, `lib/proxy/vm.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs) |
| How Softnet ranks rules, what `@host` is, and that a rule with a direction turns on the stateful mode | [Softnet 0.26.0, `lib/proxy/rules.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs) |
| Softnet's help describes the ranking, and Softnet gives up on a rule it cannot parse | [Softnet 0.26.0, `src/main.rs`](https://github.com/openai/softnet/blob/0.26.0/src/main.rs) |
| A connection that the Mac starts is let in and tracked | [Softnet 0.26.0, `lib/proxy/host.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/host.rs) |
| The flow table holds at most 32,768 flows | [Softnet 0.26.0, `lib/proxy/flows/mod.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/mod.rs) |
| An idle TCP flow expires after 5 minutes and an unanswered attempt after 60 seconds | [Softnet 0.26.0, `lib/proxy/flows/tcp.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs) |
| Only the side that started a flow keeps it fresh | [Softnet 0.26.0, README](https://github.com/openai/softnet/blob/0.26.0/README.md) |
| Protocols and ports came in 0.25.0, `--version` in 0.23.0, and no release note mentions `@host` | [Softnet releases](https://github.com/openai/softnet/releases) |
| `is_global` does not exclude multicast | [ip_network, `ipv4_network.rs`](https://github.com/JakubOnderka/ip_network/blob/master/src/ipv4_network.rs) |
| Tart's help still calls the lists CIDRs and says that the longest prefix wins | [Tart 2.42.0, `Sources/tart/Commands/Run.swift`](https://github.com/openai/tart/blob/2.42.0/Sources/tart/Commands/Run.swift) |
| Tart added `--net-softnet-block` in 2.30.0 | [Tart 2.30.0 release](https://github.com/openai/tart/releases/tag/2.30.0) |
| A bridge does not filter its members' traffic by default | [xnu, `bsd/net/if_bridge.c`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/if_bridge.c) |
| A bridged VM is attached straight to one of the Mac's physical network interfaces | [Apple, VZBridgedNetworkDeviceAttachment](https://developer.apple.com/documentation/virtualization/vzbridgednetworkdeviceattachment) |
| The Mac accepts packets for any of its addresses while IP forwarding is on | [xnu, `bsd/netinet/ip_input.c`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/netinet/ip_input.c) |
| pf on macOS matches an interface by its exact name and has no interface groups | [xnu, `bsd/net/pf_if.c`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/pf_if.c) |
| pf rejects a table entry with host bits set | [xnu, `bsd/net/pf_table.c`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/pf_table.c) |
| pf is not an API for widely distributed software | [Apple, TN3165: Packet Filter is not API](https://developer.apple.com/documentation/technotes/tn3165-packet-filter-is-not-api) |
