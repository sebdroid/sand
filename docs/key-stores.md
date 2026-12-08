# Storing the key in a key store

To load the App's private key from a secrets manager or the macOS Keychain rather than from a file, set `privateKeyCommand` in place of `privateKeyPath`, whichever way you run sand. Its value is a list with the program first and then each argument exactly as written. sand runs it without a shell and reads the key from what it prints. A `github` entry sets one of the two settings, not both. [fixtures/sample_runner_types_key_command_config.yml](../fixtures/sample_runner_types_key_command_config.yml) has a complete example.

## How sand runs the command

sand runs the command when `sand run` starts, before any VM boots, and again each time it checks a changed config file or a SIGHUP [reload](../README.md#reloading-the-config), which is how it picks up a rotated key. A changed file that serves the same takes the new key without a restart. If the command fails then, sand keeps serving with the key it has and tries again every minute. Otherwise, it runs the command only when GitHub rejects the App's token, at most once every five minutes.

The command gets sand's environment, an empty standard input and 60 seconds to finish, and it runs in the home folder. When it ends, sand also stops anything it left running. It may print the PEM key, or the same key as one hex or base64 string.

sand never logs what the command prints, so when it fails, run it by hand as the user sand runs as. `sand doctor` loads the key the same way `sand run` does, so it is the quickest way to try a command. `sand validate` never runs it.

For a pipeline, name the shell yourself, for example `[/bin/zsh, -c, "set -o pipefail; ..."]`. Anyone who can edit the config can now run a command as sand's user, so `sand validate` warns when other users can change the config file.

## Which store suits which way of running

The command runs as the user sand runs as, with sand's environment, so a store suits a way of running sand only when that user can reach it there. The table says what each store needs. It does not say which pairs testing covered, and the cells marked Not tried are pairs nobody has tried. A keychain synced through iCloud and a key file in an iCloud Drive folder have not been tried either, so this page gives no steps for them.

| Store | You install | What it needs in Terminal and under the launch agent | What it needs under the launchd job |
| --- | --- | --- | --- |
| A key file, with `privateKeyPath` | Nothing | Nothing more | Nothing more |
| AWS Secrets Manager or Parameter Store | The AWS CLI | Credentials that the AWS CLI finds for you | The instance role of an EC2 instance, or credentials in the env file |
| The macOS Keychain | Nothing | Your login keychain, which is unlocked while you are signed in, and the agent runs only then | Not tried |
| 1Password | The 1Password CLI | The token in your shell, in Terminal. Not tried with the agent | The token in the env file |

Before you rely on a store, load the key with `sand doctor` as the user sand runs as, as the [Under launchd](#under-launchd) section shows for the launchd job. The Keychain command runs `/usr/bin/security`, as GitHub's CLI does, so the stored key trusts that program, and an upgrade of sand never changes which program the keychain trusts. Tools that run as a daemon before anyone signs in, such as GitHub's own runner, keep their secrets in files that only their user can read, which is what the key file with mode 400 is.

The commands below that store the key read it from `KEY`, so set that to the key file's path, such as `~/.config/sand/github-app.pem` after the README's Quick start.

## Using AWS Secrets Manager

Install the AWS CLI as [Installing or updating the AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) describes, which links it as `/usr/local/bin/aws`. Amazon's macOS AMIs already have it. Store the key as plain text with `--secret-string`, because the command reads the secret's string:

```sh
aws secretsmanager create-secret --name sand/prod/github-app-private-key --secret-string "file://$KEY"
```

Then set this line in place of `privateKeyPath`, with your region and the secret's name or ARN:

```yaml
privateKeyCommand: [/usr/local/bin/aws, secretsmanager, get-secret-value, --region, us-east-1, --secret-id, sand/prod/github-app-private-key, --query, SecretString, --output, text]
```

Give `aws` by the path that `command -v aws` prints as the user sand runs as, which can be `/opt/homebrew/bin/aws` instead, so that the command does not depend on `PATH`. Keep `--region` in the command, because neither the launchd job nor the setup script's `verify` phase sets a region. The command needs `secretsmanager:GetSecretValue` on the secret. On an EC2 instance the instance role gives it, as [step 3 of unattended-install.md](unattended-install.md#3-create-the-instance-role) shows with the `-??????` that Secrets Manager adds to each name. Elsewhere, put the credentials in the launchd job's env file, as Under launchd describes, or let the AWS CLI find yours in Terminal and under the launch agent.

## Using Parameter Store

Store the key as a `SecureString`, and give the command `ssm:GetParameter` on the parameter, which the instance role from step 3 of unattended-install.md has:

```sh
aws ssm put-parameter --name /sand/prod/github-app-private-key --type SecureString --value "file://$KEY"
```

```yaml
privateKeyCommand: [/usr/local/bin/aws, ssm, get-parameter, --region, us-east-1, --name, /sand/prod/github-app-private-key, --with-decryption, --query, Parameter.Value, --output, text]
```

The notes on the path of `aws` and on `--region` under Secrets Manager apply here too. On a Mac set up by the unattended install, the [Loading the key without a file](unattended-install.md#loading-the-key-without-a-file) section of its page says how the setup leaves the key file out.

## Using the macOS Keychain

Store the key once, as the user sand runs as. `printf` is built into the shell and `security -i` reads its command from standard input, so the key never appears in a process's arguments:

```sh
printf 'add-generic-password -U -s sand-github-app -a sand -X %s\n' "$(xxd -p "$KEY" | tr -d '\n')" | security -i
```

Check that the key reads back, and only then delete the file:

```sh
security find-generic-password -s sand-github-app -a sand -w >/dev/null && rm -f "$KEY"
```

Then point the config at it:

```yaml
privateKeyCommand: [/usr/bin/security, find-generic-password, -s, sand-github-app, -a, sand, -w]
```

`security -i` reads lines of up to about 4 KiB, which is enough for the 2048-bit keys GitHub generates but not for a larger key. `security` prints the stored key as hex, and sand decodes it.

> [!NOTE]
> The keychain must be unlocked whenever sand loads the key. If it is locked while someone is signed in to the Mac, `security` puts a password dialog on that screen, and the command fails when sand stops it after 60 seconds.

This route suits sand in Terminal and under the launch agent of [signed-in-mac.md](signed-in-mac.md), which run only while you are signed in and your login keychain is unlocked, so store the key there as yourself. Under the launchd job of [headless-mac.md](headless-mac.md), the command probably needs the keychain file's path as its last argument, because a daemon searches only the System keychain, and this has not been tried.

## Using 1Password

With the [1Password CLI](https://www.1password.dev/cli/reference/commands/read/), put a service account token in `OP_SERVICE_ACCOUNT_TOKEN` in sand's environment:

```yaml
privateKeyCommand: [/opt/homebrew/bin/op, read, "op://Infra/GitHub App/private key"]
```

## Under launchd

When sand runs as the launchd job of the headless guide, the command gets the job's environment: the `HOME` and `PATH` that the plist sets, plus whatever `~/.config/sand/env` adds. That file is the place for the store's credentials, such as `OP_SERVICE_ACCOUNT_TOKEN` for 1Password, `VAULT_ADDR` and `VAULT_TOKEN` for Vault, or `AWS_REGION`.

Give the program by its absolute path, so that the command does not depend on the `PATH` it gets. `sudo -u "$SAND_USER" -i command -v op` shows where it is.

To try a command, run `sand doctor` with the job's environment and config, so that the result matches what the job will see. `SAND_USER`, `SAND_HOME` and `CONFIG` are set as in the headless guide:

```sh
cd "$SAND_HOME" && sudo -u "$SAND_USER" env -i HOME="$SAND_HOME" PATH=/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin \
  zsh -c 'set -a; if [[ -e ~/.config/sand/env ]]; then source ~/.config/sand/env; fi; sand doctor --config "${SAND_CONFIG:-$1}"' _ "$CONFIG"
```

## References

| What it shows | Source |
| --- | --- |
| A daemon's keychain search list holds only the System keychain | [Apple TN3137, On Mac keychain APIs and implementations](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains) |
