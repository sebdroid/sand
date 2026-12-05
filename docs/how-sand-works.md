# How sand works

This page covers behaviour that the [README](../README.md) leaves out because few setups need it.

## Finding the config

Without `--config`, every command uses `./sand.yml` when that file exists, and otherwise `config.yml` in sand's config folder. That folder is `$XDG_CONFIG_HOME/sand` when `XDG_CONFIG_HOME` is set to an absolute path, and `$HOME/.config/sand` otherwise. Only the config folder follows `XDG_CONFIG_HOME`. The record of on-demand runners is always in `~/.local/state/sand`, and the runner downloads are in `~/.cache/sand/actions-runner` unless `vm.cache.host` names another folder.

When sand finds the file this way, `run` and `destroy` log its full path, `validate` names it in its first line, and `doctor` lists it with its checks. If neither file exists, the error names both places. A path given with `--config` is used as it is, and sand never looks elsewhere when that file is missing. A reload keeps the file sand started with, because sand adds `--config` with the full path of a config it found without one, so the restarted sand runs the same file.

## Exit codes and error messages

The README's exit code table gives the meaning of each code. These cases need a little more detail:

- `destroy` exits 1 when a recorded on-demand runner stays, for example because another `sand run` holds the state file.
- A `run` whose routes all keep their VMs warm only logs a state file that another `sand run` holds or that cannot be read, and carries on. It also only logs the key of an App that none of its routes use, which it loads to remove runners an earlier run recorded, and `destroy` does the same.
- `run` exits 64 when an `--only` name is not in the config. `validate` reports the same name as an error and exits 1.
- Without `--config`, the config counts as missing when neither default file exists, so `run` and `destroy` exit 78.
- SIGHUP never changes the exit code, because it starts a reload instead of stopping sand.

When a command fails, sand prints an `Error:` line for each problem, naming the file or key at fault. The exceptions are `doctor`, which lists every problem it finds, and `validate` once it has loaded the config. Only a bad command line also prints the usage text.
