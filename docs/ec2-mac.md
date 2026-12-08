# EC2 Mac user data reference

This page is the reference for [First boot on an EC2 Mac](headless-mac.md#first-boot-on-an-ec2-mac). It covers each step of setting up an EC2 Mac instance from its user data, with the config and the GitHub App key in Parameter Store or Secrets Manager. The host it sets up is the one that page describes, with `ec2-user` as the run user, and the table there says which section does each step by hand.

> [!IMPORTANT]
> A Mac instance runs on a Dedicated Host, which AWS bills for at least 24 hours, and the host can spend up to 4.5 hours scrubbing after you stop or terminate an instance. Fix a live instance by re-running the bootstrap phases rather than relaunching it.

## Before you start

- Pick an Apple silicon type from [Amazon EC2 Mac instances](https://aws.amazon.com/ec2/instance-types/mac/), with enough memory for the host and its VMs. `mac1.metal` is Intel, and Tart needs Apple silicon.
- Use an Amazon macOS AMI with macOS 26 or later. The setup installs Tart with Homebrew, and Tart's formula needs Softnet's, which runs only there. The setup runs Homebrew as the user that owns `/opt/homebrew`, which is `ec2-user` on Amazon's macOS AMIs, and stops when root owns it. Amazon's macOS AMIs include Homebrew and the AWS CLI, which the setup uses to read the stores, so a custom AMI needs both, with the AWS CLI installed as the key store guide describes.
- Have your GitHub App's private key ready, as the README's [GitHub App](../README.md#github-app) section describes.

## Files

sand runs as `ec2-user`, and its files are where the headless page's [Files](headless-mac.md#files) table puts them, with `/Users/ec2-user` as the run user's home, so the config is `/Users/ec2-user/.config/sand/config.yml`, or `/Users/ec2-user/sand.yml` on a host set up before, which the job runs while that file exists. The key file is left out when sand loads the key with a command. These files exist only on a host that the setup script set up:

| File | Path |
| --- | --- |
| Tart, Softnet without the setuid bit, and sand | Homebrew's, in `/opt/homebrew`. sand starts as `/opt/homebrew/bin/sand`, which Homebrew links to the `sand` formula, or with `SAND_VERSION` to `sand@<version>` |
| Softnet, with `SOFTNET=1` | `/usr/local/bin/softnet`, which the job's `PATH` finds before Homebrew's |
| launchd job of the metadata block | `/Library/LaunchDaemons/dev.sand.pf-guest-imds.plist`, which runs `/usr/local/libexec/sand/sand-pf-load.sh` |
| pf rules and log of the metadata block | `/usr/local/etc/sand/guest-imds.pf`, `/var/log/sand-pf-guest-imds.log` |
| Log of user data and the bootstrap script | `/var/log/sand-bootstrap.log` |
| The bootstrap script's records | `/var/db/sand-bootstrap` |

## 1. Write the config

Write the config as `sand.yml` on your own machine. Point `privateKeyPath` at `~/.config/sand/github-app.pem`, where the setup puts the key, or name the key with `privateKeyCommand` as in [Loading the key without a file](#loading-the-key-without-a-file).

Runner types need no host prefix, because sand names each runner after its type with a random suffix, and a type's name must stay the same on every host because it is also a label.

### An example config

This config boots Linux and macOS runners on demand for one organization on github.com. Both run on Softnet with `softnetBlockHost`, so jobs reach the internet but neither the instance metadata nor services on the Mac. Replace the client ID, the organization and the runner group with your own, and for GitHub Enterprise Server or GHE.com add `serverUrl` as the README's [GitHub Enterprise](../README.md#github-enterprise) section shows. It is kept as [fixtures/sample_runner_types_ec2_mac.yml](../fixtures/sample_runner_types_ec2_mac.yml), where the tests validate it.

```yaml
# A fault of the host, such as the Mac's DHCP server running out of leases, fails every type's VMs and parks them
# until sand reloads. Nobody may be there to reload it, so uncomment these lines to let a parked type try again after
# an hour.
# defaults:
#   parkFor: 1h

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
  - clientId: Iv23liExampleClient0
    privateKeyPath: ~/.config/sand/github-app.pem
    organizations: [my-org]
    runnerGroup: sand
```

This config needs Softnet on the host, so set `SOFTNET=1` in step 4. The `softnetBlockHost` rules were tested with Linux and macOS guests, as the [notes on guest and host isolation](notes/guest-host-isolation.md#what-testing-showed) describe. The example gives no `hardware`, so each guest keeps its image's size: 4 cores and 8 GB for macOS, and 4 cores and 4 GB for Linux. [Sizing runners and hosts](sizing.md) says how to pick sizes and `maxRunners` for your instance.

The VMs get the unpacked runner from a read-only share by default, rather than a copy in each one. Both types in the example set `guest`, which the share needs, and the Ubuntu image gives `admin` the passwordless `sudo` that the Linux mount needs. The README's [Sharing the unpacked runner](../README.md#sharing-the-unpacked-runner) section has the details.

## 2. Store the config and the key

Do not put the config or the key in user data, because anything on the instance can read it. Store both under one prefix in Parameter Store or Secrets Manager, whichever your organization already uses. Set `KEY` to the path of the key file your browser downloaded, as the README's Quick start does.

For Parameter Store, store the key as a `SecureString`:

```sh
aws ssm put-parameter --name /sand/prod/github-app-private-key --type SecureString --value "file://$KEY"
aws ssm put-parameter --name /sand/prod/sand.yml --type String --value file://sand.yml
```

For Secrets Manager, store each file as plain text with `--secret-string`. The setup stops on a secret stored as binary, and it cannot read the key/value JSON that the console stores:

```sh
aws secretsmanager create-secret --name sand/prod/github-app-private-key --secret-string "file://$KEY"
aws secretsmanager create-secret --name sand/prod/sand.yml --secret-string file://sand.yml
```

If your secrets do not share a prefix, name each one by its name or ARN with `KEY_SECRET` and `CONFIG_SECRET` in step 4. Either one works alone when the AMI already holds the other file for `ec2-user`: the config at `~/.config/sand/config.yml` or `~/sand.yml`, with `@RUNNER_PREFIX@` already replaced, or the key at `~/.config/sand/github-app.pem`. The setup stops before it changes anything if that file is missing.

## 3. Create the instance role

The setup reads the stores through an instance role, so create a role for EC2 with an instance profile. The **minimum required permissions** are each of these that applies:

- `ssm:GetParameter` on the parameters, to be able to read the config and the key from Parameter Store.
- `secretsmanager:GetSecretValue` on the secrets, to be able to read them from Secrets Manager.
- `kms:Decrypt` on the key that encrypts them, only for a customer managed KMS key, to be able to decrypt them.

For Parameter Store, the role only needs to read the prefix:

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

For Secrets Manager, end each secret's name with `-??????`, because Secrets Manager adds a hyphen and six random characters to each ARN:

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

_Note on Session Manager:_ the instance allows no inbound connections, so attach `AmazonSSMManagedInstanceCore` as well if you want to open a shell on it with Session Manager.

## 4. Fill in user data

`docs/ec2-mac/user-data.sh` holds only names and checksums. At boot it downloads the files listed in `SHA256SUMS` from the commit you pin, checks them, and runs `sand-host-bootstrap.sh --phase all`. Take the script from that same commit, and set it in either of two ways, which give the same result:

- **Edit the script.** Replace each `REPLACE_ME` in the settings at the top. Where a setting offers several lines, comment out the line that is in, comment in the one you want, and change its value.
- **Assign the settings above it.** Put plain assignments such as `FILES_REF=...` between a `#!/bin/zsh` line and the script, as a template does. An assignment there wins over the script's own line, and an empty one turns a setting off. Assigning any of the four store variables replaces the default store, and assigning `KEY_FILE` or `KEY_COMMAND` replaces the default key route. Put `set -e` right after the `#!/bin/zsh` line, because the shell skips an assignment it cannot run, such as a value with an unquoted space, and that setting would then keep the script's default.

| Variable | Description | Default |
| --- | --- | --- |
| `REPO` | The repository that holds the host files. | `sebdroid/sand` |
| `FILES_REF` | A full commit SHA of `REPO` that contains `docs/ec2-mac/`. | **Required.** |
| `FILES_SHA256` | The SHA-256 of `docs/ec2-mac/SHA256SUMS` at that commit. | **Required.** |
| `TAP` | The Homebrew tap whose `sand` formula installs sand, Tart and Softnet. The script trusts it as a whole. | `sebdroid/tap` |
| `SAND_VERSION` | One exact sand release, such as `1.2.3`, from the tap's `sand@1.2.3`. Without it, the newest release. | Not set |
| `REGION` | The region of the parameters or secrets. | **Required.** |
| `RUNNER_PREFIX` | A name unique to this host, such as `ec2-1`. | **Required.** |
| `SSM_PREFIX` | Reads `PREFIX/sand.yml` and `PREFIX/github-app-private-key` from Parameter Store. | `/sand/prod` |
| `SECRETS_PREFIX` | Reads the same two names from Secrets Manager. | Not set |
| `KEY_SECRET` | Reads the key from this Secrets Manager secret, by name or ARN. It cannot be used with `KEY_COMMAND`. | Not set |
| `CONFIG_SECRET` | Reads `sand.yml` from this Secrets Manager secret, by name or ARN. | Not set |
| `KEY_FILE` | `1` writes the key to `~/.config/sand/github-app.pem` for the config's `privateKeyPath`. | `1` |
| `KEY_COMMAND` | `1` writes no key file, for a config that names the key with `privateKeyCommand`. | Not set |
| `SOFTNET` | `1` installs Softnet. | Not set |
| `BLOCK_IMDS` | `1` installs the pf rules that keep guests away from instance metadata, and sand will not start without them. | `1` |

Give exactly one store, which is `SSM_PREFIX`, `SECRETS_PREFIX`, or `KEY_SECRET` and `CONFIG_SECRET`, and exactly one key route. `KEY_FILE`, `KEY_COMMAND`, `SOFTNET` and `BLOCK_IMDS` take `1` for on, and `0` or nothing for off. The script checks all of this before it downloads anything, and when something is wrong it stops with one line in `/var/log/sand-bootstrap.log` that names the setting to change.

`FILES_REF` and `FILES_SHA256` come from one release. Set its tag and run this block, which prints them as assignments, with the `SAND_VERSION` that installs the same release:

```sh
SAND_TAG=<tag>
set -o pipefail
FILES_REF=$(git ls-remote --exit-code https://github.com/sebdroid/sand "refs/tags/$SAND_TAG" "refs/tags/$SAND_TAG^{}" | tail -n 1 | cut -f1) &&
FILES_SHA256=$(curl -fsSL "https://raw.githubusercontent.com/sebdroid/sand/$FILES_REF/docs/ec2-mac/SHA256SUMS" | shasum -a 256 | cut -c1-64) &&
printf '%s\n' "FILES_REF=$FILES_REF" "FILES_SHA256=$FILES_SHA256" "SAND_VERSION=${SAND_TAG#v}"
```

It prints no assignments if the tag does not exist or the download fails. Leave `SAND_VERSION` out to install the newest release instead.

## 5. Launch the instance

| Setting | Value |
| --- | --- |
| AMI | An Amazon macOS AMI |
| Root volume | gp3, encrypted, 10,000 IOPS, 400 MiB/s, sized for your images |
| Security group | No inbound rules, and egress on 443 |
| Instance profile | The role from step 3 |

Allocate a Dedicated Host, then launch the instance on it:

```sh
aws ec2 allocate-hosts --instance-type mac-m4pro.metal --availability-zone <az> --quantity 1

aws ec2 run-instances \
  --image-id <ami> --instance-type mac-m4pro.metal \
  --placement Tenancy=host,HostId=<host-id> \
  --subnet-id <subnet> --security-group-ids <sg> \
  --iam-instance-profile Name=<profile> \
  --block-device-mappings 'DeviceName=<root-device>,Ebs={VolumeSize=500,VolumeType=gp3,Iops=10000,Throughput=400,Encrypted=true}' \
  --user-data file://docs/ec2-mac/user-data.sh
```

User data runs only once per instance and logs to `/var/log/sand-bootstrap.log`, which only root can read. The log ends with `verify done` once the host serves, and otherwise with a line that says what stopped it:

```sh
sudo tail -n 20 /var/log/sand-bootstrap.log
```

On your first instance, you can leave out `--user-data` and [run the phases by hand](#running-the-phases-by-hand), so that you can fix a mistake on the live instance. The settings under [Hardening](#hardening) are optional and can be applied later.

## Launching with Terraform

If you would rather launch the instance with Terraform, put the settings in a heredoc above the script and read the script with `file()`. Terraform fills every `${...}` in a heredoc, but `file()` returns the file as it is, so the script's own `${...}` reach the instance unchanged. Do not read the script with `templatefile()`, which would try to fill them. Copy `user-data.sh` from `FILES_REF` next to your configuration.

```hcl
resource "aws_ec2_host" "sand" {
  instance_type     = "mac-m4pro.metal"
  availability_zone = var.availability_zone
}

resource "aws_iam_role" "sand" {
  name = "sand-host"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy" "sand" {
  name = "read-sand-settings"
  role = aws_iam_role.sand.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = ["ssm:GetParameter", "ssm:GetParameters"], Resource = "arn:aws:ssm:${var.region}:${var.account_id}:parameter/sand/prod/*" }]
  })
}

resource "aws_iam_instance_profile" "sand" {
  name = "sand-host"
  role = aws_iam_role.sand.name
}

locals {
  sand_settings = <<-EOT
    #!/bin/zsh
    set -e
    FILES_REF=${var.sand_files_ref}
    FILES_SHA256=${var.sand_files_sha256}
    SAND_VERSION=${var.sand_version}
    REGION=${var.region}
    RUNNER_PREFIX=ec2-1
    SSM_PREFIX=/sand/prod
    KEY_FILE=1
    BLOCK_IMDS=1
  EOT
}

resource "aws_instance" "sand" {
  ami                    = var.macos_ami
  instance_type          = "mac-m4pro.metal"
  tenancy                = "host"
  host_id                = aws_ec2_host.sand.id
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [var.security_group_id]
  iam_instance_profile   = aws_iam_instance_profile.sand.name
  user_data              = join("", [local.sand_settings, file("${path.module}/user-data.sh")])

  root_block_device {
    volume_type = "gp3"
    volume_size = 500
    iops        = 10000
    throughput  = 400
    encrypted   = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  depends_on = [aws_iam_role_policy.sand]

  lifecycle {
    ignore_changes = [user_data]
  }
}
```

`sand_version` is one exact release, such as `1.2.3`, and an empty string installs the newest. The security group is the one from step 5, with no inbound rules and egress on 443. The subnet must be in the host's Availability Zone, because the instance runs on that host. AWS lets you release a Mac Dedicated Host only 24 hours after you allocate it, so a `terraform destroy` within that time fails on `aws_ec2_host`. For Secrets Manager, give the role the policy from step 3 instead. `depends_on` makes the instance wait for the role's policy, because Terraform cannot see that user data needs it. If the same configuration creates the parameters or secrets, add them to `depends_on` as well. `ignore_changes` keeps a later change to the settings from stopping and starting the instance, which would not run user data again and would leave the host scrubbing for hours. Change a live host as in [Changing a running host](#changing-a-running-host) instead.

## What a first boot needs

User data can set up the host with no one signed in only when all of this is in place before the instance launches:

- The role from step 3 can read every name the settings give, with `kms:Decrypt` as well for a customer managed key. With `KEY_COMMAND`, the role must also read the key, because sand reads it while it runs.
- The config and the key exist under the names in this table:

  | Setting | What must exist |
  | --- | --- |
  | `SSM_PREFIX=P` | The parameters `P/sand.yml` and `P/github-app-private-key`, the key as a `SecureString` |
  | `SECRETS_PREFIX=P` | The secrets `P/sand.yml` and `P/github-app-private-key`, stored as plain text |
  | `CONFIG_SECRET=N` | The secret `N`, holding `sand.yml`. Without it, the config must be on the AMI, at `~/.config/sand/config.yml` or `~/sand.yml`. |
  | `KEY_SECRET=N` | The secret `N`, holding the key. Without it, and with `KEY_FILE`, the key file must be on the AMI. |
  | `KEY_COMMAND=1` | The key, wherever the config's `privateKeyCommand` reads it |

- The config names the key as the route expects, `privateKeyPath` for `KEY_FILE` and `privateKeyCommand` for `KEY_COMMAND`.
- A config with `vm.run.softnet`, such as the example in step 1, has `SOFTNET=1` in the settings.
- The instance is on a Dedicated Host, with an Amazon macOS AMI with macOS 26 or later on Apple silicon, or another AMI that has Homebrew, owned by a user other than root, and the AWS CLI, as listed under [Before you start](#before-you-start).
- `FILES_REF` and `FILES_SHA256` come from one release, as step 4 shows.
- The user data stays under 16 KB. The script is about 6 KB, and every setting at its longest, with secrets named by ARN, adds about 3 KB.
- The metadata service is on with tokens required, and the instance can reach GitHub, Homebrew and the AWS endpoints on port 443.

The first boot takes a while, because a Mac instance is slow to start, and sand then pulls the images it needs when it first starts. While `verify` waits for a VM or for the polls, it waits through a pull, says once a minute which image sand is still pulling, and stops when a pull fails. A pull that runs after `verify` has passed shows only in `sand.log`. You can tell that it worked without signing in:

- With a warm runner, the runner shows as idle in the organization's runner list on GitHub. With on-demand runners only, a job that asks for a runner type's label starts on the host.
- The log ends with `verify done`, and `/var/db/sand-bootstrap/ready` exists only once `verify` has passed. If the role also has `AmazonSSMManagedInstanceCore`, Session Manager can open a shell to read them with no key pair and no inbound rule.

These steps still need a person or another tool, because user data cannot do them:

- Registering the GitHub App, installing it on the organization and making the runner group, as the README's GitHub App section describes.
- Storing the key in Parameter Store or Secrets Manager. If Terraform stores it, the key is also in Terraform's state.
- Checking once that the Mac itself still gets a metadata token with the metadata block in force, as the section on blocking guests from the metadata address shows. On the command route, `verify` proves this, because it loads the key through the role.
- Turning the metadata service off after the first boot, if you choose that row under Instance metadata.
- Every later change to a live host, such as a new `sand.yml`, a rotated key or a new release, because user data runs only once. Run the phase from a shell or Session Manager, as the next sections describe.

## Running the phases by hand

`sand-host-bootstrap.sh` runs as root, every phase can be re-run, and `--help` lists every option.

| Phase | What it does |
| --- | --- |
| `install` | Installs sand and Tart with Homebrew as the user that owns it and pins them, links the chosen sand into `/opt/homebrew/bin`, installs Softnet with `--softnet`, sets the DHCP lease time, and installs the launchd job, the wrapper and, with `--block-imds`, the pf rules |
| `configure` | Writes the config (mode 600) to `~/.config/sand/config.yml`, or to `~/sand.yml` on a host that has one, and, unless you pass `--key-route command`, `~/.config/sand/github-app.pem` (mode 400) for the run user from the store, then validates the config |
| `start` | Loads the pf job if it is installed, then the sand job, and applies changes to sand's files only with `--reload` or `--restart` |
| `verify` | Runs `sand doctor --config` with that config and checks the pf rules and the job. Then it waits for a VM that accepts SSH since sand last replaced its VMs (a config taken without a reload replaces none), or with no warm runner, until sand has polled GitHub for 2.5 poll intervals without a failed poll. While it waits, the time sand spends pulling an image does not count against `--verify-timeout`, and a failed pull stops `verify` at once |
| `stop` | Lets sand drain to a stop, then takes the job out and leaves it disabled, so that a reboot does not start it. `start` serves again, and `all` never runs `stop` |

Open a shell on the instance and download the files at the commit you chose into one folder, because the script looks for the files it installs in its own folder. Set `FILES_SHA256` as in step 4, so that the files are checked against the commit you pinned:

```sh
FILES_REF=<full commit SHA>
FILES_SHA256=<SHA-256 of SHA256SUMS>
mkdir -p ~/sand-bootstrap && cd ~/sand-bootstrap
curl -fsSLO "https://raw.githubusercontent.com/sebdroid/sand/$FILES_REF/docs/ec2-mac/SHA256SUMS"
for f in $(awk '{ print $2 }' SHA256SUMS); do curl -fsSLO "https://raw.githubusercontent.com/sebdroid/sand/$FILES_REF/docs/ec2-mac/$f"; done
echo "$FILES_SHA256  SHA256SUMS" | shasum -a 256 -c - && shasum -a 256 -c SHA256SUMS && chmod 755 sand-host-bootstrap.sh
```

Go on only when every line printed `OK`, and read `sand-host-bootstrap.sh` before you run it as root. Run the phases from that folder:

```sh
sudo ./sand-host-bootstrap.sh --phase install --user ec2-user --block-imds
sudo ./sand-host-bootstrap.sh --phase configure \
  --region <region> --ssm-prefix /sand/prod --runner-prefix ec2-1
sudo ./sand-host-bootstrap.sh --phase start
sudo ./sand-host-bootstrap.sh --phase verify
```

On a host that user data set up, the files are already in `/var/db/sand-bootstrap/files`. Only root can enter that folder, so run the script by its full path, for example `sudo /var/db/sand-bootstrap/files/sand-host-bootstrap.sh --phase verify`.

For Secrets Manager, pass `--secrets-prefix sand/prod` instead of `--ssm-prefix`, or `--key-secret` and `--config-secret`. Add `--softnet` to the install phase for Softnet runners, and `--sand-version <version>` for one exact release. The `configure` phase runs the AWS CLI as the run user and logs which one it uses, looking first in `/usr/local/bin` and `/opt/homebrew/bin`.

### Fetching the config and key by hand

To fetch the config and key from the store without the script, as its `configure` phase does, such as for a launchd job set up by hand, first set the run user, its home and the config's path, and make the run user's folders. On a host set up before, whose config is the run user's `~/sand.yml`, set `CONFIG=$SAND_HOME/sand.yml` instead. For a run user other than `ec2-user`, put its name and home in the first two lines:

```sh
SAND_USER=ec2-user
SAND_HOME=/Users/ec2-user
SAND_GROUP=$(id -gn "$SAND_USER")
CONFIG=$SAND_HOME/.config/sand/config.yml
sudo -u "$SAND_USER" mkdir -p "$SAND_HOME/.config/sand" "$SAND_HOME/Library/Logs"
sudo chmod 700 "$SAND_HOME/.config/sand"
```

Then run the block below. It needs the AWS CLI, which you install with the steps under [Using AWS Secrets Manager](key-stores.md#using-aws-secrets-manager). Run it with your region, the prefix the two parameters share, and a name unique to this host, which replaces `@RUNNER_PREFIX@` in a config written for several hosts:

```sh
REGION=<region>
PREFIX=/sand/prod
RUNNER_PREFIX=<a name unique to this host>
(
  umask 077 && cd "$(mktemp -d)" &&
  aws ssm get-parameter --region "$REGION" --name "$PREFIX/sand.yml" --with-decryption --query Parameter.Value --output text > sand.yml &&
  aws ssm get-parameter --region "$REGION" --name "$PREFIX/github-app-private-key" --with-decryption --query Parameter.Value --output text > github-app.pem &&
  sed -i '' "s|@RUNNER_PREFIX@|$RUNNER_PREFIX|g" sand.yml &&
  sudo install -m 600 -o "$SAND_USER" -g "$SAND_GROUP" sand.yml "$CONFIG" &&
  sudo install -m 400 -o "$SAND_USER" -g "$SAND_GROUP" github-app.pem "$SAND_HOME/.config/sand/github-app.pem" &&
  rm -f github-app.pem sand.yml
) &&
  sudo -u "$SAND_USER" -H sand validate --config "$CONFIG"
```

For Secrets Manager, store each file as plain text with `--secret-string`, and read each one with `aws secretsmanager get-secret-value --region "$REGION" --secret-id "$PREFIX/sand.yml" --query SecretString --output text` and the same for `github-app-private-key`. A secret stored as binary prints `None`. `sand validate` rejects that as `sand.yml`, but it only checks that the key file can be read, so a key stored as binary first shows up when `sand doctor --config` checks the host. With `privateKeyCommand`, leave out the key's `aws` line, its `install`, and `github-app.pem` in the `rm`.

## Changing a running host

Run any phase again, or `--phase all`, with the options you used before. A re-run installs nothing that is already installed, upgrades nothing without `--upgrade`, leaves files that already match alone, and does not touch a running sand.

> [!IMPORTANT]
> Only a sand whose `sand run --help` lists `--watch-config` can reload. With an older sand, a new `sand.yml` needs `--restart`, and the script refuses `--reload`, because SIGHUP would stop that sand at once and lose its jobs.

To apply a change:

| Change | What to run |
| --- | --- |
| A new `sand.yml` in the store | `--phase configure`. sand picks up the file within a few seconds. When it serves the same, sand runs it at once and keeps its VMs, and otherwise lets its running jobs finish and restarts itself on it. If the file is invalid, sand keeps its old config, and `start` and `verify` print why. |
| A rotated key in the store, on the file route | `--phase configure`, then `--phase start --reload` |
| A new sand release | `--phase install --upgrade`, which also upgrades Tart and Homebrew's Softnet, or `--phase install` with the new `--sand-version`, then `--phase start --reload` |
| A host that the script set up before it used Homebrew | Move it to macOS 26 or later first, since the script refuses an older macOS in every phase; a host that stays on macOS 15 keeps the script from the commit that set it up. Then download the files at a commit whose script uses Homebrew as above, run `--phase stop`, which lets running jobs finish, `--phase install`, with `--softnet` if the host had Softnet, and `--phase start`. `install` refuses while the job is loaded. If `stop` says the running sand is too old to drain, take the job out with `sudo launchctl bootout system/dev.sand.runner` once no job runs, then go on with `install`. `install` removes the Tart and sand that the script installed before |
| New files from `docs/ec2-mac/` | Download the files at the new commit as above, run `--phase install`, then `--phase start`, adding `--restart` if the plist or `sand-launch.sh` changed |
| `~/.config/sand/env` | A restart as under [Stop and restart](headless-mac.md#stop-and-restart), because the script does not track this file |
| Taking the host out of service, or a reboot | `--phase stop`, then `--phase start` to serve again |

`--reload` lets running jobs finish before sand restarts itself, as in [Reloading the config](../README.md#reloading-the-config), so the script can wait as long as the longest job. `--reload-timeout SEC` ends that wait, but not the reload. `--restart` stops sand's VMs and any job in them. When sand's files changed and you give neither option, `start` stops before it changes anything.

`--phase stop` takes the steps under [Drain to a stop](headless-mac.md#drain-to-a-stop): it sends sand SIGUSR1, waits until sand has let its running jobs finish and stopped its VMs, and then takes the job out and disables it. It waits with no limit unless you give `--stop-timeout SEC`, and sand goes on draining when the script stops waiting. When sand ends during the drain and launchd does not start it again, the script loads the job again, so that a new sand takes up the VMs and finishes the drain. A stop that finds the job loaded with no process and no request has no sand to drain, so it takes the job out and fails when a VM still runs. With the request there, it waits instead for the sand that launchd starts again, which drains at once, to finish the drain. It refuses a sand too old to know SIGUSR1, and it fails with a message when a VM still runs once sand is done, since such a VM can hold a job. `--phase start` then deletes the request that sand kept, enables the job and loads it again. Unless you pass `--restart`, it refuses while sand still drains, or while VMs from its drain still run.

Once the metadata service is off, leave out the store options, and `configure` keeps the files in place.

## Loading the key without a file

To keep no key file on the host, set `KEY_COMMAND=1` in user data (`--key-route command` for the phases) and name the key with `privateKeyCommand`. The setup then fetches only the config, and sand reads the key from the store whenever it loads it, as the key store guide describes.

This is the example config with the key read from Secrets Manager, kept as [fixtures/sample_runner_types_ec2_mac_key_command.yml](../fixtures/sample_runner_types_ec2_mac_key_command.yml):

```yaml
# A fault of the host, such as the Mac's DHCP server running out of leases, fails every type's VMs and parks them
# until sand reloads. Nobody may be there to reload it, so uncomment these lines to let a parked type try again after
# an hour.
# defaults:
#   parkFor: 1h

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
  - clientId: Iv23liExampleClient0
    privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, us-east-1, --secret-id, sand/prod/github-app-private-key, --query, SecretString, --output, text]
    organizations: [my-org]
    runnerGroup: sand
```

The [key store guide's Parameter Store section](key-stores.md#using-parameter-store) has the key line for Parameter Store. Keep `--region` in either line, because neither the launchd job nor the `verify` phase sets a region, and give `aws` by the path that `command -v aws` prints on the host.

With a prefix, `configure` reads only `sand.yml` under it, and your `privateKeyCommand` reads `github-app-private-key` under the same prefix. With secrets named one by one, give only `CONFIG_SECRET` and put the key's secret in the command. `configure` stops before it changes anything if the config and the route disagree.

When a host moves to this route, delete the old key file yourself, but only once sand runs from the new config, because until then sand can still read it. When a host moves back to the file route, sand reads the key file once it reloads the new config by itself, and until then `start` and `all` stop with a message unless you pass `--reload`. A rotated key needs a reload that you send yourself, as under [Reload](headless-mac.md#reload), because `--phase start --reload` does not see a change in the store.

On this route sand uses the role for as long as it runs, so the metadata service stays on, and the [metadata block](#blocking-guests-from-the-metadata-address) is all that keeps guests away from the role and the key. On the file route, you can turn the service off once `configure` has run.

## Hardening

Nothing here is needed for sand to work. It limits what a CI job can reach from a guest, and how much you need depends on whether the host keeps an instance role.

### Instance metadata

A guest reaches the metadata service at `169.254.169.254` through the host, and the role's credentials are behind it. Pick the row that fits your host:

| The host needs | Setup | What a guest could take |
| --- | --- | --- |
| No AWS access | No instance profile, and the metadata service turned off after the first boot | Nothing |
| The role only to fetch the config and key | Run `install` and `configure`, turn the metadata service off, then run `start` | Nothing |
| The role while sand runs | Require tokens, keep the hop limit at 1, and block guests as described below | The role's credentials, if the block fails |

Set the options at launch with `--metadata-options`, or on a running instance, where they apply without a restart:

```sh
aws ec2 modify-instance-metadata-options --instance-id <id> --http-tokens required --http-put-response-hop-limit 1 --http-endpoint enabled
aws ec2 modify-instance-metadata-options --instance-id <id> --http-endpoint disabled
```

- `--http-tokens required` turns off the older protocol, in which one plain request returns the role's credentials. The AWS CLI, EC2 macOS Init and SSM Agent already use tokens.
- `--http-put-response-hop-limit 1` helps, but AWS describes it for containers and not for VMs behind a host's NAT, so do not count on it alone to stop a guest.
- `--http-endpoint disabled` turns the service off. Leave it on for the first boot, because user data and the key pair arrive through it. Once it is off, `configure` cannot read the stores and Session Manager cannot connect, because both get the role's credentials through it. Turn it back on with `--http-endpoint enabled` when you need a shell.

User data runs every phase in one go, so the service is still on when sand starts. Use the block below as well, which `user-data.sh` turns on by default.

### Blocking guests from the metadata address

If the host keeps its instance role, CI guests must not reach its credentials. Softnet is the recommended way to block them. Use `pf` where the host cannot run Softnet, or for the runners that do not use it:

| | `pf` (`--block-imds`) | Softnet (`--softnet`, then `vm.run.softnet: true`) |
| --- | --- | --- |
| Blocks | The metadata service's two addresses only | Everything except public IPv4 addresses and the host, so also the VPC, the LAN and other VMs, and with `softnetBlockHost` the host too, apart from DNS on port 53 |
| Scope | Every VM whose traffic the Mac routes (Tart's default network and Softnet), whatever its bridge | Each runner that sets it |
| Needs | Root at setup, any macOS | macOS 26 or later, `softnet` with the SUID bit or passwordless sudo |

With `--block-imds`, the setup loads `docs/ec2-mac/sand-guest-imds.pf` into the pf anchor `com.apple/050.sand-guest-imds`:

```text
# No interface and no source range: a guest's packet comes in on its own bridge, whatever that bridge is called and
# whatever address the guest has. The Mac's own requests to the metadata service go out, so these rules never match them.
block drop in quick inet from any to 169.254.169.254
block drop in quick inet6 from any to fd00:ec2::254
```

Because the rules name no interface and no address range, they cover every guest whichever bridge its network gets, and you tell the script nothing about your VMs' networks. The [notes on guest and host isolation](notes/guest-host-isolation.md#why-the-metadata-rules-name-no-interface) explain why.

> [!WARNING]
> A VM started by hand with `tart run --net-bridged` is not covered, because it sits on the Mac's network instead of behind its NAT, so the Mac does not route its traffic. sand never starts a VM that way, so do not start one yourself on a host that keeps its role.

These two rules have not yet been tested, so check that they are loaded with `sudo pfctl -a com.apple/050.sand-guest-imds -sr`, and that the Mac itself still gets a metadata token, before you rely on them:

```sh
sudo pfctl -a com.apple/050.sand-guest-imds -sr
curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60"
```

The first command prints the two rules, and the second prints a token.

pf cannot report a change, so a root launchd job checks the rules every 10 seconds, reloads them if needed, and writes a marker only while they are in force. This is its plist, `docs/ec2-mac/dev.sand.pf-guest-imds.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.sand.pf-guest-imds</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/local/libexec/sand/sand-pf-load.sh</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StartInterval</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>/var/log/sand-pf-guest-imds.log</string>
	<key>StandardErrorPath</key>
	<string>/var/log/sand-pf-guest-imds.log</string>
</dict>
</plist>
```

With `--block-imds`, the wrapper will not start sand without a fresh marker. If the rules disappear and cannot be reloaded, the job sends sand SIGTERM so that sand stops its VMs and their jobs, and the wrapper keeps sand stopped until the rules are back.

Keep `softnetBlockHost` on for every Softnet runner, because the metadata block alone leaves services on the Mac, such as Remote Login, open to jobs, as [Hardening a sand host](guest-host-isolation.md) explains.

#### Installing the block by hand

To install the block without the setup script, do what its install and start phases do, in their order: check that pf parses the rules, install the three files where the script puts them, put the rules in force once, and load their job. Run this from a checkout of this repository:

```sh
sudo pfctl -n -a com.apple/050.sand-guest-imds -f docs/ec2-mac/sand-guest-imds.pf &&
  sudo install -d -m 755 -o root -g wheel /usr/local/etc/sand /usr/local/libexec/sand &&
  sudo install -m 644 -o root -g wheel docs/ec2-mac/sand-guest-imds.pf /usr/local/etc/sand/guest-imds.pf &&
  sudo install -m 755 -o root -g wheel docs/ec2-mac/sand-pf-load.sh /usr/local/libexec/sand/sand-pf-load.sh &&
  sudo install -m 644 -o root -g wheel docs/ec2-mac/dev.sand.pf-guest-imds.plist /Library/LaunchDaemons/dev.sand.pf-guest-imds.plist &&
  sudo /usr/local/libexec/sand/sand-pf-load.sh &&
  sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.pf-guest-imds.plist
```

Then make the launchd job of sand wait for the block: set `SAND_REQUIRE_GUEST_IMDS_BLOCK` to `1` in its plist, and restart the job while the host is idle, because launchd reads a plist only when it loads the job:

```sh
sudo plutil -replace EnvironmentVariables.SAND_REQUIRE_GUEST_IMDS_BLOCK -string 1 /Library/LaunchDaemons/dev.sand.runner.plist
sudo launchctl bootout system/dev.sand.runner
while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

If you install the block before the launchd job of sand exists, set `SAND_REQUIRE_GUEST_IMDS_BLOCK` to `1` in your copy of the plist when you first install the job, and leave out this second block.

#### Removing the block by hand

First take the launchd job of sand out with the first three commands under [Uninstall](headless-mac.md#uninstall), or keep it and run the second block above with `-string 0` in place of `-string 1`, since a job that requires the block does not start sand without it. Then take out the block's job, so that it cannot load the rules again, flush its rules and delete its files:

```sh
sudo launchctl bootout system/dev.sand.pf-guest-imds
while sudo launchctl print system/dev.sand.pf-guest-imds >/dev/null 2>&1; do sleep 2; done
sudo pfctl -a com.apple/050.sand-guest-imds -F rules
sudo rm -f /Library/LaunchDaemons/dev.sand.pf-guest-imds.plist /usr/local/libexec/sand/sand-pf-load.sh /usr/local/etc/sand/guest-imds.pf /var/log/sand-pf-guest-imds.log
sudo rm -rf /private/var/db/sand
```

This leaves pf enabled, since the loader turns it on when it is off.

### Letting jobs use the instance role

To let jobs use the role on purpose, turn `BLOCK_IMDS` off in user data (or leave out `--block-imds`), raise the hop limit to 2, and on Softnet runners add `softnetAllow: ["169.254.169.254/32"]` under `vm.run`:

```sh
aws ec2 modify-instance-metadata-options --instance-id <id> --http-put-response-hop-limit 2
```

Every job can then act as the role, which here can read the config and the GitHub App key. [`aws-actions/configure-aws-credentials`](https://github.com/aws-actions/configure-aws-credentials) does not need this with OIDC or keys from secrets. Only its "AssumeRole using existing credentials" mode reads instance metadata. On Softnet, if the VPC resolves your STS endpoint to a private address, allow that subnet.

## Logs

When user data fails, read `/var/log/sand-bootstrap.log` with `sudo tail`, or `/var/log/amazon/ec2/ec2-macos-init.log` if that file is missing. It is missing when the script stopped before it opened its log, for example on a line above it that the shell could not parse, such as one with an unmatched quote. When sand does not start, read `sand-launchd.log`, and `/var/log/sand-pf-guest-imds.log` if the wrapper waits for the metadata block.

## Changing the bootstrap files

User data refuses files that do not match `SHA256SUMS`, so after you change a file in `docs/ec2-mac/`, regenerate it and set `FILES_REF` and `FILES_SHA256` to the new commit:

```sh
cd docs/ec2-mac
shasum -a 256 dev.sand.pf-guest-imds.plist dev.sand.runner.plist sand-guest-imds.pf \
  sand-host-bootstrap.sh sand-launch.sh sand-pf-load.sh > SHA256SUMS
```

## References

| What it shows | Source |
| --- | --- |
| User data is readable by anything on the instance | [AWS, Instance metadata and user data](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-instance-metadata.html) |
| Secrets Manager adds a hyphen and six random characters to each ARN | [AWS Secrets Manager, IAM policies](https://docs.aws.amazon.com/secretsmanager/latest/userguide/auth-and-access_iam-policies.html) |
| A customer managed KMS key also needs `kms:Decrypt` | [Parameter Store access](https://docs.aws.amazon.com/systems-manager/latest/userguide/sysman-paramstore-access.html), [Secrets Manager policy examples](https://docs.aws.amazon.com/secretsmanager/latest/userguide/auth-and-access_examples.html) |
| The AWS CLI and Homebrew come with Amazon's macOS AMIs | [AWS, macOS AMI default packages](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/macos-ami-overview.html#macos-ami-default-packages) |
| What the token, hop limit and endpoint options do | [AWS, Configure instance metadata options](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-options.html) |
| User data and the key pair arrive through the metadata service | [AWS, Instance metadata options for new instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-IMDS-new-instances.html) |
| The metadata service's IPv6 address is `fd00:ec2::254` | [AWS, Access instance metadata](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html) |
| User data is at most 16 KB before base64 encoding, and a script in it starts with `#!` | [AWS, Run commands when you launch an EC2 instance with user data input](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/user-data.html) |
| `file()` returns a file's contents without filling `${...}`, and `templatefile()` fills them | [Terraform, templatefile function](https://developer.hashicorp.com/terraform/language/functions/templatefile) |
| A Mac Dedicated Host can be released only 24 hours after it is allocated | [AWS, Amazon EC2 Mac instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-mac-instances.html) |
| A change to `user_data` stops and starts the instance | [Terraform AWS provider, aws_instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/instance) |
| `pfctl -a` applies `-F` only to the rules of the anchor it names, and `-F rules` flushes the filter rules | `man pfctl` on macOS |
