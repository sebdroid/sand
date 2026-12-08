# About

sand orchestrates ephemeral macOS/Linux CI runners using Tart VMs with automatic GitHub Actions integration.

## Commands

```bash
swift build                          # debug build
swift build -c release               # release build
swift test                           # run tests (Swift Testing)
swift run sand run --config config.yml   # run CLI
```

## Project Structure & Module Organization
- `Sources/sand` contains the CLI implementation, config parsing/validation, VM orchestration, and integrations. GitHub-specific logic lives in `Sources/sand/GitHub`, and the on-demand scheduler in `Sources/sand/Scheduler`.
- `Tests/sandTests` contains unit tests using Swift Testing (`@Test`, `#expect`).
- `Tests/cases` with `./Tests/run` is the local bash e2e suite; it boots real VMs (see `Tests/README.md`).
- `fixtures/` holds sample configs, including `fixtures/sample_runner_types_full_config.yml` for full schema coverage.
- `docs/` holds the host guides and the bootstrap files of the unattended install. After changing a file in `docs/ec2-mac/`, regenerate `docs/ec2-mac/SHA256SUMS` (see `docs/unattended-install.md`).
- `sand-launch.sh`, `dev.sand.runner.plist` and `sand-host-bootstrap.sh` on main must work with every released sand; pass a new option only after finding it in that sand's `run --help`, as the wrapper does with `--watch-config`.
- `Package.swift` and `Package.resolved` define SwiftPM build settings and dependencies. CI and the release build only with the versions in `Package.resolved`, so commit it with any dependency change.

## Releases
- The owner cuts a release by running the Release workflow on main with a version such as `0.2.0` (`gh workflow run release.yml --ref main -f version=0.2.0`) and approving its publish job. Pushing a tag releases nothing, a `v` tag that already exists blocks that version, and the version must be above the newest release.

## Testing Guidelines
- Use Swift Testing assertions (`#expect`) and keep test inputs close to fixtures or inline YAML strings.
- When changing the config schema, update or add fixture coverage and the relevant config tests.

## Configuration & Operations
- Configuration is YAML loaded via `--config`; see `fixtures/*.yml` for example configurations
