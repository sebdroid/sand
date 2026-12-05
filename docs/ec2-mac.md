# Running sand on an EC2 Mac

This guide covers what is specific to EC2 Mac instances. [headless-mac.md](headless-mac.md) explains the launchd job, the wrapper and how to restart them.

Mac instances run on Dedicated Hosts with a 24 hour minimum allocation, and the host can spend up to 4.5 hours scrubbing after you stop or terminate an instance, so debug on a live instance by re-running bootstrap phases rather than relaunching it.

## Launch settings

Any Apple silicon Mac instance type works; `mac1.metal` does not, because it is Intel and Tart needs Apple silicon. See [Amazon EC2 Mac instances](https://aws.amazon.com/ec2/instance-types/mac/) for the current list. The host and its VMs share memory, so pick an instance with enough for both.

| Setting | Value |
| --- | --- |
| AMI | an Amazon macOS AMI (Softnet needs macOS 26 or later) |
| Root volume | gp3, encrypted, 10,000 IOPS, 400 MiB/s, sized for your images |
| Security group | no inbound rules; egress on 443 |
| Instance profile | the role below, if the config and key come from Parameter Store or Secrets Manager |

```
aws ec2 allocate-hosts --instance-type mac-m4pro.metal --availability-zone <az> --quantity 1

aws ec2 run-instances \
  --image-id <ami> --instance-type mac-m4pro.metal \
  --placement Tenancy=host,HostId=<host-id> \
  --subnet-id <subnet> --security-group-ids <sg> \
  --iam-instance-profile Name=<profile> \
  --block-device-mappings 'DeviceName=<root-device>,Ebs={VolumeSize=500,VolumeType=gp3,Iops=10000,Throughput=400,Encrypted=true}' \
  --user-data file://docs/ec2-mac/user-data.sh
```

Leave out `--user-data` the first time and run the phases by hand.

None of the settings under [Hardening](#hardening) are needed for sand to work, and all of them can be applied to a running instance later.

## Instance role, parameters and secrets

The host needs the config and the GitHub App key, and user data is no place for them because [anything on the instance can read it](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-instance-metadata.html). The `configure` phase reads both through the instance role, either from Systems Manager Parameter Store or from Secrets Manager. They do the same job here, so use the one your organization already uses. Either way, both items can sit under one prefix.

For Parameter Store, store the key as a `SecureString`:

```
aws ssm put-parameter --name /sand/prod/github-app-private-key --type SecureString --value file://github-app.private-key.pem
aws ssm put-parameter --name /sand/prod/sand.yml --type String --value file://sand.yml
```

The role only needs to read that prefix:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["ssm:GetParameter", "ssm:GetParameters"],
      "Resource": "arn:aws:ssm:<region>:<account>:parameter/sand/prod/*"
    }
  ]
}
```

For Secrets Manager, [create the secrets](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/create-secret.html) from the files with `--secret-string`. The `configure` phase reads only a secret's string value, so it stops if a secret was stored as binary:

```
aws secretsmanager create-secret --name sand/prod/github-app-private-key --secret-string file://github-app.private-key.pem
aws secretsmanager create-secret --name sand/prod/sand.yml --secret-string file://sand.yml
```

Secrets Manager [adds a hyphen and six random characters](https://docs.aws.amazon.com/secretsmanager/latest/userguide/auth-and-access_iam-policies.html) to the end of each secret's ARN, so the role's policy names each secret followed by `-??????`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "secretsmanager:GetSecretValue",
      "Resource": [
        "arn:aws:secretsmanager:<region>:<account>:secret:sand/prod/github-app-private-key-??????",
        "arn:aws:secretsmanager:<region>:<account>:secret:sand/prod/sand.yml-??????"
      ]
    }
  ]
}
```

If your secrets do not share a prefix, for example because Terraform already created the key under its own name, name each one with `--key-secret` and `--config-secret` instead of `--secrets-prefix`. Each takes a secret's name or ARN, as [`get-secret-value`](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/get-secret-value.html) does, and the policy lists those secrets. Either option works alone. With only `--key-secret`, put `~/sand.yml` in place by hand first, with `@RUNNER_PREFIX@` already replaced, because `--runner-prefix` fills in only a config read from a store. With only `--config-secret`, put the key at `~/.config/sand/github-app.pem` first. If the file you were meant to put in place is missing, `configure` stops with a message before it changes anything. A secret must hold the file itself as plain text, not the JSON key/value pairs that the console stores.

With either store, the role also needs `kms:Decrypt` on the key if you encrypt with a customer managed key instead of the AWS managed one ([Parameter Store](https://docs.aws.amazon.com/systems-manager/latest/userguide/sysman-paramstore-access.html), [Secrets Manager](https://docs.aws.amazon.com/secretsmanager/latest/userguide/auth-and-access_examples.html)). Attach `AmazonSSMManagedInstanceCore` as well if you want Session Manager.

Use `@RUNNER_PREFIX@` in `runnerName` and `name` in `sand.yml`; the `configure` phase replaces it with `--runner-prefix` so names are unique across hosts. Point `privateKeyPath` at `~/.config/sand/github-app.pem`, or name the key with `privateKeyCommand` as the next section describes. The setup keeps the config at `~/sand.yml` and passes that path with `--config`, so the places sand looks in without `--config` do not matter on the host.

### Loading the key without a file

By default the `configure` phase fetches the GitHub App key into `~/.config/sand/github-app.pem`, and `privateKeyPath` points sand at that file. With `--key-route command` (`KEY_COMMAND=1` in `user-data.sh`), `configure` fetches only the config and writes no key file. The config then names the key with `privateKeyCommand`, and sand runs that command whenever it loads the key, which is at start, at a reload and when GitHub rejects the App's token, and keeps only the parsed key in memory, as [key-stores.md](key-stores.md) describes. The AWS CLI in the command gets the instance role's credentials from instance metadata ([credential precedence](https://docs.aws.amazon.com/cli/latest/userguide/cli-chap-authentication.html)).

This is the [example config](#an-example-config) with the key read from Secrets Manager. It is kept as [fixtures/sample_runner_types_ec2_mac_key_command.yml](../fixtures/sample_runner_types_ec2_mac_key_command.yml), where the tests load and validate it:

```yaml
runnerTypes:
  - name: ubuntu
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }
      guest: linux
      run: { softnet: true, softnetBlockHost: true }
    maxRunners: 2
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      guest: macos
      run: { softnet: true, softnetBlockHost: true }
    maxRunners: 2

github:
  - name: work
    serverUrl: https://example.ghe.com
    clientId: Iv23liExampleClient0
    privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, us-east-1, --secret-id, sand/prod/github-app-private-key, --query, SecretString, --output, text]
    organizations: [my-org]
    runnerGroup: sand
```

For Parameter Store, the `github` entry's key line reads:

```yaml
    privateKeyCommand: [/usr/local/bin/aws, ssm, get-parameter, --region, us-east-1, --name, /sand/prod/github-app-private-key, --with-decryption, --query, Parameter.Value, --output, text]
```

Store the config and the key as described above, and run `configure` with the store option you would use anyway and `--key-route command`. With `--ssm-prefix /sand/prod` or `--secrets-prefix sand/prod`, `configure` reads only `sand.yml` under that prefix and sand itself reads `github-app-private-key`. With secrets named one by one, give only `--config-secret` and put the key's name or ARN in the command; `--key-secret` with `--key-route command` stops with a message, because it would fetch a key that nothing writes. Without any store option, `configure` checks the `~/sand.yml` that is already in place.

The role needs the same permissions as above, `ssm:GetParameter` or `secretsmanager:GetSecretValue` on the key and `kms:Decrypt` as well for a customer managed key, but sand now uses them for as long as it runs and not only during setup. Keep `--region` in the command: the AWS CLI needs a region, and it takes one from `--region`, `AWS_REGION`, `AWS_DEFAULT_REGION` or a profile ([how the AWS CLI picks the region](https://docs.aws.amazon.com/cli/latest/userguide/cli-chap-troubleshooting.html)), none of which the [job definition](ec2-mac/dev.sand.runner.plist) sets. Give the program as an absolute path, so that the command does not depend on the `PATH` the job definition sets. The AWS CLI is part of the Amazon macOS AMIs ([default packages](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/macos-ami-overview.html#macos-ami-default-packages)); use the path that `configure` logs as `using the AWS CLI at` when it reads a store, or that `command -v aws` prints on the host.

The config decides where sand reads the key, so `configure` checks that the config and the route agree before it changes anything. On the command route it stops if any entry still names its key with `privateKeyPath`. On the file route it stops if the options would fetch a key file but every entry names its key with `privateKeyCommand`, because sand would never read that file. Earlier versions of the script wrote the file anyway, so a host that used `privateKeyCommand` with a store option now needs `--key-route command`.

`configure` never looks for a key file it did not just write, and never deletes one. If a host moves from the file route to the command route, the old key file stays until you remove it, and removing it is not a change that needs a reload or a restart. Remove it only once sand runs from the new `sand.yml`, because until then a running sand still has the old config and can read the file again when GitHub rejects its token. Going back to the file route makes the key file part of what sand runs from again. sand reads it when it reloads the new `sand.yml` by itself, and until then `start` and `all` stop with a message unless you pass `--reload`. The `verify` phase runs `sand doctor --config ~/sand.yml` as the run user, which loads each key the way `sand run` does, so it runs the command with the instance role and stops if the key does not load. It runs with the script's environment, not with `~/.config/sand/env`, which is one more reason to keep `--region` in the command.

A rotated key in the store needs a reload, `sudo launchctl kill SIGHUP system/dev.sand.runner` as in [headless-mac.md](headless-mac.md#stop-and-restart), after which sand runs the command again. `--phase start --reload` sends SIGHUP only when a file sand was started from changed, so on this route it leaves a rotated key alone.

This choice also decides which row of the table under [Instance metadata](#instance-metadata) the host is in. sand runs the command every time it loads the key, so the metadata service has to stay on for as long as sand runs. The role's credentials are then behind the metadata address the whole time, that role can read the key, and the [block](#blocking-guests-from-the-metadata-address) is what keeps guests away from both. A host that fetches the key into a file once can turn the metadata service off afterwards, and then there is nothing behind that address for a guest to take. So the command keeps the key off the host's disk, and the file lets you take the role away from the host while it runs jobs.

## An example config

This `sand.yml` boots Linux and macOS runners on demand for one organization on a GitHub Enterprise Cloud server with data residency, and runs both on Softnet with `softnetBlockHost`, so that jobs reach the internet but neither the instance metadata nor services on the Mac itself (see [Blocking guests from the metadata address](#blocking-guests-from-the-metadata-address)). Replace the server, the App's client ID, the organization and the runner group with your own. The host needs Softnet, so pass `--softnet` to the `install` phase (`SOFTNET=1` in `user-data.sh`). The `softnetBlockHost` rules have been tested with Linux and macOS guests, as [Keeping jobs away from the Mac](guest-host-isolation.md) describes. The example needs no `@RUNNER_PREFIX@`, and the advice above about it applies to `runners` entries: each runner of a type registers under the type's name with a random suffix of five hex characters, and the type's name is also one of its labels, so a prefix in it would give every host different labels. The same file is kept as [fixtures/sample_runner_types_ec2_mac.yml](../fixtures/sample_runner_types_ec2_mac.yml), where the tests load and validate it.

```yaml
runnerTypes:
  - name: ubuntu
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }
      guest: linux
      run: { softnet: true, softnetBlockHost: true }
    maxRunners: 2
  - name: macos-26
    vm:
      source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }
      guest: macos
      run: { softnet: true, softnetBlockHost: true }
    maxRunners: 2

github:
  - name: work
    serverUrl: https://example.ghe.com
    clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
    runnerGroup: sand
```

The example gives no `hardware`, so each guest keeps its image's size: 4 cores and 8 GB for macOS and 4 cores and 4 GB for Linux. [Sizing runners and hosts](sizing.md) has what those and smaller sizes took in testing, and how to pick sizes and `maxRunners` for the instance you choose.

### Sharing the unpacked runner

To stop copying the runner archive into every VM, turn on `vm.cache.share` for both types at once in `defaults`:

```yaml
defaults:
  vm:
    cache: { host: ~/.cache/sand/actions-runner, share: true }
```

Both types in the example set `guest`, which the share needs before boot, and neither has a writable `vm.mounts` folder, which would keep the share off for the macOS type. The macOS image mounts the share by itself, and testing found passwordless `sudo` for `admin` in the Ubuntu image, which the Linux mount needs. Measured in testing on one Mac with an Apple M2, macOS 26.7.3, Tart 2.42.0 and runner 2.338.2, putting the runner together from the share took 1.85 seconds in a macOS guest and 0.19 seconds in a Linux guest, where copying the archive in and unpacking it had taken 24 and 21 seconds of a macOS runner's 76 seconds from boot to listening. The key stays out of the example until sand itself has been tested booting runners with it. [Sharing the unpacked runner](../README.md#sharing-the-unpacked-runner) in the README describes what the guest needs, the fallback and why a job still cannot change the runner later VMs use.

While three ways of putting the runner together from the share are compared, `vm.cache.shareLayout` picks one, for example `cache: { host: ~/.cache/sand/actions-runner, share: true, shareLayout: copy }`. `mixed`, the default, is the layout measured above. `copy` copies the whole runner to the guest's disk and links nothing; on macOS it leaves extended attributes behind, because a plain copy of the whole tree failed on them in testing, and on Linux the copy took 4.0 seconds in testing. `links` copies the top-level files and the runner's three programs with the files of the same name next to them, links every other file in `bin` and the whole of `externals`, and took 1.7 seconds on macOS and 0.29 seconds on Linux in testing. Linking `bin` itself took 0.75 seconds on macOS, but the runner then takes its root from the read-only share and cannot write its log folder, so it never starts. The host's log line for the share and the guest's line once the runner is assembled both name the layout. Which layout stays will be decided after the comparison.

## The bootstrap script

`docs/ec2-mac/sand-host-bootstrap.sh` runs as root and every phase can be re-run. `--help` lists every option.

| Phase | What it does |
| --- | --- |
| `install` | installs Tart, sand and optionally Softnet, sets the DHCP lease time, installs the launchd job and wrapper, and with `--block-imds` the pf rules |
| `configure` | writes `~/sand.yml` (600) and, unless you pass `--key-route command`, `~/.config/sand/github-app.pem` (400) for the run user from Parameter Store or Secrets Manager, validates the config and pulls missing images |
| `start` | loads the pf job if installed, then the sand job; it reloads the pf job when its files changed, and applies changes to sand's own files only when you pass `--reload` or `--restart` |
| `verify` | runs `sand doctor --config ~/sand.yml`, checks the pf rules and the job, and waits for a VM that accepts SSH; if no runner is warm, it waits instead until sand has polled GitHub for 2.5 poll intervals without logging a failed poll |
| `stop` | lets sand [drain to a stop](../README.md#draining-to-a-stop): sand takes no new jobs, lets its running jobs finish and stops its VMs, and the script then takes the job out of launchd and disables it, so that a reboot does not start it. `start` serves again. `all` never runs it |

```
sudo ./sand-host-bootstrap.sh --phase install \
  --sand-tag <tag> --sand-sha256 <sha-256> --user ec2-user --block-imds
sudo ./sand-host-bootstrap.sh --phase configure \
  --region <region> --ssm-prefix /sand/prod --runner-prefix ec2-1
sudo ./sand-host-bootstrap.sh --phase start
sudo ./sand-host-bootstrap.sh --phase verify
```

For Secrets Manager, pass `--secrets-prefix sand/prod` instead of `--ssm-prefix`, or `--key-secret` and `--config-secret` as described above. Add `--key-route command` to keep no key file on the host, as [Loading the key without a file](#loading-the-key-without-a-file) describes. The `configure` phase finds the AWS CLI on the script's own `PATH`, which starts with `/usr/local/bin` and `/opt/homebrew/bin`, and logs which one it uses.

When you want to check that a host is still set up as it should be, run any phase again, or `--phase all`, with the options you used before. A second run downloads nothing that is already installed, leaves files that already match alone, and does not touch a running sand or the jobs in its VMs. What a change to the files sand was started from needs depends on the file:

- A changed `sand.yml` needs nothing. The wrapper starts sand with `--watch-config`, so sand notices the new file within a few seconds, checks it, lets its running jobs finish and restarts itself on it, as the README's [Reloading the config](../README.md#reloading-the-config) describes. If the new file is invalid, sand keeps its old config and logs why, and `start` and `verify` print what sand reported. This needs a sand whose `sand run --help` lists `--watch-config`; with an older one the wrapper leaves the flag out, and a changed `sand.yml` needs `--restart` as before.
- A rotated key file or a new sand version needs `--phase start --reload`. It sends sand SIGHUP and waits until sand has let its running jobs finish and restarted itself, which can take as long as the longest running job. By default the script waits with no limit. `--reload-timeout SEC` stops the wait after that many seconds, and stopping the script does not stop the reload, which sand finishes by itself.
- A changed plist or `sand-launch.sh`, or a change to `~/.config/sand/env`, needs `--phase start --restart`, because a reload keeps the arguments and environment the wrapper gave sand. A restart stops sand's VMs and any job in them.
- To take the host out of service, upgrade it or reboot it without losing a job, run `--phase stop`. It sends sand SIGUSR1, waits until sand has let its running jobs finish and stopped its VMs, and then takes the job out and disables it. By default it waits with no limit, and `--stop-timeout SEC` stops the wait after that many seconds, while sand goes on draining by itself. sand keeps the request in `~/.local/state/sand/drain-to-stop`, so a sand that starts again during the drain or after it, for example after a crash, drains to a stop too instead of serving. If sand ends during the drain and launchd does not start it again, the script loads the job again so that the new sand takes up its VMs. The script refuses a sand too old to know SIGUSR1, and it fails with a message when a VM still runs once sand is done, since such a VM can hold a job. `--phase start` deletes that file, enables the job and loads it again. Unless you pass `--restart`, it refuses while sand is still draining, or while no sand serves and VMs from its drain still run.

Without `--reload` or `--restart`, `start` stops with a message before it changes anything, and `--phase all` stops before it installs anything. The script does not track `~/.config/sand/env`, so restart sand yourself after you change it. Once you have turned the metadata service off, as under [Hardening](#hardening), leave out the store options, and `configure` keeps the files that are already in place.

To pick up a change in Parameter Store or Secrets Manager without logging in to the host, run the `configure` phase with the same options on a timer, including `--key-route command` on a host that uses it, for example from a root launchd job with a `StartInterval`. `configure` replaces `sand.yml` only when its content differs, and sand then reloads it by itself. A key that `configure` replaces this way still needs `--phase start --reload` before sand uses it.

## User data

`docs/ec2-mac/user-data.sh` holds only pointers and checksums. At boot it downloads `SHA256SUMS` and the files it lists from the pinned commit, checks them, and runs `sand-host-bootstrap.sh --phase all`. Fill in the variables at the top:

| Variable | Value |
| --- | --- |
| `FILES_REF` | a full commit SHA containing `docs/ec2-mac/` |
| `FILES_SHA256` | `shasum -a 256 docs/ec2-mac/SHA256SUMS` at that commit |
| `SAND_TAG`, `SAND_SHA256` | the sand release and the SHA-256 of its tarball |
| `REGION` | the region of the parameters or secrets |
| `RUNNER_PREFIX` | a name unique to this host, for example `ec2-1` |

Below them, each choice is a line you leave in or comment out, with a sentence above it that says what it does:

| Choice | Lines |
| --- | --- |
| where the config and the key are stored | uncomment one of `SSM_PREFIX`, `SECRETS_PREFIX`, or `KEY_SECRET` and `CONFIG_SECRET`, and change the names if yours differ; leave `KEY_SECRET` or `CONFIG_SECRET` commented only if the AMI already holds that file for `ec2-user` |
| how sand gets the key | `KEY_FILE=1` (the default) writes the key file, and `KEY_COMMAND=1` instead passes `--key-route command`; leave exactly one in |
| Softnet | uncomment `SOFTNET=1` to install it |
| the metadata block | `BLOCK_IMDS=1` (the default) passes `--block-imds`; comment it out to leave the block off |

The script stops before it downloads anything if no store line or more than one is left in, if both or neither of `KEY_FILE` and `KEY_COMMAND` are, or if `KEY_COMMAND` is in together with `KEY_SECRET`, and its message names the lines to change.

Its output goes to `/var/log/sand-bootstrap.log`. User data runs once per instance, so re-run phases by hand to change a running host. If you change a file in `docs/ec2-mac/`, regenerate the checksums:

```
cd docs/ec2-mac
shasum -a 256 dev.sand.pf-guest-imds.plist dev.sand.runner.plist sand-guest-imds.pf \
  sand-host-bootstrap.sh sand-launch.sh sand-pf-load.sh > SHA256SUMS
```

## Hardening

Nothing in this section is needed for sand to work. It limits what a CI job can reach from inside a guest, and how much of it you want depends on whether the host keeps an instance role.

### Instance metadata

An instance role's credentials are not stored on the Mac. Anything on the instance fetches them from the metadata service at `169.254.169.254`, and a guest's traffic reaches that address through the host. So what matters is whether there is anything behind that address worth taking:

| The host needs | Setup | What a guest could take |
| --- | --- | --- |
| no AWS access | no instance profile, and the metadata service turned off after the first boot | nothing |
| the role only to fetch the config and key | run `install` and `configure`, turn the metadata service off, then run `start` | nothing |
| the role while sand runs | require tokens, keep the hop limit at 1, and block guests as described below | the role's credentials, if the block fails |

You can set the [metadata options](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-options.html) at launch with `--metadata-options`, or [change them on a running instance](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-IMDS-existing-instances.html), where they take effect without a restart:

```
aws ec2 modify-instance-metadata-options --instance-id <id> --http-tokens required --http-put-response-hop-limit 1 --http-endpoint enabled
aws ec2 modify-instance-metadata-options --instance-id <id> --http-endpoint disabled
```

- `HttpTokens=required` turns off the older protocol, in which one plain request returns the role's credentials. A client then has to ask for a session token first. The AWS CLI, EC2 macOS Init and SSM Agent already do, so nothing on the host changes.
- `HttpPutResponseHopLimit=1` lets the response that carries the token travel one network hop. AWS describes this for containers and not for VMs behind a host's NAT, so do not count on it alone to stop a guest.
- `HttpEndpoint=disabled` turns the service off. User data and the key pair's public key are [delivered through it](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-IMDS-new-instances.html), so leave it on for the first boot. With it off, the AWS CLI and Session Manager have no credentials, so the `configure` phase cannot read Parameter Store or Secrets Manager and you put the config and the key in place by hand, as in [headless-mac.md](headless-mac.md).

User data runs every phase in one go, so with that flow the service is still on when sand starts. Use the block below as well, which `user-data.sh` turns on by default.

### Blocking guests from the metadata address

If the host keeps its instance role, CI guests must not reach the role's credentials. There are two ways to block them. Softnet is the recommended one. Use `pf` on its own where the host cannot run Softnet, or alongside Softnet for the runners that do not use it:

| | `pf` (`--block-imds`) | Softnet (`--softnet`, then `vm.run.softnet: true`) |
| --- | --- | --- |
| Blocks | the metadata service's two addresses only | everything except public IPv4 addresses and the host, so also the VPC, the LAN and other VMs, and with `softnetBlockHost` the host too, apart from DNS on port 53 |
| Scope | every VM whose traffic the Mac routes (Tart's default network and Softnet), whatever its bridge | each runner that sets it |
| Needs | root at setup, any macOS | macOS 26 or later, `softnet` with the SUID bit or passwordless sudo |

With `--block-imds`, a pf anchor (`com.apple/050.sand-guest-imds`) drops every packet that comes in to either address of the metadata service, the IPv4 one and the IPv6 one ([AWS](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html)):

```
block drop in quick inet from any to 169.254.169.254
block drop in quick inet6 from any to fd00:ec2::254
```

The rules name no interface and no address range on purpose. Tart's default network and Softnet each get a bridge of their own, and which one becomes `bridge100` depends on which starts first. In testing, Softnet took `bridge100` and the default network moved to `bridge101`, so an earlier rule tied to `bridge100` missed those guests, and its fallback rule for the default network's IPv4 range left them the IPv6 address. A guest's packet reaches pf as incoming on its bridge whatever the bridge is called, because the bridge does not filter its members' traffic by default ([if_bridge.c](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/if_bridge.c)). pf applies an `in` rule to incoming packets only ([pf.conf(5)](https://keith.github.io/xcode-man-pages/pf.conf.5.html), under "in or out"), so the Mac's own requests to the metadata service, which go out through its own network interface, never match these rules. A VM started by hand with `tart run --net-bridged` is not covered, because Tart then attaches it straight to the Mac's physical network interface ([VZBridgedNetworkDeviceAttachment](https://developer.apple.com/documentation/virtualization/vzbridgednetworkdeviceattachment)) instead of putting it behind the Mac's NAT ([Tart FAQ](https://tart.run/faq/)), so the Mac does not route its traffic. sand never starts a VM that way. Softnet guests also meet Softnet's own filter, which blocks the metadata service as [Keeping jobs away from the Mac](guest-host-isolation.md) describes.

These two rules have not yet been tested, so check that they are loaded with `sudo pfctl -a com.apple/050.sand-guest-imds -sr`, and that the Mac itself still gets a metadata token, before you rely on them. Earlier versions of the script took `--guest-if` and `--guest-net` to fill in the bridge and the range. Both options are gone, and a command that still passes either one stops with `unknown option` before it changes anything.

Because pf cannot report a change, a root job (`dev.sand.pf-guest-imds`) re-checks the rules every 10 seconds, reloads them if needed, and writes a marker only while they are in force. With `--block-imds` the wrapper will not start sand without a fresh marker. If the rules disappear and cannot be reloaded, the root job also sends sand SIGTERM so that sand stops its VMs and the CI jobs in them, and the wrapper keeps sand stopped until the rules are back.

Softnet with `vm.run.softnetBlockHost`, which is on by default for every Softnet runner, also keeps jobs away from services that listen on the Mac itself, such as Remote Login or anything an operator starts on the instance. Without it, a job on either network can reach a service that listens on all of the Mac's addresses at the job's gateway address, as testing with a listener on the Mac showed. Keep the two protections together on every Softnet runner, and do not set `softnetBlockHost: false` there. The [example config](#an-example-config) sets the key explicitly, so that it says what it relies on: the metadata block alone leaves the Mac open. Runners on Tart's default network have no such setting, so the Mac's services stay reachable from them. The README's [VM run options](../README.md#vm-run-options) and [Keeping jobs away from the Mac](guest-host-isolation.md) explain what the key blocks and what it keeps.

### Letting jobs use the instance role

To let jobs use the instance role on purpose, leave out `--block-imds` (`BLOCK_IMDS=0` in `user-data.sh`), raise the hop limit to 2, and on Softnet runners add `softnetAllow: ["169.254.169.254/32"]` under `vm.run`:

```
aws ec2 modify-instance-metadata-options --instance-id <id> --http-put-response-hop-limit 2
```

Every job can then act as the instance role, which in this setup can read the config and the GitHub App key. [`aws-actions/configure-aws-credentials`](https://github.com/aws-actions/configure-aws-credentials) does not need this, because with OIDC or keys from secrets it only talks to GitHub and AWS STS. Only its "AssumeRole using existing credentials" mode, which starts from the runner's own credentials, reads instance metadata. On Softnet, if the VPC resolves your STS endpoint to a private address, allow that subnet.

## Logs

Look in `/var/log/sand-bootstrap.log`, `~ec2-user/Library/Logs/sand.log`, `~ec2-user/Library/Logs/sand-launchd.log`, `/var/log/sand-pf-guest-imds.log` and `/var/log/amazon/ec2/ec2-macos-init.log`.

## Next steps

There is no Terraform module for the host and instance yet, no AMI with the `install` phase baked in, and no Systems Manager documents for day-to-day tasks.
