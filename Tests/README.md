# Local E2E Tests

This directory contains 22 local, bash-based end-to-end tests for the sand CLI:

- `Tests/run` runs all cases
- `Tests/lib/common.sh` holds shared helpers
- `Tests/cases/*.t` are individual test cases

About half of the cases boot VMs, so they need a Mac that can run Tart.

## Run

From the repo root:

```
./Tests/run
```

The host needs `tart`, `ssh`, `scp` and `python3` in `PATH`, `swift` too unless `SAND_BIN` is set, and the image the cases boot. The cases read files in a VM through the Tart guest agent (`tart exec`), because sand turns password login off in a VM once its own login key works. So the image needs the agent, which the Cirrus Labs images have.

## Environment variables

You can customize the run with the following variables:

- `SAND_BIN`: path to an existing sand binary (skips `swift build`).
- `SAND_E2E_IMAGE`: Tart OCI image to use (default `ghcr.io/cirruslabs/ubuntu:latest`).
- `SAND_E2E_TIMEOUT_SEC`: timeout for `sand run` (default `900`).
- `SAND_E2E_SKIP_DOCTOR`: if set, skips `doctor.t`.
- `SAND_E2E_DIAG`: set to `0` to skip printing Tart's state, the log and the config when a case fails.
- `SAND_E2E_SSH_USER`, `SAND_E2E_SSH_PASSWORD`, `SAND_E2E_SSH_PORT`: the `vm.ssh` user, password and port of the cases' configs (defaults `admin/admin/22`).
- `SAND_E2E_RUNNER_PREFIX`: prefix for generated runner names (default `sand-e2e`).

## Notes

- These tests are intended for local verification only (no CI).
- The cases run sand and Tart as the user who runs them, so they write sand's state (`~/.local/state/sand`, `~/.cache/sand`) and Tart's VMs and images (`~/.tart`) into that user's real home.
- Each case uses a unique runner name, so its VMs never share a name with those of a sand service on the same Mac.
- A sand service that was drained to a stop leaves `~/.local/state/sand/drain-to-stop`, and while that file is there every sand a case starts drains to a stop at once and serves nothing. Delete it once no sand service needs it, then run the cases; a case that starts `sand run` fails at once while it is there.
- Some cases intentionally stop VMs, trigger restarts, or send signals to the `sand` process.
- Some cases write logs to a file using `--log-file` or the `SAND_LOG_FILE` environment variable.
