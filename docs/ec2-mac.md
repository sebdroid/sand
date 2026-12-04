# Running sand on an EC2 Mac

What is specific to EC2 Mac instances. The launchd job, the wrapper and how to restart them are in [headless-mac.md](headless-mac.md).

Mac instances run on Dedicated Hosts with a 24 hour minimum allocation, and a stopped or terminated instance leaves the host scrubbing for up to 4.5 hours. Debug on a live instance by re-running bootstrap phases rather than relaunching.

## Launch settings

Any Apple silicon Mac instance type works; `mac1.metal` does not, because it is Intel and Tart needs Apple silicon. See [Amazon EC2 Mac instances](https://aws.amazon.com/ec2/instance-types/mac/) for the current list. Memory is shared by the host and its VMs, so size for both.

| Setting | Value |
| --- | --- |
| AMI | an Amazon macOS AMI (Softnet needs macOS 26 or later) |
| Root volume | gp3, encrypted, 10,000 IOPS, 400 MiB/s, sized for your images |
| Metadata options | `HttpTokens=required`, `HttpPutResponseHopLimit=1`, `HttpEndpoint=enabled` |
| Security group | no inbound rules; egress on 443 |
| Instance profile | the role below |

```
aws ec2 allocate-hosts --instance-type mac-m4pro.metal --availability-zone <az> --quantity 1

aws ec2 run-instances \
  --image-id <ami> --instance-type mac-m4pro.metal \
  --placement Tenancy=host,HostId=<host-id> \
  --subnet-id <subnet> --security-group-ids <sg> \
  --iam-instance-profile Name=<profile> \
  --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
  --block-device-mappings 'DeviceName=<root-device>,Ebs={VolumeSize=500,VolumeType=gp3,Iops=10000,Throughput=400,Encrypted=true}' \
  --user-data file://docs/ec2-mac/user-data.sh
```

Leave out `--user-data` the first time and run the phases by hand.

## Instance role and parameters

The config and the key live in Parameter Store under one prefix, never in user data:

```
aws ssm put-parameter --name /sand/prod/github-app-private-key --type SecureString --value file://github-app.private-key.pem
aws ssm put-parameter --name /sand/prod/sand.yml --type String --value file://sand.yml
```

The role only needs to read that prefix (plus `kms:Decrypt` if you use a customer managed key, and `AmazonSSMManagedInstanceCore` for Session Manager):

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

Use `@RUNNER_PREFIX@` in `runnerName` and `name` in `sand.yml`; the `configure` phase replaces it with `--runner-prefix` so names are unique across hosts. Point `privateKeyPath` at `~/.config/sand/github-app.pem`.

Instead of the key file, sand can read the key from Parameter Store or Secrets Manager itself each time it starts: set `privateKeyCommand` in place of `privateKeyPath`, with the command from [key-stores.md](key-stores.md). The role above already allows the Parameter Store read. The `configure` phase still writes `~/.config/sand/github-app.pem`, which sand does not read when `privateKeyCommand` is set.

## The bootstrap script

`docs/ec2-mac/sand-host-bootstrap.sh` runs as root and every phase can be re-run. `--help` lists every option.

| Phase | What it does |
| --- | --- |
| `install` | installs Tart, sand and optionally Softnet, sets the DHCP lease time, installs the launchd job and wrapper, and with `--block-imds` the pf rules |
| `configure` | writes `~/sand.yml` (600) and `~/.config/sand/github-app.pem` (400) for the run user from Parameter Store, validates the config and pulls the images |
| `start` | loads the pf job if installed, then the sand job |
| `verify` | runs `sand doctor` and `sand validate`, checks the pf rules and the job, and waits for a VM that accepts SSH |

```
sudo ./sand-host-bootstrap.sh --phase install \
  --sand-tag <tag> --sand-sha256 <sha-256> --user ec2-user --block-imds
sudo ./sand-host-bootstrap.sh --phase configure \
  --region <region> --ssm-prefix /sand/prod --runner-prefix ec2-1
sudo ./sand-host-bootstrap.sh --phase start
sudo ./sand-host-bootstrap.sh --phase verify
```

## User data

`docs/ec2-mac/user-data.sh` holds only pointers and checksums. At boot it downloads `SHA256SUMS` and the files it lists from the pinned commit, checks them, and runs `sand-host-bootstrap.sh --phase all`. Fill in the variables at the top:

| Variable | Value |
| --- | --- |
| `FILES_REF` | a full commit SHA containing `docs/ec2-mac/` |
| `FILES_SHA256` | `shasum -a 256 docs/ec2-mac/SHA256SUMS` at that commit |
| `SAND_TAG`, `SAND_SHA256` | the sand release and the SHA-256 of its tarball |
| `REGION`, `SSM_PREFIX` | the region and the parameter prefix |
| `RUNNER_PREFIX` | a name unique to this host, for example `ec2-1` |
| `SOFTNET` | `1` to install Softnet |
| `BLOCK_IMDS` | `1` (the default) to pass `--block-imds` |

Its output goes to `/var/log/sand-bootstrap.log`. User data runs once per instance, so re-run phases by hand to change a running host. If you change a file in `docs/ec2-mac/`, regenerate the checksums:

```
cd docs/ec2-mac
shasum -a 256 dev.sand.pf-guest-imds.plist dev.sand.runner.plist sand-guest-imds.pf \
  sand-host-bootstrap.sh sand-launch.sh sand-pf-load.sh > SHA256SUMS
```

## Instance metadata protection

CI guests must not reach the instance role's credentials at `169.254.169.254`. IMDSv2 with a hop limit of 1 is the first layer. On top of it, use `pf`, Softnet or both:

| | `pf` (`--block-imds`) | Softnet (`--softnet`, then `vm.run.softnet: true`) |
| --- | --- | --- |
| Blocks | the metadata address only | everything except public IPv4 addresses and the host, so also the VPC, the LAN and other VMs |
| Scope | every guest on Tart's default network | each runner that sets it |
| Needs | root at setup, any macOS | macOS 26 or later, `softnet` with the SUID bit or passwordless sudo |
| Pick it when | the host cannot run Softnet, or as a backstop for runners without it | jobs should reach nothing but the internet |

With `--block-imds`, a pf anchor (`com.apple/050.sand-guest-imds`) drops guest traffic to the metadata address on Tart's NAT bridge (`--guest-if`, default `bridge100`) and subnet (`--guest-net`, default `192.168.64.0/24`); check both while a VM runs and override them if they differ. Softnet guests get their own vmnet bridge and a random private `/29`, so these rules may not match them; Softnet's own filter is what blocks them.

A root job (`dev.sand.pf-guest-imds`) re-checks the rules every 10 seconds (pf has no way to report a change), reloads them if needed, and writes a marker only while they are in force. With `--block-imds` the wrapper will not start sand without a fresh marker. If the rules disappear and cannot be reloaded, the job also sends sand SIGTERM, so it stops its VMs and the jobs in them, and the wrapper keeps it stopped until the rules are back.

To let jobs use the instance role on purpose, leave out `--block-imds` (`BLOCK_IMDS=0` in `user-data.sh`), raise the hop limit to 2, and on Softnet runners add `softnetAllow: ["169.254.169.254/32"]` under `vm.run`:

```
aws ec2 modify-instance-metadata-options --instance-id <id> --http-put-response-hop-limit 2
```

Every job can then act as the instance role, which here can read the config and the GitHub App key. `aws-actions/configure-aws-credentials` does not need this: OIDC and keys from secrets only talk to GitHub and AWS STS (on Softnet, allow your STS endpoint's subnet if the VPC resolves it to a private address). Only its "AssumeRole using existing credentials" mode, which starts from the runner's own credentials, reads instance metadata.

## Logs

`/var/log/sand-bootstrap.log`, `~ec2-user/Library/Logs/sand.log`, `~ec2-user/Library/Logs/sand-launchd.log`, `/var/log/sand-pf-guest-imds.log` and `/var/log/amazon/ec2/ec2-macos-init.log`.

## Next steps

A Terraform module for the host and instance, a baked AMI with the `install` phase done, and Systems Manager documents for day-2 steps are not built yet.
