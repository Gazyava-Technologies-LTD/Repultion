**English** · [Русский](DEVELOPMENT.md) · [Latviešu](DEVELOPMENT.lv.md)

# Development and builds

## Prerequisites

Install [Flutter](https://docs.flutter.dev/get-started/install) (CI uses Flutter 3.50.3 and Dart 3.14.3), [Rust](https://rustup.rs/) with `rustup`, `cargo` and `clippy`, and Git.

### Windows

Use Visual Studio 2022 or Visual Studio Build Tools with **Desktop development with C++**, including MSVC and CMake. Install the Rust toolchain for the native core.

```powershell
rustup toolchain install stable-x86_64-pc-windows-msvc
```

### Linux

For builds and tests on Debian or Ubuntu, install `clang cmake ninja-build pkg-config libgtk-3-dev libx11-dev libxi-dev`. The native `cnativeapi` build hook used by `window_manager` needs GTK 3, X11 and Xi headers.

Optional runtime dependencies depend on the features you use.

- The [Nix package](../flake.nix) adds `git`, `xdg-utils` (`xdg-open` for external files and links), `wl-clipboard` (`wl-paste` on Wayland), `xclip` (X11 clipboard), `gnutar` and `bzip2` (extracting `sherpa-onnx` and speech models) through `extraWrapProgramArgs`. Clipboard tools allow pasting images and files with `Ctrl+V`.
- `runtimeDependencies` supplies `libglvnd` for OpenGL and `libpulseaudio` (`libpulse-simple.so.0`) and `alsa-lib` (`libasound.so.2`) for microphone capture.
- System command-line fallbacks outside the flake include `pw-record` (`pipewire`), `parec` / `pactl` (`pulseaudio`) and `arecord` (`alsa-utils`).

macOS is unsupported. See the [README](../README.md).

### Optional Android sidecars

For **Android Device Hub**, put `adb` and `emulator` from the Android SDK Platform-Tools and Emulator on `PATH`. **Compose Preview** requires the `android` CLI on `PATH`.

## Build and run from the repository root

### Windows (PowerShell)

```powershell
cargo +stable-x86_64-pc-windows-msvc build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter run -d windows --no-pub
```

### Linux (Bash)

```bash
cargo build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter run -d linux --no-pub
```

When launched from the root, `lib/core/agy_ffi.dart` loads `libagy_core.so` from `rust/target/release`.

## Local `language_server`

Use a compatible binary from the official Antigravity installation or the version manager in **Settings → Application → Language Server**. The client reads the protocol from the startup log. Servers from 2.42.0 use `http://` and earlier versions use `https://`.

Accounts added through the sidebar switcher use isolated OAuth storage at `profiles/<folder>/home/.gemini/jetski-standalone-oauth-token` and a lock at `profiles/<folder>/.lease`. Chat history, projects and plugins share `--gemini_dir`. The profile tree is relative to `ProjectDirs::from("dev", "gitveu", "AgyClient").config_dir()` in `rust/src/config.rs`, with `~/.agy_client` as a fallback.

- Windows — `%APPDATA%\gitveu\AgyClient\config`
- Linux — `$XDG_CONFIG_HOME/agyclient` (default `~/.config/agyclient`)

For an empty ID, characters outside `[A-Za-z0-9_-]` or a reserved Windows name (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`), `profile_gemini_dir` appends a 16-digit hexadecimal FNV-1a 64-bit suffix. It uses `<safe_id>-<fnv64>` or `profile-<fnv64>` for an empty or reserved name.

On first launch the client searches standard installation paths and **Settings → Application → Backends folder**. To open a workspace from the command line, pass its URI.

```powershell
# Windows
repultion.exe --workspace file:///path/to/project
```

```bash
# Linux
./repultion --workspace file:///path/to/project
```

## Quality checks

Run these checks at the repository root before submitting changes.

```sh
cargo test --locked --manifest-path rust/Cargo.toml
cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
```

To check the interface in English, Latvian, and Russian, run `flutter test --no-pub test/l10n_test.dart test/ui/localization_test.dart test/ui/layout_sweep_test.dart`. The tests cover dictionary parity, the saved language, settings search, placeholders and both themes at several window sizes and text scales.

Compare the Nix snapshot in Bash with `yq` v4 and `jq`.

```bash
diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)
```

If Material icons changed, clear the `build/flutter_assets` cache before `flutter build windows` so `--tree-shake-icons` rebuilds the font for the release.

## Release signing with minisign

The owner generates the private key locally and configures CI secrets manually. Keep all private key material out of Git.

1. **Generate keys** outside the repository (use classic Ed25519; pass `-E` on `minisign 0.12+`).

   ```bash
   # minisign 0.12+ (Ed25519):
   minisign -G -E -p repultion.pub -s repultion.key
   # minisign 0.11:
   minisign -G -p repultion.pub -s repultion.key
   ```

   Set a strong password and keep an offline backup of the password and `repultion.key`. With `-W` the key is unencrypted. Anyone who obtains the CI secret could use it directly.

2. **Configure GitHub Actions** in **Settings → Secrets and variables → Actions**. Set `MINISIGN_SECRET_KEY` to the entire two-line `repultion.key` (comment and base64). Set `MINISIGN_PASSWORD` to its password or omit it with `-W`. Without a secret key, `publish` in `.github/workflows/release.yml` warns and publishes without `SHA256SUMS.minisig`. With one configured, it installs minisign, signs `SHA256SUMS` and uploads the signature.

3. **Configure the client** with the second line of `repultion.pub`. A two-line `.pub` is also accepted.

   ```sh
   flutter build linux --release --no-pub --dart-define=APP_UPDATE_PUBLIC_KEY="<base64>"
   ```

   Read the line with `sed -n '2p' repultion.pub` or `(Get-Content repultion.pub)[1]` in PowerShell. Alternatively set the `defaultValue` of `kRepultionUpdatePublicKey` in `lib/core/updates/releases.dart`. If needed, set `kRepultionUpdateSignatureCutoverVersion` (default `0.2.10`, override `--dart-define=APP_UPDATE_SIGNATURE_CUTOVER_VERSION=...`) to the first signed version.

4. **Rotate keys** by generating `repultion-next.pub` and `repultion-next.key`. Publish an intermediate version with the new public key and any new cutover, signed by the old key. Then change both Actions secrets. Retain the old key offline until migration ends. If compromised, replace it immediately and announce a manual update.

5. **Windows Authenticode** is separate from the minisign check on `SHA256SUMS`. Signing `Repultion-windows-x64-setup.exe` and `repultion.exe` for SmartScreen requires a code-signing certificate (OV/EV or Azure Trusted Signing) and a `signtool` step in the Windows build.

## Gentoo

See [Portage installation and updates](../tool/gentoo/README.md). Before computing release checksums, `publish` runs `bash tool/prepare_gentoo.sh "$TAG" dist`. It checks the Linux archive layout, updates the ebuild version and `Manifest` in a temporary copy and creates `dist/repultion-gentoo.zip`. No extra branch is required. Run `bash tool/prepare_gentoo_test.sh` and `bash tool/check_doc_links.sh` to check packaging and documentation.
