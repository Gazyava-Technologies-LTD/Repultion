**English** · [Русский](CONTRIBUTING.md) · [Latviešu](CONTRIBUTING.lv.md)

# Contributing to Repultion

Thank you for contributing. These guidelines apply to changes across the project.

## Before you start

1. Read the [architecture overview](docs/ARCHITECTURE.en.md) and [build instructions](docs/DEVELOPMENT.en.md).
2. Base colors and components on `lib/ui/theme.dart` and `lib/ui/design/` (`DynamicSchemeVariant.tonalSpot`). Follow the Antigravity layout and avoid visual clutter.
3. Leave third-party binaries in the Antigravity installation untouched. Keep local files such as `backend/` and `language_server*` out of Git. The only existing exception is **Region fix (experimental)** in `rust/src/region_fix.rs`. It supports x86-64 `language_server` binaries on Windows (PE64) and Linux (ELF64), requires a data directory before writing, and stores per-path backup records in `alpha_gate_backup.json` so switching versions preserves earlier backups. Get explicit agreement before extending this behavior.

## Pull request checklist

- [ ] `cargo test --locked --manifest-path rust/Cargo.toml` passes.
- [ ] `cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings` reports no warnings.
- [ ] `flutter pub get --enforce-lockfile` succeeds.
- [ ] `flutter analyze --no-pub` reports no errors or warnings.
- [ ] `flutter test --no-pub` passes, including tests for new behavior.
- [ ] In Bash, `diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)` produces no differences.
- [ ] Code, tests and documentation contain no machine-specific paths, tokens or secrets.
- [ ] For FFI changes, check both `rust/src/lib.rs` and `lib/core/agy_ffi.dart`.
