# Loading the GitHub App key from a key store

If the App's private key lives in a secrets manager or the macOS Keychain rather than in a file, set `privateKeyCommand` instead of `privateKeyPath`. Its value is a list with the program first and then each argument exactly as written. sand runs it without a shell and reads the key from what it prints. Both a `runners` entry's `provisioner.config` and a `github` entry take it, and each of them sets one of the two settings, not both. [fixtures/sample_key_command_config.yml](../fixtures/sample_key_command_config.yml) has a complete example.

## How sand runs the command

The command runs once when `sand run` starts, before any VM boots, however many entries name it. A [reload](../README.md#reloading-the-config) runs it again: when sand checks the new config, in the last check before the restart, and when the restarted sand starts. If it fails during a reload, sand keeps serving with the key it has and tries again every minute. If it fails only when the restarted sand starts, sand exits 78 as any start does that cannot load a key. The runners were stopped before the restart, so no running job is lost, and the launchd job of the [EC2 host](ec2-mac.md) or of a [headless Mac](headless-mac.md#5-the-launchd-job) starts sand again, at most once every 30 seconds, until the key loads. Between reloads it runs again only when GitHub rejects the App token, which is what happens once the key has been deleted on GitHub, and then at most once every five minutes. When sand serves on-demand runners or finds runners that an earlier run recorded, it also loads the keys of the config's other Apps, so that it can remove such runners, and it only logs a key that it cannot load. `sand destroy` does the same.

It gets sand's own environment, an empty standard input, the home directory as its working directory and 60 seconds to finish. When it ends, sand also stops anything it left running in its process group. The output can be a PEM key, or the same PEM written as one hex or base64 string.

sand never logs the output or what the command writes to standard error, so when it fails, run the command by hand as the user sand runs as. `sand doctor` loads the key the same way `sand run` does, so it is the quickest way to try a command; `sand validate` never runs it.

If you need a pipeline, name the shell yourself, for example `[/bin/zsh, -c, "set -o pipefail; ..."]`. Since anyone who can edit the config can now run a command as sand's user, `sand validate` warns when other users can change the config file.

## AWS

With [Parameter Store](https://docs.aws.amazon.com/cli/latest/reference/ssm/get-parameter.html), the role needs `ssm:GetParameter` on the parameter, which the role in [ec2-mac.md](ec2-mac.md) already has:

```
privateKeyCommand: [/usr/local/bin/aws, ssm, get-parameter, --region, <region>, --name, /sand/prod/github-app-private-key, --with-decryption, --query, Parameter.Value, --output, text]
```

With [Secrets Manager](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/get-secret-value.html), the role needs `secretsmanager:GetSecretValue` on the secret:

```
privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, <region>, --secret-id, <secret-id>, --query, SecretString, --output, text]
```

The AWS CLI is part of the Amazon macOS AMIs and gets the role's credentials from instance metadata. Check its path with `command -v aws`.

On an EC2 Mac set up with the bootstrap script, `--key-route command` sets the host up without a key file, as [Loading the key without a file](ec2-mac.md#loading-the-key-without-a-file) describes.

## macOS Keychain

Store the key once as the user sand runs as, using Apple's `security` tool. `printf` is a shell builtin and `security -i` reads its command from standard input, so the key never appears in a process's arguments:

```
printf 'add-generic-password -U -s sand-github-app -a sand -X %s\n' "$(xxd -p github-app.pem | tr -d '\n')" | security -i
rm github-app.pem
```

```
privateKeyCommand: [/usr/bin/security, find-generic-password, -s, sand-github-app, -a, sand, -w]
```

`security -i` reads lines of up to about 4 KiB, which is enough for the 2048-bit keys GitHub generates but not for a larger key. `security` prints the stored key as hex, and sand decodes it. Because `/usr/bin/security` created the item, it can read it back without asking, and upgrading sand does not change that.

The keychain has to be unlocked whenever sand loads the key. If it is locked while someone is logged in to the Mac, `security` puts a password dialog on that screen and waits until sand stops it after 60 seconds. So keep the key in a keychain that is unlocked for sand.

On a host set up with [headless-mac.md](headless-mac.md), that is the run user's login keychain: start the job once so the wrapper creates it, then store the key as the run user. The wrapper unlocks only that keychain, and it does so with an empty password, so there the Keychain protects the key about as well as a file with mode 400 does. What you gain is that the key is not a plain file.

On a Mac set up with [signed-in-mac.md](signed-in-mac.md), sand runs only while you are signed in, and macOS unlocks your login keychain when you sign in ([Keychain Access User Guide](https://support.apple.com/guide/keychain-access/aside/glos72713c11/mac)), so store the key there as yourself.

## 1Password

With [1Password](https://www.1password.dev/cli/reference/commands/read/), put a service account token in `OP_SERVICE_ACCOUNT_TOKEN`:

```
privateKeyCommand: [/opt/homebrew/bin/op, read, "op://Infra/GitHub App/private key"]
```

## Under launchd

When sand runs as the daemon from [headless-mac.md](headless-mac.md), the command gets the daemon's environment: the `HOME` and `PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin` that the plist sets, plus whatever `~/.config/sand/env` adds. That file is the place for the store's credentials, such as `OP_SERVICE_ACCOUNT_TOKEN` for 1Password, `VAULT_ADDR` and `VAULT_TOKEN` for Vault, or `AWS_REGION`.

Homebrew's `/opt/homebrew/bin` is not on that `PATH`, so give the program as an absolute path, which you can find with `sudo -u "$SAND_USER" -i command -v op`.

To try a command, run `sand doctor` with the daemon's environment, so the result matches what the daemon will see:

```
cd "$SAND_HOME" && sudo -u "$SAND_USER" env -i HOME="$SAND_HOME" PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
  zsh -c 'set -a; if [[ -e ~/.config/sand/env ]]; then source ~/.config/sand/env; fi; sand doctor --config ~/sand.yml'
```
