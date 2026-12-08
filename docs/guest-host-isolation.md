# Hardening a sand host

A job in a VM can reach services that listen on the Mac, such as a dev server, a database or Remote Login, because the VM's network includes the Mac. On runners that use [Softnet](https://github.com/openai/softnet/blob/0.26.0/README.md), sand blocks that by default. On Tart's default network it cannot, so bind the Mac's services to 127.0.0.1 there, or run those runners on Softnet.

## What a guest can reach

| From the guest, to | Tart's default network | Softnet with `softnetBlockHost: false` | Softnet with `softnetBlockHost` (the default) |
| --- | --- | --- | --- |
| A service on the Mac at the gateway address | Yes | Yes | No |
| Name lookups through the gateway | Yes | Yes | Yes |
| The Mac's LAN, VPN or Tailscale address | Yes | No, unless a range you allow contains it | No, unless a range you allow contains it |
| The Mac over IPv6 | Assume yes | No | No |
| Multicast listeners on the Mac, such as mDNS | Assume yes | Assume yes | No |
| A service that listens only on 127.0.0.1 or ::1 | No | No | No |
| Another guest | Not in testing | No | No |
| Other machines on the LAN | Yes | No, unless you allow them | No, unless you allow them |
| The internet | Yes | Yes | Yes |
| EC2 instance metadata at 169.254.169.254 | Yes, unless the host has [the metadata block](ec2-mac.md#blocking-guests-from-the-metadata-address) | No | No |

> [!NOTE]
> Directory mounts (`vm.mounts`, especially with `mode: rw`) and the clipboard reach the Mac without going through the network, so nothing on this page limits them. Mount only what jobs need, and set `vm.run.noClipboard: true` to turn the clipboard off.

## Installing Softnet

If a runner in your config sets `vm.run.softnet`, install Softnet 0.26.0, which needs macOS 26 or later. This block uses `sudo`, because `softnet` runs as root through its setuid bit:

```sh
(
  cd "$(mktemp -d)" &&
  curl -fsSLO https://github.com/openai/softnet/releases/download/0.26.0/softnet.tar.gz &&
  echo "8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82  softnet.tar.gz" | shasum -a 256 -c - &&
  tar -xzf softnet.tar.gz softnet &&
  sudo install -d -m 755 /usr/local/bin &&
  sudo install -m 4755 -o root -g wheel softnet /usr/local/bin/softnet
)
```

Each command runs only when the one before it worked, so a download that fails the check installs nothing. The setup script installs the same release with `--softnet`.

Homebrew installs its own `softnet` with Tart, in `/opt/homebrew/bin` and without the setuid bit. Tart runs the first `softnet` it finds on `PATH`, so `/usr/local/bin` has to come before `/opt/homebrew/bin` in the `PATH` that sand runs with. The launchd job, the launch agent and the setup script set it in that order. Homebrew's shell setup puts its own folders first in Terminal, so before you run `sand` or `tart` there with Softnet, add `export PATH="/usr/local/bin:$PATH"` after the `brew shellenv` line in `~/.zprofile`, and check that `command -v softnet` prints `/usr/local/bin/softnet`. If Tart asks for a password to set the SUID bit on Softnet, it found Homebrew's `softnet`: press Control-C and fix `PATH`, because Tart would make that file in Homebrew's folder run as root.

## Softnet runners

The README's [VM run options](../README.md#vm-run-options) say what Softnet needs on the host. With `softnet: true` under `vm.run`, `softnetBlockHost` is on unless you set it to `false`, and sand then puts these rules in front of your own `softnetAllow` and `softnetBlock` entries:

```yaml
softnetBlock: ["out @host", "out proto tcp @host port 1:65535", "out proto udp @host port 1:65535", "out 224.0.0.0/4"]
softnetAllow: ["out proto udp @host port 53", "out proto tcp @host port 53"]
```

`@host` is the VM's gateway, which is the Mac's own address on the VM's network. The rules block every connection the guest starts toward the Mac except name lookups on port 53, and they block multicast, which Softnet would otherwise let through. The blocks are written with a port range so that a broad allow, such as `out proto tcp port 443`, cannot open the Mac. sand still reaches the guest over SSH, and the internet stays open. The line that sand logs for each Softnet VM, `VM <name> softnet: allow=... block=...`, shows the lists as sand passes them to Tart.

> [!WARNING]
> Do not set `softnetBlockHost: false` on a runner that runs code you do not trust. Without the rules, a job can reach every service that listens on all of the Mac's addresses, such as Remote Login and file sharing.

### Opening one port on the Mac

To let jobs reach one service on the Mac, allow its port under `vm.run`, for example `softnetAllow: ["out proto tcp @host port 8080"]`. That opens TCP on port 8080 and nothing else, because a rule with a narrower port range outranks the built-in block. A TCP or UDP allow on `@host` without a port, or with every port, opens nothing, and `sand validate` warns about it. To close name lookups as well, add `out proto udp @host port 53` and `out proto tcp @host port 53` to `softnetBlock`, where they cancel the built-in allows.

### What the rules do not cover

- An address of the Mac that is publicly routable, on any interface, needs a block of its own, such as `out 203.0.113.10/32`.
- An address of the Mac inside a range you allow, such as the VPC's range on an EC2 Mac, needs a block of its own too, such as `out 10.0.1.5/32`. If you also allow a port broadly, add the port-range form as well, such as `out proto tcp 10.0.1.5/32 port 1:65535`. This has not been tried, so check it from a job before you rely on it.
- A connection to the instance's public IP leaves through the Mac's NAT and comes back in, where Softnet does not see it, so your security groups or router decide whether it gets through.
- An allow with a port that multicast addresses also match, such as `out proto udp port 5353`, opens multicast again on that port.

### Connections to ranges you allow

The rules switch Softnet into a mode in which it tracks the flows of every range you allow. If the guest sends nothing on a connection to such a range for 5 minutes, for example to a GitHub Enterprise Server on a private address, Softnet forgets the connection and drops the guest's next packet on it. IP fragments and ICMP other than ping are dropped on those ranges too. Traffic to the internet that no allow entry names is not affected.

### Versions

`softnetBlockHost` needs Softnet 0.26.0 or later and Tart 2.30.0 or later. Softnet 0.26.0 is the only release known to understand every built-in rule, and Tart 2.30.0 added `--net-softnet-block`, which sand uses to pass them. `softnet --version` shows which Softnet a host has. An older Softnet or Tart is expected to refuse the rules, so the VM fails to boot instead of running without them.

## Tart's default network

sand has no block for Tart's default network, so its guests reach every service that listens on all of the Mac's addresses. To keep a service out of their reach, make it listen on 127.0.0.1 only. A connection from a VM arrives on the VM's bridge and not on loopback, so it cannot reach such a service. Some tools, such as Vite and PostgreSQL, listen on loopback by default, and others need a flag, such as `next dev -H 127.0.0.1` or `docker run -p 127.0.0.1:8080:80`. Binding to loopback also cuts off the other machines on your LAN that the service may have been meant for. In testing, a guest on that network did not reach a listener in another guest, and the listener accepted no connection.

> [!IMPORTANT]
> Remote Login, File Sharing and Screen Sharing always listen on every address of the Mac, and you cannot bind them to 127.0.0.1. Turn them off in System Settings if jobs on Tart's default network must not reach them, or run those runners on Softnet.

The test results, the source reading behind each answer in the table, and an untested firewall idea for Tart's default network are in the [notes on guest and host isolation](notes/guest-host-isolation.md).

## Instance metadata on an EC2 Mac

On an EC2 Mac that keeps an instance role, a guest can reach the role's credentials through the metadata service, unless the runner uses Softnet or the host has the metadata block. [Hardening](ec2-mac.md#hardening) on the EC2 user data page says how to turn the service off or block guests from it.

## Which repositories reach the runners

Installing the GitHub App on some repositories does not keep other repositories' jobs off the runners. Set `runnerGroup` to a group that only the right repositories can use, as the README's [note on runner groups](../README.md#github-app) explains.

## Who can read the config and key

Anyone who can read the key can act as the GitHub App, and anyone who can change the config can run a command as sand's user through `privateKeyCommand` or a script secret's `command`. Keep `~/.config/sand` at mode 700 and the key at 400, both owned by the user sand runs as, as the setup guides do. The folder at 700 keeps other users out of a config saved in it, such as the launchd job's `~/.config/sand/config.yml`. A host set up before keeps the job's config in `~/sand.yml`, outside that folder, at 600. `sand validate` warns when other users can access the key or change a config that sets either of them. When sand runs as root and another user owns such a config, the warning says to run sand as that user. The launchd job's env file can hold a store's credentials, so the wrapper refuses to read it unless the run user owns it with mode 600 or 400.

Anyone who can change the wrapper, a launchd plist or `/usr/local/bin/sand` can run code on the Mac, so every folder above them must be owned by root and writable only by root. The setup script checks all of these folders on every run, before it installs anything, and this command shows them:

```sh
stat -f '%Su %Sp %N' /usr /usr/local /usr/local/bin /usr/local/libexec /usr/local/libexec/sand /usr/local/etc /usr/local/etc/sand \
  /private /private/var /private/var/db /private/var/db/sand /Library /Library/LaunchDaemons
```

Each line should name `root` and show no `w` in the last six characters of its mode. A folder that does not exist yet makes `stat` print an error, which is fine, because the script skips it too.

sand and Tart from Homebrew sit in `/opt/homebrew`, and the user that owns it can change them, so they run as the run user with code that user chose. The `softnet` that runs as root is the one in `/usr/local/bin`, outside Homebrew's folder.

## References

| What it shows | Source |
| --- | --- |
| Softnet ranks a rule with a port above one without, then a longer prefix, and a block wins a tie | [Softnet 0.26.0, `lib/proxy/rules.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/rules.rs) |
| Softnet lets traffic to the gateway through so that SSH into the VM works, and drops other addresses that are not globally routable | [Softnet 0.26.0, `lib/proxy/vm.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/vm.rs) |
| An idle TCP flow expires after 5 minutes, and only the side that started it keeps it fresh | [Softnet 0.26.0, `lib/proxy/flows/tcp.rs`](https://github.com/openai/softnet/blob/0.26.0/lib/proxy/flows/tcp.rs) |
| Tart added `--net-softnet-block` in 2.30.0 | [Tart 2.30.0 release](https://github.com/openai/tart/releases/tag/2.30.0) |
| Tart runs the first `softnet` on `PATH`, and from a terminal offers to set the SUID bit on it with `sudo` | [Tart, `Sources/tart/Network/Softnet.swift`](https://github.com/openai/tart/blob/main/Sources/tart/Network/Softnet.swift) and [`Sources/tart/Utils.swift`](https://github.com/openai/tart/blob/main/Sources/tart/Utils.swift) |
| `brew shellenv` puts Homebrew's `bin` and `sbin` first in `PATH` | [Homebrew manpage, `shellenv`](https://docs.brew.sh/Manpage#shellenv-shell-) |
| Softnet runs as root through a setuid bit or passwordless `sudo` | [Softnet's README, Installing](https://github.com/openai/softnet#installing) |
| Homebrew's Softnet formula installs the binary and sets no setuid bit | [`openai/homebrew-tools`, `Formula/softnet.rb`](https://github.com/openai/homebrew-tools/blob/main/Formula/softnet.rb) |
