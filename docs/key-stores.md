# Loading the GitHub App key from a key store

To load the App's private key from a secrets manager or the macOS Keychain rather than from a file, set `privateKeyCommand` in place of `privateKeyPath`. Its value is a list with the program first and then each argument exactly as written. sand runs it without a shell and reads the key from what it prints. A `runners` entry's `provisioner.config` and a `github` entry both take it, and each sets one of the two settings, not both. [fixtures/sample_key_command_config.yml](../fixtures/sample_key_command_config.yml) has a complete example.

## How sand runs the command

sand runs the command when `sand run` starts, before any VM boots, and again at each [reload](../README.md#reloading-the-config), which is how it picks up a rotated key. If the command fails at a reload, sand keeps serving with the key it has and tries again every minute. Between reloads, it runs the command only when GitHub rejects the App's token, at most once every five minutes.

The command gets sand's environment, an empty standard input and 60 seconds to finish, and it runs in the home folder. When it ends, sand also stops anything it left running. It may print the PEM key, or the same key as one hex or base64 string.

sand never logs what the command prints, so when it fails, run it by hand as the user sand runs as. `sand doctor` loads the key the same way `sand run` does, so it is the quickest way to try a command. `sand validate` never runs it.

For a pipeline, name the shell yourself, for example `[/bin/zsh, -c, "set -o pipefail; ..."]`. Anyone who can edit the config can now run a command as sand's user, so `sand validate` warns when other users can change the config file.

## AWS

With Parameter Store, the instance role needs `ssm:GetParameter` on the parameter, which the role in the EC2 guide already has:

```yaml
privateKeyCommand: [/usr/local/bin/aws, ssm, get-parameter, --region, <region>, --name, /sand/prod/github-app-private-key, --with-decryption, --query, Parameter.Value, --output, text]
```

With Secrets Manager, the role needs `secretsmanager:GetSecretValue` on the secret:

```yaml
privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, <region>, --secret-id, <secret-id>, --query, SecretString, --output, text]
```

The AWS CLI comes with Amazon's macOS AMIs, and `command -v aws` shows its path. On an EC2 Mac, the bootstrap script can set the host up without a key file, as [Loading the key without a file](ec2-mac.md#loading-the-key-without-a-file) describes.

## macOS Keychain

Store the key once, as the user sand runs as. `printf` is built into the shell and `security -i` reads its command from standard input, so the key never appears in a process's arguments:

```sh
printf 'add-generic-password -U -s sand-github-app -a sand -X %s\n' "$(xxd -p github-app.pem | tr -d '\n')" | security -i
```

Check that the key reads back, and only then delete the file:

```sh
security find-generic-password -s sand-github-app -a sand -w >/dev/null && rm github-app.pem
```

Then point the config at it:

```yaml
privateKeyCommand: [/usr/bin/security, find-generic-password, -s, sand-github-app, -a, sand, -w]
```

`security -i` reads lines of up to about 4 KiB, which is enough for the 2048-bit keys GitHub generates but not for a larger key. `security` prints the stored key as hex, and sand decodes it.

> [!NOTE]
> The keychain must be unlocked whenever sand loads the key. If it is locked while someone is signed in to the Mac, `security` puts a password dialog on that screen, and the command fails when sand stops it after 60 seconds.

On a host set up with [headless-mac.md](headless-mac.md), use the run user's login keychain: start the job once so that the wrapper creates it, then store the key as the run user. The wrapper unlocks that keychain with an empty password, so there it protects the key about as well as a file with mode 400 does, and only keeps it out of a plain file.

On a Mac set up with [signed-in-mac.md](signed-in-mac.md), sand runs only while you are signed in, when your login keychain is unlocked, so store the key there as yourself.

## 1Password

With the [1Password CLI](https://www.1password.dev/cli/reference/commands/read/), put a service account token in `OP_SERVICE_ACCOUNT_TOKEN` in sand's environment:

```yaml
privateKeyCommand: [/opt/homebrew/bin/op, read, "op://Infra/GitHub App/private key"]
```

## Under launchd

When sand runs as the launchd job of the headless guide, the command gets the job's environment: the `HOME` and `PATH` that the plist sets, plus whatever `~/.config/sand/env` adds. That file is the place for the store's credentials, such as `OP_SERVICE_ACCOUNT_TOKEN` for 1Password, `VAULT_ADDR` and `VAULT_TOKEN` for Vault, or `AWS_REGION`.

Give the program by its absolute path, so that the command does not depend on the `PATH` it gets. `sudo -u "$SAND_USER" -i command -v op` shows where it is.

To try a command, run `sand doctor` with the job's environment, so that the result matches what the job will see. `SAND_USER` and `SAND_HOME` are set as in the headless guide:

```sh
cd "$SAND_HOME" && sudo -u "$SAND_USER" env -i HOME="$SAND_HOME" PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
  zsh -c 'set -a; if [[ -e ~/.config/sand/env ]]; then source ~/.config/sand/env; fi; sand doctor --config ~/sand.yml'
```
