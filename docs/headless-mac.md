# Running sand at boot

This guide adds a launchd job to the README's [Install](../README.md#install) and [Quick start](../README.md#quick-start), so that sand starts at boot, whether or not anyone signs in. sand runs as a launchd job in the system domain, under a standard user of its own called the run user. macOS never asks a launchd daemon about local network access. The section [When nobody signs in](#when-nobody-signs-in) adds what changes on a Mac that nobody signs in to, such as one in a cupboard or an EC2 Mac.

A CI job in a VM can reach services that listen on the Mac itself, such as a dev server or file sharing. [Hardening a sand host](guest-host-isolation.md) explains how to prevent that.

## Before you start

- Run every command as an admin, in one shell. A command sent on its own, as with `ssh <host> <command>`, has neither the variables that earlier steps set nor a login shell's `PATH`, so give it both, with `/usr/local/bin` and `/opt/homebrew/bin` on the `PATH`.
- If the Mac runs GitHub's own self-hosted runner application, take it out first, as under [Replacing a self-hosted runner](#replacing-a-self-hosted-runner). On a Mac that nobody sits at, or that your organization manages, read [A Mac that nobody sits at](#a-mac-that-nobody-sits-at) too.
- Clone this repository and stay in its folder, because the job's files are in it, under `docs/ec2-mac/` because the EC2 setup uses them too:

  ```sh
  git clone https://github.com/sebdroid/sand.git && cd sand
  ```

- Install Tart and sand as the README's Install describes, or leave both to the setup script with the steps under [Using the bootstrap script instead](#using-the-bootstrap-script-instead). The wrapper starts `/usr/local/bin/sand` when that is there, as after the README's install by hand, and otherwise `/opt/homebrew/bin/sand`, the sand that Homebrew has linked. When Homebrew says that a `sand@<version>` formula was installed but not linked, run `brew link sebdroid/tap/sand@<version>`, which links it in place of `sand`. To go back, run `brew unlink sebdroid/tap/sand@<version>` before `brew link sebdroid/tap/sand`, which Homebrew refuses while the other is linked.
- Register the GitHub App and put its key and the config in `~/.config/sand/`, as the README's Quick start does, but leave out its last two commands, `sand validate` and `sand run`. Step 2 moves the key and config to the run user and checks the config as that user. A `sand run` of your own would pull the images into your home rather than the run user's, and over SSH Tart has no unlocked keychain to start a VM with. If the config and key are in Parameter Store or Secrets Manager, skip this, because step 2 can fetch them.

  For macOS and Linux runners that boot on demand, start from the config under [Working out a config for a host](sizing.md#working-out-a-config-for-a-host) in place of the Quick start's. Put in your own `clientId` and `organizations`, your server's `serverUrl` or no `serverUrl` for github.com, and as `runnerGroup` a group that you create first under the organization's **Settings** > **Actions** > **Runner groups**, allowed only for the repositories whose jobs it should run. Without `runnerGroup`, the runners join the default group, which every private repository can use, as the README's [note on runner groups](../README.md#github-app) says.
- If a runner in your config sets `vm.run.softnet`, install Softnet with the steps under [Installing Softnet](guest-host-isolation.md#installing-softnet).

Set this once, in the shell you use for every step:

```sh
SAND_USER=sand
```

## Files

All but the last three files are in the run user's home, not yours. The paths assume a run user called `sand`.

| File | Path |
| --- | --- |
| Config | `/Users/sand/.config/sand/config.yml`, or `/Users/sand/sand.yml` on a host set up before, which the job runs while that file exists |
| GitHub App key | `/Users/sand/.config/sand/github-app.pem` |
| Environment file, if you make one | `/Users/sand/.config/sand/env` |
| sand's log | `/Users/sand/Library/Logs/sand.log` |
| Log of the wrapper and launchd | `/Users/sand/Library/Logs/sand-launchd.log` |
| Login keychain, which the wrapper creates | `/Users/sand/Library/Keychains/login.keychain-db` |
| Records of runners, and a request to drain to a stop | `/Users/sand/.local/state/sand` |
| VMs and images | `/Users/sand/.tart` |
| Tool cache images and Actions runner downloads | `/Users/sand/.cache/sand` |
| launchd job | `/Library/LaunchDaemons/dev.sand.runner.plist` |
| Wrapper | `/usr/local/libexec/sand/sand-launch.sh` |
| sand | `/opt/homebrew/bin/sand` after the install with Homebrew, or `/usr/local/bin/sand` after the install by hand |

## 1. Create the run user

The run user is an account that is only for sand and that nobody signs in as. Tart needs the run user's login keychain unlocked to start a VM, and with nobody signed in nothing unlocks it, so the wrapper in step 3 makes that keychain itself, with an empty password, and unlocks it at every start. This works only for an account whose keychain the wrapper made. An account that has signed in, at the screen, through automatic login or through Screen Sharing, has a login keychain with its own password, which the wrapper cannot unlock. So create a new account for sand, never sign in as it, and keep nothing else in its keychain.

If sand has to run as an account that is also used for other things, such as a service account that people or other tools sign in as, do not make it the run user. Run sand as a launch agent of that account instead, as [signed-in-mac.md](signed-in-mac.md) describes, where its own sign-in unlocks its keychain. If the Mac has to start sand by itself after a restart, turn on automatic login for that account, which needs FileVault off.

Create the run user as a standard user, not an admin, and look up its home folder and the config's path in it. `sysadminctl` asks for a password, which sand never uses, so it can be one that nobody keeps. `createhomedir` makes the home folder:

```sh
sudo sysadminctl -addUser "$SAND_USER" -password -
sudo createhomedir -c -u "$SAND_USER"
SAND_HOME=$(dscl . -read "/Users/$SAND_USER" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
CONFIG=$SAND_HOME/.config/sand/config.yml
```

Without a terminal to ask at, give the password in place of `-`, as in `-password "$(openssl rand -hex 24)"`. If you created the run user earlier and nobody has signed in as it, run only the last two lines. On a host set up before, whose config is the run user's `~/sand.yml`, set `CONFIG=$SAND_HOME/sand.yml` instead, because the job runs that file while it exists, even next to a `~/.config/sand/config.yml`.

## 2. Put the config and key in the run user's home

The config goes to `~/.config/sand/config.yml` in the run user's home, `$CONFIG`, which the wrapper reads unless the env file sets `SAND_CONFIG`. It names the key as `privateKeyPath: ~/.config/sand/github-app.pem`, and sand reads `~` as the run user's home. First make the folders, with the config folder readable only by the run user:

```sh
SAND_GROUP=$(id -gn "$SAND_USER")
sudo -u "$SAND_USER" mkdir -p "$SAND_HOME/.config/sand" "$SAND_HOME/Library/Logs"
sudo chmod 700 "$SAND_HOME/.config/sand"
```

Then move the config and key from your `~/.config/sand/` into them, and check the config as the run user:

```sh
sudo install -m 600 -o "$SAND_USER" -g "$SAND_GROUP" ~/.config/sand/config.yml "$CONFIG" &&
  sudo install -m 400 -o "$SAND_USER" -g "$SAND_GROUP" ~/.config/sand/github-app.pem "$SAND_HOME/.config/sand/github-app.pem" &&
  sudo -u "$SAND_USER" -H sand validate --config "$CONFIG" &&
  rm -f ~/.config/sand/config.yml ~/.config/sand/github-app.pem
```

Go on to step 3 only when the first line that `sand validate` prints starts with `Config is valid`, and no line starts with `- [error]`. The last command deletes your own copies of the config and the key, so that only the run user's are left. A `sand` command of yours without `--config` would otherwise read the copy in your home.

To load the key with `privateKeyCommand` instead, leave out the second `install` command and the key in the `rm`. Which stores suit the launchd job, and which have not been tried under it, is in [key-stores.md](key-stores.md#which-store-suits-which-way-of-running).

### If the config and key are in Parameter Store or Secrets Manager

If the config and key are in a store, as on an EC2 Mac, fetch them as the setup script's configure phase does. Set `SAND_USER` as under Before you start and `SAND_HOME` and `CONFIG` as in step 1, and run the first block of step 2, which sets `SAND_GROUP` and makes the folders. Then run the block below in place of the second one. It needs the AWS CLI, which you install with the steps under [Using AWS Secrets Manager](key-stores.md#using-aws-secrets-manager). Run it with your region, the prefix the two parameters share, and a name unique to this host, which replaces `@RUNNER_PREFIX@` in a config written for several hosts:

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

For Secrets Manager, store each file as plain text with `--secret-string`, and read each one with `aws secretsmanager get-secret-value --region "$REGION" --secret-id "$PREFIX/sand.yml" --query SecretString --output text` and the same for `github-app-private-key`. A secret stored as binary prints `None`. `sand validate` rejects that as `sand.yml`, but it only checks that the key file can be read, so a key stored as binary first shows up when step 4 runs `sand doctor --config`. With `privateKeyCommand`, leave out the key's `aws` line, its `install`, and `github-app.pem` in the `rm`.

Environment variables for sand and Tart, such as `TART_REGISTRY_PASSWORD` or `TART_HOME`, go in `$SAND_HOME/.config/sand/env`, which the wrapper reads at every start. The wrapper refuses to start unless the run user owns that file with mode 600 or 400. A `SAND_CONFIG` set there replaces `$CONFIG` as the config.

## 3. Install the wrapper

The launchd job starts this wrapper, `docs/ec2-mac/sand-launch.sh`:

```sh
#!/bin/zsh
set -euo pipefail

guest_imds_marker=/private/var/db/sand/guest-imds-blocked
guest_imds_max_age=180
guest_imds_wait=120

guest_imds_blocked() {
  local -a st
  [[ -f $guest_imds_marker && ! -L $guest_imds_marker ]] || return 1
  st=($(stat -f '%u %m' "$guest_imds_marker")) || return 1
  (( st[1] == 0 )) || return 1
  local age=$(( $(date +%s) - st[2] ))
  (( age >= 0 && age <= guest_imds_max_age )) || return 1
  [[ $(<"$guest_imds_marker") == "$(sysctl -n kern.bootsessionuuid)" ]]
}

case ${SAND_REQUIRE_GUEST_IMDS_BLOCK:-0} in
  0) ;;
  1)
    waited=0
    until guest_imds_blocked; do
      if (( waited >= guest_imds_wait )); then
        print -u2 "refusing to start sand: SAND_REQUIRE_GUEST_IMDS_BLOCK is 1 and $guest_imds_marker is missing, stale or not from this boot, so guests may be able to reach instance metadata; see /var/log/sand-pf-guest-imds.log"
        exit 75
      fi
      (( waited > 0 )) || print -u2 "waiting up to ${guest_imds_wait}s for $guest_imds_marker"
      sleep 5
      (( waited += 5 ))
    done
    ;;
  *)
    print -u2 "refusing to start sand: SAND_REQUIRE_GUEST_IMDS_BLOCK must be 0 or 1, not '$SAND_REQUIRE_GUEST_IMDS_BLOCK'"
    exit 78
    ;;
esac

env_file="$HOME/.config/sand/env"
if [[ -e $env_file ]]; then
  if [[ $(stat -f '%Lp %u' "$env_file") != (600|400)" "$(id -u) ]]; then
    print -u2 "refusing to read $env_file: it must be owned by $(id -un) with mode 600 or 400"
    exit 78
  fi
  set -a
  source "$env_file"
  set +a
fi

# The README's install by hand puts sand in /usr/local/bin, and Homebrew links one sand formula into its bin.
sand=/usr/local/bin/sand
[[ -x $sand ]] || sand=/opt/homebrew/bin/sand
if [[ ! -x $sand ]]; then
  print -u2 "refusing to start sand: neither /usr/local/bin/sand nor /opt/homebrew/bin/sand can be run"
  exit 78
fi

# A launchd daemon has no user session, so a keychain named without its path is looked for among the system's
# keychains and not found. Every command here names the file.
keychain=$HOME/Library/Keychains/login.keychain-db
step="making the folder for the login keychain"
trap 'st=$?; (( st == 0 )) || print -u2 "sand-launch: stopped with status $st while $step"' EXIT
(umask 077; mkdir -p "${keychain:h}")
if [[ ! -e $keychain ]]; then
  step="creating the login keychain"
  security create-keychain -p '' "$keychain"
fi
step="unlocking the login keychain"
security unlock-keychain -p '' "$keychain"
# A new keychain locks itself after five minutes and on sleep, and tart needs it unlocked for every VM it starts.
security set-keychain-settings "$keychain" || print -u2 "sand-launch: could not turn off the lock timeout of $keychain (status $?); VMs may fail to start once it locks"
trap - EXIT

# A sand from before --watch-config would refuse the flag and exit, and launchd would start it again every 30 seconds.
watch=()
[[ $("$sand" run --help 2>/dev/null) != *--watch-config* ]] || watch=(--watch-config)

# The job's working folder is the run user's home, so a host set up before, whose config is ~/sand.yml, still runs it.
# With none of these, sand's own error names the place a new host should use.
config=${SAND_CONFIG:-}
if [[ -z $config ]]; then
  places=("$PWD/sand.yml" "$HOME/.config/sand/config.yml" "$HOME/sand.yml")
  config=${places[2]}
  for place in $places; do
    if [[ -e $place ]]; then
      config=$place
      break
    fi
  done
  for place in $places; do
    [[ ! -e $place || $place -ef $config ]] || print -u2 "sand-launch: running $config, so $place is not read; remove one of them"
  done
fi
exec "$sand" run $watch --config "$config" "$@"
```

The wrapper unlocks the run user's login keychain, which Tart needs to start a VM even when nobody is signed in, as [Tart's FAQ](https://github.com/openai/tart/blob/main/docs/faq.md#headless-machines) says. It then runs `sand run` from `/usr/local/bin/sand`, or without it from `/opt/homebrew/bin/sand`, with `--watch-config` when the installed sand has that option, so sand reloads a changed config by itself. It runs the first config of these that exists: `sand.yml` in its working folder, which is the run user's home, then `~/.config/sand/config.yml`, then `~/sand.yml`. So a host set up before keeps running its `~/sand.yml`, a new host runs `~/.config/sand/config.yml`, and `sand-launchd.log` names a file that is left unread.

Install the wrapper, with its folder:

```sh
sudo install -d -m 755 -o root -g wheel /usr/local/libexec/sand &&
  sudo install -m 755 -o root -g wheel docs/ec2-mac/sand-launch.sh /usr/local/libexec/sand/sand-launch.sh
```

sand pulls the images it needs when it first starts, so the first job waits for its image, which is tens of gigabytes. `sand.log` shows the pull as `prepare source <image>` for a warm runner or `image <image> is not pulled yet` for a waiting job, and a failed pull as `prepare source <image> failed` or `prepare image <image> failed`. While a pull runs, sand logs `pull <image>:` and how long it has taken every 30 seconds. To pull the images ahead of time once step 2 has put the config in place, run `sand prepare --no-tool-caches` as the run user with the env file read as the wrapper reads it, so that it uses the job's `TART_HOME`, `SAND_CONFIG` and registry login:

```sh
sudo -u "$SAND_USER" -H zsh -c 'set -a; [[ ! -e ~/.config/sand/env ]] || source ~/.config/sand/env; exec sand prepare --no-tool-caches --config "${SAND_CONFIG:-$1}"' _ "$CONFIG"
```

`--no-tool-caches` makes it only pull. `sand prepare` prints its log lines in the terminal as it goes. Building a tool cache boots a VM, which needs the keychain that the wrapper makes only when step 4 starts the job, and sand builds the caches itself once it serves and the Mac is idle.

## 4. Install and start the launchd job

The job starts the wrapper as the run user at every boot. Keep its `UserName` key. Without it the job does not start as the run user, so the wrapper refuses an env file that the run user owns or sand refuses to run as root, and launchd tries again every 30 seconds with the reason in `sand-launchd.log`. This is its template, `docs/ec2-mac/dev.sand.runner.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!--
  sand's launchd job. It starts sand at boot as the run user: a standard user that is only for sand and that
  nobody signs in as, because the launch script makes that user's login keychain with an empty password.

  Replace @USER@ with the short name of the user that runs sand, everywhere in this file. If that user's home
  folder is not in /Users, write the whole home folder wherever a path below starts with /Users/.
-->
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.sand.runner</string>
	<!-- The launch script unlocks the run user's login keychain and then runs sand run. -->
	<key>ProgramArguments</key>
	<array>
		<string>/usr/local/libexec/sand/sand-launch.sh</string>
	</array>
	<!-- The run user. Without it the job runs as root, and sand refuses to run as root. -->
	<key>UserName</key>
	<string>@USER@</string>
	<key>WorkingDirectory</key>
	<string>/Users/@USER@</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>/Users/@USER@</string>
		<!-- /usr/local/bin comes first, so Tart runs the softnet there, which has the setuid bit, and not Homebrew's. -->
		<key>PATH</key>
		<string>/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>SAND_LOG_FILE</key>
		<string>/Users/@USER@/Library/Logs/sand.log</string>
		<!-- 1 only on a Mac that blocks its VMs from instance metadata: the launch script then waits for that block. -->
		<key>SAND_REQUIRE_GUEST_IMDS_BLOCK</key>
		<string>0</string>
	</dict>
	<!-- launchd starts the launch script again whenever it exits, at most once every 30 seconds. -->
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<!-- sand gets 60 seconds to stop its VMs before launchd ends it. -->
	<key>ExitTimeOut</key>
	<integer>60</integer>
	<key>StandardOutPath</key>
	<string>/Users/@USER@/Library/Logs/sand-launchd.log</string>
	<key>StandardErrorPath</key>
	<string>/Users/@USER@/Library/Logs/sand-launchd.log</string>
</dict>
</plist>
```

`@USER@` is the run user, and the job needs nothing else from you. If its home is not in `/Users`, write the whole home in place of `/Users/@USER@`. `SAND_REQUIRE_GUEST_IMDS_BLOCK` stays `0`, except on an EC2 Mac that blocks its VMs from instance metadata: there, install the block first as under [Installing the block by hand](ec2-mac.md#installing-the-block-by-hand), and change it to `1` in your copy. launchd starts the wrapper again whenever it exits, at most once every 30 seconds. The job's `PATH` puts `/usr/local/bin` first, so Tart runs the `softnet` from [Installing Softnet](guest-host-isolation.md#installing-softnet) and not Homebrew's, which has no setuid bit. `/opt/homebrew/bin` comes next, so sand finds the Tart that Homebrew installed. Keep no `tart` of your own in `/usr/local/bin` next to Homebrew's, because the job would run that one.

Copy the template, open the copy in an editor and put the run user's name in place of every `@USER@`, as its first comment says:

```sh
cp docs/ec2-mac/dev.sand.runner.plist ~/dev.sand.runner.plist
nano ~/dev.sand.runner.plist
```

Or let `sed` write the copy, with the home from step 1: `sed -e "s|/Users/@USER@|$SAND_HOME|g" -e "s/@USER@/$SAND_USER/g" docs/ec2-mac/dev.sand.runner.plist > ~/dev.sand.runner.plist`.

Check the copy. The first line must print `0`, the second the run user's name, and the third `OK`:

```sh
grep -c '@USER@' ~/dev.sand.runner.plist
plutil -extract UserName raw ~/dev.sand.runner.plist
plutil -lint ~/dev.sand.runner.plist
```

Install the job and start it:

```sh
sudo install -m 644 -o root -g wheel ~/dev.sand.runner.plist /Library/LaunchDaemons/dev.sand.runner.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

Check that it started:

```sh
sudo launchctl print system/dev.sand.runner | grep -E 'state =|last exit code'
sudo -u "$SAND_USER" tail -n 20 "$SAND_HOME/Library/Logs/sand-launchd.log"
```

The first line shows `state = running` once the wrapper runs. Otherwise the last exit code and the wrapper's lines in `sand-launchd.log` say what stopped it, and launchd tries again every 30 seconds.

Then check the host as the run user, with the `SAND_CONFIG` path if you set one:

```sh
sudo -u "$SAND_USER" -H sand doctor --config "$CONFIG"
```

With no error, it prints a line that starts with `Your system is ready to run sand`, followed by any warnings, and it exits 1 after a line that starts with `- [error]`. `sand doctor --jobs --config "$CONFIG"`, run the same way, also shows the App's permissions and the route each queued job would get.

sand serves once `sand.log` shows `SSH ready after` for a warm runner, or, with on-demand runners only, once a job that asks for a runner type's label starts on the Mac. After a line with `without a reload: running config`, an earlier `SSH ready after` still counts, because sand replaced no VM for it, but not one from before a `reload called off` line, since the drain before that removed idle runners. A line with `no successful poll of` means that sand cannot read GitHub's queue, and a line with `not applied` names what is wrong with a changed config that sand did not take.

To try on-demand runners, add a workflow such as this one, with the labels of your runner types, as a file in `.github/workflows/` on the default branch of a repository that the runner group allows, and run it with **Run workflow** on the repository's **Actions** tab:

```yaml
on: workflow_dispatch
jobs:
  mac:
    runs-on: [self-hosted, macos-26]
    steps:
      - run: sw_vers
  linux:
    runs-on: [self-hosted, ubuntu]
    steps:
      - run: uname -a
```

While each VM runs, its runner shows under the organization's **Settings** > **Actions** > **Runners**, named after its type and five hex characters, and it goes when sand removes the VM.

## Using the bootstrap script instead

If you would rather have a script install Tart, sand and the job, use the EC2 setup's bootstrap script, which is written for any Apple silicon Mac with macOS 26 or later. It fits the Mac this guide sets up: Homebrew stays under your own admin account, the run user from step 1 is a standard user that you never sign in as, you run the script with `sudo` from your own account, and the launchd job starts sand at boot.

Its install phase does the README's Install with Homebrew, the `brew link` under Before you start and steps 3 and 4, and also shortens the DHCP lease to 10 minutes. It runs every `brew` command as the user that owns `/opt/homebrew`, never as root, and stops when Homebrew is missing or root owns it. sand and Tart run as the run user, and the script stops if the run user cannot run them. With `--softnet` it installs Softnet in `/usr/local/bin`, as [Installing Softnet](guest-host-isolation.md#installing-softnet) does. On a Mac without Tart it refuses to install with less than 50 GB of free disk, and it skips that check once Tart is installed, so after the README's Install check the free space yourself with `df -g /System/Volumes/Data`. Read `docs/ec2-mac/sand-host-bootstrap.sh` before you run it as root. It installs the newest sand, or with `--sand-version 1.2.3` the release `v1.2.3` from the tap's `sand@1.2.3` formula, which has to be in the tap's [Formula](https://github.com/sebdroid/homebrew-tap/tree/main/Formula) folder. After step 1, run the install phase, adding `--softnet` for Softnet runners:

```sh
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase install --user "$SAND_USER"
```

Then do step 2, and start the job with the start phase:

```sh
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase start --user "$SAND_USER"
```

Then check the host with the verify phase, which checks it as step 4 does, waits for sand to serve and ends with `verify done`:

```sh
sudo docs/ec2-mac/sand-host-bootstrap.sh --phase verify --user "$SAND_USER"
```

## Stop and restart

```sh
sudo launchctl bootout system/dev.sand.runner
while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

`bootout` sends SIGTERM, and sand stops its VMs before it exits. `bootout` can return before that, so the second line waits until launchd has unloaded the job. A SIGTERM sent with `launchctl kill` instead restarts sand, because under the job's `KeepAlive` launchd starts it again whatever its exit status. A restart makes any running job fail at once with the runner's shutdown message, so do it while the host is idle. A changed plist, wrapper or environment file needs a restart, because a reload keeps the arguments and environment sand started with. After a drain to a stop, the job is disabled, so serve again with the commands under [Drain to a stop](#drain-to-a-stop) instead.

If sand was killed hard, run the first two lines to stop the job, then run `sudo -u "$SAND_USER" -H sand destroy --config "$CONFIG"` to remove the VMs and runners it left behind, and start the job again with the last line. `sand destroy` keeps a VM whose runner is still running a job, and then exits 1. The job has to be stopped first. While it runs, it holds the record of on-demand runners and its warm VMs, so `sand destroy` leaves them alone and exits 1, as the README's [On-demand runners](../README.md#on-demand-runners) section describes.

## Reload

> [!WARNING]
> Before you send SIGHUP, run `pgrep -lf -u "$SAND_USER" 'sand run'` and check that the running sand was started with `--watch-config`. An older sand cannot reload, so SIGHUP stops it at once and the jobs it was running are lost. If the option is missing, restart while the host is idle instead.

To apply a new sand version or a rotated key without losing a job, send sand SIGHUP:

```sh
sudo launchctl kill SIGHUP system/dev.sand.runner
```

sand takes no new jobs, lets the running ones finish and restarts itself, as the README's [Reloading the config](../README.md#reloading-the-config) section describes. To change the config, edit the run user's config, `$CONFIG`, or the file that `SAND_CONFIG` names, as the run user, such as with `sudo -u "$SAND_USER" -H vi "$CONFIG"`. A sand started with `--watch-config` also applies a changed config without a signal, and restarts only when the change affects what it serves or a newer sand is installed.

## Drain to a stop

To take the host out of service, upgrade it or reboot it without failing a job, let sand drain to a stop.

> [!WARNING]
> Only a sand whose `sand run --help` names SIGUSR1 can drain to a stop. An older one ends at once on SIGUSR1 without cleaning up, as after a kill, and launchd starts it again. If the running sand is older, upgrade it first as under Upgrade.
>
> Check the sand that runs, because the installed one can be newer. Wait until `pgrep -u "$SAND_USER" -x sand` prints a process ID, since until then the wrapper still runs and SIGUSR1 would end it. The last `running config` line in `sand.log` ends with `-> <program>`, and `sudo -u "$SAND_USER" <program> run --help` has to name SIGUSR1.

Disable the job, so that a reboot during the drain does not start it, and send sand SIGUSR1:

```sh
sudo launchctl disable system/dev.sand.runner
sudo launchctl kill SIGUSR1 system/dev.sand.runner
```

sand takes no new jobs, lets the running ones finish and stops its VMs, as the README's [Draining to a stop](../README.md#draining-to-a-stop) section describes. Watch its log until a line starts with `drain to stop: done`, then stop the `tail` with Control-C:

```sh
sudo -u "$SAND_USER" tail -f "$SAND_HOME/Library/Logs/sand.log" | grep --line-buffered 'drain to stop'
```

sand then waits, serving nothing, because launchd would start it again if it exited. Take the job out:

```sh
sudo launchctl bootout system/dev.sand.runner
```

If the `done` line names VMs that still run, they may hold a job, so do not reboot before those jobs have ended. A reboot during the drain stops sand at once, because launchd stops its jobs at shutdown, and the jobs that were running fail.

To serve again, delete the request that sand kept, then enable the job and load it. The request goes first, because a sand that starts while it is there drains at once and serves nothing:

```sh
sudo -u "$SAND_USER" rm -f "$SAND_HOME/.local/state/sand/drain-to-stop"
sudo launchctl enable system/dev.sand.runner
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist
```

On a host that the bootstrap script set up, its `stop` and `start` phases do the same.

## Upgrade

To upgrade, run `brew upgrade sebdroid/tap/sand` as the user that owns Homebrew, or after the install by hand, the README's Install block with the other release. To roll back, install `sand@<version>`, with sand's tap trusted as the README's Install does, and link it as under Before you start. The README's Install pins nothing, so a plain `brew upgrade` of your own formulae also upgrades sand and Tart under a running sand. To prevent that, pin them as the script does, with `brew pin sebdroid/tap/sand openai/tools/tart openai/tools/softnet`, less `sebdroid/tap/sand` if you installed a `sand@<version>` formula instead. An upgrade on purpose then needs `brew unpin` with the same names first, and `brew pin` again after it. The script keeps Tart, Homebrew's Softnet and the `sand` formula pinned, though not a `sand@<version>`, so on a host it set up, run its install phase with `--upgrade`, or with another `--sand-version`, adding `--upgrade` when Homebrew refuses to install it next to a pinned Tart. The Softnet in `/usr/local/bin` stays at the release the script pins. Then reload, which lets running jobs finish on the old version, or restart while the host is idle if the warning under Reload applies.

On a host set up with an earlier version of this page or of the script, `/usr/local/bin/sand` can be a link into `/opt/homebrew`, which the wrapper starts before Homebrew's linked sand. First run `git checkout main && git pull` in your clone. On a host the script set up, its install phase, run again, then takes care of the link. Otherwise, install the wrapper from step 3 again, since an older one starts only that path, and make the formula that `readlink /usr/local/bin/sand` names the linked one, as under Before you start. Then run `sudo rm /usr/local/bin/sand` after the first two commands under [Stop and restart](#stop-and-restart), before the last.

A host that the script set up before it used Homebrew moves to it with three phases of a script that uses Homebrew: `stop`, which lets running jobs finish, `install`, with `--softnet` again if it had Softnet, and `start`. `install` refuses while the job is loaded, since a sand on the old plist would take up Homebrew's tart and its `softnet`, which has no setuid bit. If `stop` says the running sand is too old to drain, wait until no job runs, take the job out with `sudo launchctl bootout system/dev.sand.runner`, and go on with `install`. The script now refuses macOS older than 26 in every phase, so a host on macOS 15 moves to macOS 26 first, or keeps the script from the commit that set it up. `install` removes the Tart and sand that the script installed before.

## Uninstall

If `/usr/local/libexec/sand/sand-pf-load.sh` exists, the host has the metadata block of an EC2 Mac, so read the first point of the list below before you run this block.

```sh
sudo launchctl bootout system/dev.sand.runner
while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done
sudo rm /Library/LaunchDaemons/dev.sand.runner.plist
sudo rm -rf /usr/local/libexec/sand /usr/local/bin/sand
```

After the install with Homebrew, as the user that owns Homebrew, first run `brew unpin` with every sand, Tart or Softnet formula that `brew list --pinned` names, because `brew uninstall` refuses a pinned formula with an error line, removes nothing and still exits 0. Then run `brew uninstall` with every sand formula that `brew list --formula | grep '^sand'` lists, such as `sebdroid/tap/sand` and `sebdroid/tap/sand@<version>`, and then `brew uninstall openai/tools/tart openai/tools/softnet`. The run user's home keeps the config, the key, the logs, the login keychain that the wrapper made, sand's records and caches, and the VM images. To remove them with a run user of its own, run `sudo sysadminctl -deleteUser "$SAND_USER"` once the job is out. Never do that when the run user is the admin account you reach the host with, as when the script ran with that account as `--user`. There, delete sand's files from its home by hand, at the paths under [Files](#files), and keep the login keychain if the account uses it.

Some hosts need more:

- `/usr/local/libexec/sand/sand-pf-load.sh` is the loader of the metadata block. Run only the first three lines of the block above. Then remove the block as under [Removing the block by hand](ec2-mac.md#removing-the-block-by-hand) and run the last line, or keep the block and run `sudo rm -f /usr/local/libexec/sand/sand-launch.sh /usr/local/bin/sand` in place of the last line.
- To remove the taps too, run `brew untap sebdroid/tap openai/tools`, then `brew untrust sebdroid/tap` and `brew untrust openai/tools`, because a tap stays trusted after `brew untap`.
- If `sudo launchctl print-disabled system` lists `dev.sand.runner` as disabled, as after a drain to a stop, launchd loads no job of that label again, also after a restart, until you run `sudo launchctl enable system/dev.sand.runner`.
- `/var/db/sand-bootstrap` holds the bootstrap script's records, which a later run of the script reads. Remove them with `sudo rm -r /var/db/sand-bootstrap`.
- Softnet from [Installing Softnet](guest-host-isolation.md#installing-softnet) or the script's `--softnet`, and Tart on a host the script set up before it used Homebrew or from the README's install by hand, sit outside Homebrew. Remove them with `sudo rm -rf /Applications/tart.app /usr/local/bin/tart /usr/local/bin/softnet`.
- A shorter DHCP lease, if you set one, stays in place until you set it back with the second command under [A host that boots many VMs a day](sizing.md#a-host-that-boots-many-vms-a-day).

## Logs

```sh
sudo -u "$SAND_USER" tail -f "$SAND_HOME/Library/Logs/sand.log"
sudo -u "$SAND_USER" tail -f "$SAND_HOME/Library/Logs/sand-launchd.log"
sudo launchctl print system/dev.sand.runner
```

Both files sit in the run user's `~/Library`, which only that user can open, so the commands read them as that user. `sand-launchd.log` holds the wrapper's messages and failures at startup. Neither file is rotated.

## If the launchd job does not work

A launchd daemon should never need this, so treat it as a last resort. If sand cannot reach its VMs, allow local network access to the private address ranges (macOS 15.5 or later), as [Tart's FAQ](https://github.com/openai/tart/blob/main/docs/faq.md#avoiding-the-local-network-permission-pop-up) shows, and restart the Mac:

```sh
sudo defaults write com.apple.network.local-network AllowedEthernetLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
sudo defaults write com.apple.network.local-network AllowedWiFiLocalNetworkAddresses -array "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
```

If VMs will not start from the launchd job, remove it with the first three commands under Uninstall, and run sand as a launch agent in the run user's login session instead, as [signed-in-mac.md](signed-in-mac.md) describes. The agent starts when that user signs in, so turn on automatic login for them if the Mac has to start sand by itself. If sand then cannot reach a VM, see [The local network question](signed-in-mac.md#the-local-network-question) for what to look for.

## Replacing a self-hosted runner

The service of GitHub's own runner application is a launch agent of the account that installed it, so a Mac that runs one often signs that account in automatically. Take the runner out before step 1:

1. In a Terminal of that account's own session, which automatic login has open, go to the runner's folder, such as `~/actions-runner`, and run `./svc.sh stop` and then `./svc.sh uninstall`. `svc.sh` refuses `sudo`, and from SSH it may not reach an agent that runs in the session on the screen.
2. In **Settings** > **Actions** > **Runners** of the repository or organization that the runner was added to, open the runner and choose **Remove**, then run the removal command it shows in the same folder, or choose **Force remove this runner**.
3. Turn automatic login off in System Settings > Users & Groups, and restart.
4. Delete the runner's folder, or the whole account with `sudo sysadminctl -deleteUser <account>` if nothing else needs it. Do not make it the run user, as step 1 says.

## When nobody signs in

Every step above works over SSH, because the launchd job needs no login session, unlike the launch agent. On a Mac that nobody signs in to, three things matter more:

- Keep the key in a file, or in a store that the run user reaches without a login session, such as AWS through the instance role or through credentials in the env file. The Keychain route has not been tried under the launchd job, as the key store page says.
- Keep the Mac from sleeping, as the README's [Caveats](../README.md#caveats) describe, because nobody is there to wake it.
- Leave the run user signed out, as step 1 says, so that the wrapper keeps the keychain it can unlock.

### A Mac that nobody sits at

- `sudo pmset -a sleep 0 autorestart 1` keeps the Mac awake and starts it again when power comes back. `pmset -g` shows both settings.
- With FileVault on, which `fdesetup status` shows, a Mac that restarts waits for someone to unlock its disk before macOS, and so sand, starts. On Apple silicon with macOS 26 or later, you can unlock it over SSH when Remote Login is on. For a planned restart, `sudo fdesetup authrestart` skips the unlock once.
- Turn on Remote Login in System Settings > General > Sharing, allowed for your admin account only. Jobs can reach it unless the runners use Softnet, as [Hardening a sand host](guest-host-isolation.md) explains.
- On a Mac that your organization manages, `profiles status -type enrollment` shows its enrollment in device management. Its profiles can set FileVault, sleep and sign-in settings, so agree these steps with its administrators first.

### First boot on an EC2 Mac

An EC2 Mac is a Mac that nobody signs in to, and its first boot can run this page's steps from user data. `docs/ec2-mac/user-data.sh` downloads the host files at a commit you pin, checks them and runs `docs/ec2-mac/sand-host-bootstrap.sh --phase all` as root, with `ec2-user` as the run user. [ec2-mac.md](ec2-mac.md) is the reference for each of these steps:

1. [Write the config](ec2-mac.md#1-write-the-config) on your own machine.
2. [Store the config and the key](ec2-mac.md#2-store-the-config-and-the-key) in Parameter Store or Secrets Manager, and never in user data.
3. [Create the instance role](ec2-mac.md#3-create-the-instance-role) that reads them.
4. [Fill in user data](ec2-mac.md#4-fill-in-user-data) with the commit of the host files, your region, store and options, and `SAND_VERSION` for one exact release.
5. [Launch the instance](ec2-mac.md#5-launch-the-instance) on a Dedicated Host, and read `/var/log/sand-bootstrap.log` until it ends with `verify done`.

Both scripts only automate sections of these pages, so you can take some of their steps by hand and leave the rest, for example only the launchd job and the key fetch. This table names each step of the two scripts and the section that does it by hand:

| Script step | What it does | By hand |
| --- | --- | --- |
| `user-data.sh`: its settings | Stops with one line that names a missing or wrong setting, before it downloads anything | Script only. Step 4 above lists the settings |
| `user-data.sh`: `umask 077` and its log | Makes its files readable only by root, and writes every line to `/var/log/sand-bootstrap.log` | Script only |
| `user-data.sh`: the download | Downloads `SHA256SUMS` at `FILES_REF`, checks it against `FILES_SHA256`, then downloads and checks every file it lists | [Running the phases by hand](ec2-mac.md#running-the-phases-by-hand) |
| `user-data.sh`: `--phase all` | Runs the phases below with the settings as options, all but `stop` | Running the phases by hand |
| `prepare` | Checks that it runs as root on Apple silicon, and that the run user and its home exist | [Step 1](#1-create-the-run-user) |
| `require_macos` | Refuses macOS older than 26 before it changes anything, because Tart's formula needs Softnet's | `sw_vers -productVersion`. An older Mac takes the README's [Install](../README.md#install) by hand |
| `require_brew` | For `install` and `all`, refuses unless `/opt/homebrew/bin/brew` exists and a user other than root owns `/opt/homebrew`, which then runs every `brew` command | `stat -f %Su /opt/homebrew` names the user that owns Homebrew |
| `require_root_only_dir` | Refuses to install under a folder that anyone but root can write | [Who can read the config and key](guest-host-isolation.md#who-can-read-the-config-and-key) |
| `remove_stale_work_dirs`, `record_jobs_loaded_elsewhere`, `refuse_unasked_restart` | Keeps its own records in `/var/db/sand-bootstrap`, and with `--phase all` stops before installing when `start` would have to restart a running sand | Script only |
| `install`: `check_install_options` | Checks the format of `--tap` and `--sand-version`, and refuses to leave out `--block-imds` once the metadata block's job is installed, or `--softnet` once `/usr/local/bin/softnet` is installed. It also refuses a `/usr/local/bin/tart` other than its own from before Homebrew, which the job's `PATH` would find before Homebrew's, and refuses while the job is loaded on a host that still has that Tart. It refuses a `/usr/local/bin/sand` that `retire_sand_link` does not handle, which the wrapper would start before Homebrew's | Script only |
| `install`: `check_disk` | On a Mac without Tart, refuses to install with less than 50 GB free | `df -g /System/Volumes/Data`, whose `Available` column shows the free space in GB |
| `install`: `install_with_brew` | As the user that owns Homebrew, taps and trusts `openai/tools` and sand's tap, and installs the `sand` formula, or `sand@<version>` with `--sand-version`, which brings Tart and Homebrew's Softnet. It unlinks another sand formula from Homebrew's `bin` before the install and links the chosen one after it, or links the other again when the run stops in between. It installs only what is missing, upgrades only with `--upgrade`, and pins Tart, Homebrew's Softnet and the newest `sand`, also when a failed upgrade ends the run. A Homebrew error that leaves everything installed, Tart's signature valid and, after an upgrade, nothing outdated does not stop it | The README's Install, with Homebrew |
| `install`: `require_run_user_can_run` | Stops unless the run user can run Homebrew's sand and Tart | `sudo -u "$SAND_USER" /opt/homebrew/bin/tart --help` |
| `install`, `start`: `remove_tart_wrapper` | Removes the `/usr/local/bin/tart` that the script installed before it used Homebrew, which the job's `PATH` would find before Homebrew's. `install` runs it before it installs the plist, and `start` just before it loads the job | [Uninstall](#uninstall) |
| `install`: `install_softnet` | With `--softnet`, installs Softnet 0.26.0 from its release, checked against its SHA-256, in `/usr/local/bin`, owned by root with the setuid bit | [Installing Softnet](guest-host-isolation.md#installing-softnet) |
| `install`: `set_dhcp_lease` | Shortens the DHCP lease to 10 minutes, which a Mac that boots more than about 253 VMs a day needs | [A host that boots many VMs a day](sizing.md#a-host-that-boots-many-vms-a-day) |
| `install`: `install_runner_job` | Installs the wrapper and the launchd job's plist | [Step 3](#3-install-the-wrapper) and [step 4](#4-install-and-start-the-launchd-job) |
| `install`: `retire_sand_link`, `start`: `remove_sand_link` | `install` removes a `/usr/local/bin/sand` that leads into `/opt/homebrew` or `/usr/local/libexec/sand`, as an earlier script or page made it. While the job is loaded, it points that link at `/opt/homebrew/bin/sand` in one rename instead, and `start` removes it just before it loads the job | [Upgrade](#upgrade) |
| `install`: `install_pf_rules` | Installs the metadata block's rules, loader and job, with `--block-imds` | [Installing the block by hand](ec2-mac.md#installing-the-block-by-hand) |
| `retire_old_install` | At the end of `install`, `start` and `verify`, removes the tag folders in `/usr/local/libexec/sand`, Tart in `/Applications` and `/usr/local/bin/tart` that the script installed before it used Homebrew, once no sand runs from them | [Uninstall](#uninstall) |
| `configure`: `read_store`, `find_aws_cli`, `fetch_parameter`, `fetch_secret` | Reads the config and key from the store with the AWS CLI, or stops when the file it would leave in place is missing | [If the config and key are in Parameter Store or Secrets Manager](#if-the-config-and-key-are-in-parameter-store-or-secrets-manager) |
| `configure`: `fill_runner_prefix` | Replaces `@RUNNER_PREFIX@` in the config | The `sed` line in that block |
| `configure`: `check_key_route` | Stops when the config names its key in another way than `--key-route` says | Check that the config names the key with `privateKeyPath` when step 2 installs a key file, and with `privateKeyCommand` when it does not |
| `configure`: `place_file` | Writes the config with mode 600, to `~/.config/sand/config.yml` or to the `~/sand.yml` of a host set up before, and the key with mode 400 as the run user, in folders it makes | [Step 2](#2-put-the-config-and-key-in-the-run-users-home) |
| `configure`: `sand validate` | Checks the config as the run user, and leaves the images to sand's first start | Step 2 |
| `start`: `sand-pf-load.sh` and the metadata block's job | Puts the rules in force and loads their job before the runner job | Installing the block by hand |
| `start`: the runner job, `reload_runner`, `unload_job` | Loads the job, or applies changed files with a SIGHUP for `--reload` or a restart for `--restart` | Step 4, [Reload](#reload) and [Stop and restart](#stop-and-restart) |
| `start`: `runner_drain_state`, `runner_has_no_sand`, `refuse_vms_after_drain` | After a drain to a stop, refuses while sand still drains or while VMs from the drain still run, then deletes the request and enables the job before it loads it | The commands that serve again under Drain to a stop |
| `start`: `imds_block_required` | Refuses to start a job that needs the metadata block when the block is not installed | Script only |
| `verify`: `sand doctor --config` | Checks Tart, the config and the key as the run user | Step 4 |
| `verify`: `pf_enabled` | Checks that pf is on and the two rules are loaded | The check under [Blocking guests from the metadata address](ec2-mac.md#blocking-guests-from-the-metadata-address), and `sudo pfctl -s info`, which shows `Status: Enabled` |
| `verify`: `pf_marker_fresh` | Checks that the marker is owned by root, at most 180 seconds old and from this boot | `stat -f '%Su %m' /private/var/db/sand/guest-imds-blocked` names `root` and a time within 180 seconds of `date +%s`, and the file holds what `sysctl -n kern.bootsessionuuid` prints |
| `verify`: the job's state and `sand_rejected` | Checks that the job runs and that sand took the current config | [Logs](#logs) |
| `verify`: `wait_for_ssh`, `wait_for_polls`, `pull_in_progress` | Waits for a VM that accepts SSH since sand last replaced its VMs (a config taken without a reload replaces none), or with no warm runner, for polls without a failure, and stops when a pull failed and sand has not pulled that image since. While it waits, the time sand spends pulling an image does not count against `--verify-timeout` | The `sand.log` lines named at the end of step 4 and in step 3 |
| `verify`: the ready marker | Writes `/var/db/sand-bootstrap/ready` once everything above has passed | Script only |
| `stop`: `stop_unloaded` | With the job not loaded, or loaded with no process and no request, which it takes out first, disables it and fails when a VM still runs | `sudo launchctl disable system/dev.sand.runner`, and `sudo launchctl bootout system/dev.sand.runner` if it is loaded, then `sudo -u "$SAND_USER" -H tart list`, where no VM should be running |
| `stop`: `sand_pid`, `require_drain_stop` | Refuses while the wrapper still runs, which SIGUSR1 would end, and refuses a sand whose `sand run --help` does not name SIGUSR1 | The warning under Drain to a stop |
| `stop`: `send_drain_request`, `finish` | Disables the job, then sends sand SIGUSR1, and its exit trap enables the job again when the script stops between the two | The first block under Drain to a stop, and `sudo launchctl enable system/dev.sand.runner` if you stop between its two lines |
| `stop`: `drain_state`, `last_reload_line`, `started_without_drain` | Waits for `drain to stop: done` in `sand.log`, and sends SIGUSR1 again to a sand that started before it took the request | The `tail` line under Drain to a stop |
| `stop`: `reload_job_for_drain` | Loads the job again when sand ended during its drain and launchd has not started it again, so that a new sand takes up the VMs and finishes the drain | The `enable` and `bootstrap` lines under Drain to a stop, without deleting the request, then `sudo launchctl disable system/dev.sand.runner` |
| `stop`: `unload_job`, `running_vms` | Takes the job out once sand is done, and fails when a VM still runs | The `bootout` line under Drain to a stop, then `tart list` as above |

## References

| What it shows | Source |
| --- | --- |
| A launchd daemon, such as this job, is exempt from local network privacy, so it reaches its VMs without an approval prompt | [Apple TN3179, Understanding local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) |
| `pmset` sets `sleep 0` for never and `autorestart 1` for a restart on power loss | `man pmset` on macOS |
| With FileVault on, a user's credentials are needed while the Mac starts up, and on Apple silicon with macOS 26 or later the disk can be unlocked over SSH when Remote Login is on | [Apple, Intro to FileVault](https://support.apple.com/guide/deployment/intro-to-filevault-dep82064ec40/web) |
| `fdesetup authrestart` restarts a Mac with FileVault on without the unlock at startup | `man fdesetup` on macOS |
| Remote Login is turned on in Sharing settings, for all users or only the ones you name | [Apple, Allow a remote computer to access your Mac](https://support.apple.com/guide/mac-help/allow-a-remote-computer-to-access-your-mac-mchlp1066/mac) |
| `profiles status -type enrollment` shows a Mac's enrollment in device management | `man profiles` on macOS |
| `brew link` links a formula's files into Homebrew's prefix and `brew unlink` removes them. `brew link` of a formula named after a version unlinks the other versions first, and otherwise refuses a file that another formula has linked | [Homebrew, Manpage](https://docs.brew.sh/Manpage), [Homebrew/brew, `cmd/link.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/cmd/link.rb), [`unlink.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/unlink.rb) and [`keg.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/keg.rb) |
| Homebrew's prefix is `/opt/homebrew` on Apple silicon, and a formula named after a version can be keg-only, which Homebrew leaves unlinked while another version of it is linked | [Homebrew, Installation](https://docs.brew.sh/Installation), [Versions](https://docs.brew.sh/Versions) and [Manpage](https://docs.brew.sh/Manpage) |
| `rm -f` neither reports a missing file nor changes the exit status for it | `man rm` on macOS |
| A command given to `ssh` runs instead of a login shell, so zsh does not read `/etc/zprofile`, where `path_helper` adds `/etc/paths` with `/usr/local/bin` to `PATH`, and Homebrew adds its `bin` from your shell's config file | `man ssh`, `man zsh`, `man path_helper` and `/etc/zprofile` on macOS, and [Homebrew, Installation](https://docs.brew.sh/Installation) |
| `sysadminctl -addUser` takes the password after `-password`, and `-` in its place asks for it at a prompt | The usage text of `sysadminctl` on macOS |
| Automatic login is unavailable while FileVault is on, and manual login is then required | [Apple, How to log in automatically to a Mac user account](https://support.apple.com/en-us/102316) |
| `brew list --versions` shows a formula's installed version, and `--pinned` lists pinned packages | [Homebrew, Manpage](https://docs.brew.sh/Manpage) |
| `brew upgrade` with no names upgrades every outdated package that is not pinned, and a pinned one moves only after `brew unpin` | [Homebrew, Manpage](https://docs.brew.sh/Manpage) and [FAQ](https://docs.brew.sh/FAQ) |
| `brew uninstall` of a pinned formula prints that it must be unpinned, removes nothing and leaves the exit status at 0 | [Homebrew/brew, `uninstall.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/uninstall.rb) |
| `brew untrust` stops trusting a tap, and `brew untap` removes the tap without touching its trust | [Homebrew, Tap Trust](https://docs.brew.sh/Tap-Trust) and [Homebrew/brew, `cmd/untap.rb`](https://github.com/Homebrew/brew/blob/main/Library/Homebrew/cmd/untap.rb) |
| A disabled launchd service cannot be loaded in its domain until it is enabled again, also after a restart | `man launchctl` on macOS |
| The runner application's service on macOS is stopped with `./svc.sh stop` and removed with `./svc.sh uninstall` | [GitHub, Configuring the self-hosted runner application as a service](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/configure-the-application) |
| On macOS, `svc.sh` refuses `sudo` and loads the service as a launch agent of the user that runs it | [`actions/runner`, `darwin.svc.sh.template`](https://github.com/actions/runner/blob/main/src/Misc/layoutbin/darwin.svc.sh.template) |
| A runner is removed from the settings page of the repository or organization it was added to, with the command it shows or by force | [GitHub, Removing self-hosted runners](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/remove-runners) |
| An organization's runner groups are created under its **Settings** > **Actions** > **Runner groups**, each with the repositories that may use it | [GitHub, Managing access to self-hosted runners using groups](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) |
| A `workflow_dispatch` workflow has a **Run workflow** button only once its file is on the default branch | [GitHub, Manually running a workflow](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow) |
