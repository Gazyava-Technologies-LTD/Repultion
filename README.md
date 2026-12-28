<div align="center">

<img src="docs/images/repultion.svg" width="88" alt="Repultion">

# Repultion

**English** · [Русский](README.ru.md) · [Latviešu](README.lv.md)

**A desktop client for Antigravity on Windows and Linux.**

Chat with your agent, review changes and run tests in one window. Use Repultion Cluster to split a task across multiple accounts.

[![Flutter](https://img.shields.io/badge/Flutter-3.50-02569B?logo=flutter&logoColor=white)](pubspec.lock)
[![Dart](https://img.shields.io/badge/Dart-3.14-0175C2?logo=dart&logoColor=white)](pubspec.lock)
[![Rust](https://img.shields.io/badge/Rust-1.89%2B-b65c30?logo=rust&logoColor=white)](rust/Cargo.toml)
[![UI](https://img.shields.io/badge/Material_3-Expressive-65558F)](lib/ui/design/design.dart)
[![Protocol](https://img.shields.io/badge/ConnectRPC-HTTP%2FHTTPS-14786b)](#architecture)

[Releases](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest) · [Quick start](#quick-start) · [Gentoo](#gentoo) · [Nix](#nix-and-nixos) · [First session](#first-session) · [Features](#features) · [Screenshots](#screenshots) · [Shortcuts](#shortcuts) · [Development](#development) · [Docs](#documentation)

<img src="docs/images/review-dark.png" width="100%" alt="Repultion in dark mode showing the Atlas search conversation beside the proposed fix and regression test in Review">

<sub>Review a change one hunk at a time, with the conversation beside it.</sub>

</div>

## Quick start

Repultion runs the official Antigravity `language_server` on your computer. You can use an existing Antigravity installation or install a compatible server from Repultion on first launch.

### Download a release

Download the [latest release](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest). On Windows, run the installer, or extract the entire portable archive and keep the executable, libraries and data directory together. The server is installed separately.

| Platform | Download | Start |
| --- | --- | --- |
| Windows x64 (installer) | `Repultion-windows-x64-setup.exe` | Start menu / desktop shortcut |
| Windows x64 (portable) | `Repultion-windows-x64.zip` | `repultion.exe` |
| Linux x64 (Ubuntu 24.04 or compatible) | `Repultion-linux-x64.tar.gz` | `./repultion` |

- **Windows** — Install [Git for Windows](https://git-scm.com/downloads/win) for Git operations. If the app reports a missing MSVC runtime, install the [Visual C++ Redistributable for x64](https://aka.ms/vs/17/release/vc_redist.x64.exe).
- **Ubuntu 24.04** — Install the base runtime libraries and Git with `sudo apt install libgtk-3-0t64 libgles2 libxi6 git` (in the [Nix package](flake.nix), `git` is included via `extraWrapProgramArgs` and `libglvnd` for OpenGL via `runtimeDependencies`).
  - **Optional for features**:
    - **Bundled in the [Nix package](flake.nix):** `extraWrapProgramArgs` — `xdg-utils` (`xdg-open`, opening links and files), `wl-clipboard` (`wl-paste` on Wayland) and `xclip` (on X11, pasting images and files with `Ctrl+V`), `gnutar` (`tar`) and `bzip2` (archive extraction); `runtimeDependencies` — `libpulseaudio` (`libpulse-simple.so.0`) and `alsa-lib` (`libasound.so.2`) for microphone capture.
    - **System CLI fallbacks (not bundled in `flake.nix`):** `pw-record` (`pipewire-bin`), `parec` / `pactl` (`pulseaudio-utils`), and `arecord` (`alsa-utils`).

Each release includes `SHA256SUMS`. Check the downloaded file with `Get-FileHash` in PowerShell or `sha256sum --check --ignore-missing SHA256SUMS` on Linux.

### Gentoo

Install `dev-util/repultion-bin` from the [Portage overlay](tool/gentoo/README.md). The guide covers both the local checkout and syncing the ZIP published with new releases.

### Nix and NixOS

On `x86_64-linux`, enable the Nix features `nix-command` and `flakes`. Run Repultion directly from GitHub without cloning the repository.

```sh
nix run github:Gazyava-Technologies-LTD/Repultion
```

This follows `main`. To run a specific release, append its tag, for example `nix run github:Gazyava-Technologies-LTD/Repultion/v0.1.9`. The [flake](flake.nix) builds the Flutter app and its Rust library from source, so the first run can take a while.

**Install for your user** to make the `repultion` command available in your shell.

```sh
nix profile install github:Gazyava-Technologies-LTD/Repultion
repultion
```

To update later, run `nix profile upgrade --refresh Repultion`. If you installed multiple copies, check the entry name with `nix profile list`.

<details>
<summary>Install via a NixOS system flake</summary>

Add the Repultion input to your system's `flake.nix`.

```nix
inputs.repultion.url = "github:Gazyava-Technologies-LTD/Repultion";
```

Include `repultion` in the arguments to `outputs` (for example, `{ nixpkgs, repultion, ... }:`). Add this module to the `modules` list for your host.

```nix
{ environment.systemPackages = [ repultion.packages.x86_64-linux.default ]; }
```

From your system flake directory, replace `my-host` with your configuration name and run `sudo nixos-rebuild switch --flake .#my-host`. To update Repultion later, run `nix flake update repultion` and rebuild.

</details>

**From a local checkout** you can also build the package or enter its development shell.

```sh
nix run .           # Build and launch Repultion
nix build .         # Create ./result/bin/repultion
nix develop         # Enter the Flutter and Rust development shell
```

On NixOS, the separately installed Antigravity `language_server` may need [nix-ld](https://wiki.nixos.org/wiki/Nix-ld). You can also select a compatible executable in **Settings → Application → Language Server**.

### Build on Windows

Install [Git](https://git-scm.com/downloads), [Flutter](https://docs.flutter.dev/platform-integration/windows/setup), [Rust](https://rustup.rs/) and Visual Studio with the **Desktop development with C++** workload. The [release workflow](.github/workflows/release.yml) uses Flutter 3.50.3.

Run these commands in PowerShell with access to this repository.

```powershell
git clone https://github.com/Gazyava-Technologies-LTD/Repultion.git
cd Repultion
rustup toolchain install stable-x86_64-pc-windows-msvc
cargo +stable-x86_64-pc-windows-msvc build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter build windows --release --no-pub
.\build\windows\x64\runner\Release\repultion.exe
```

Build Rust first so [CMake](windows/CMakeLists.txt) can copy `agy_core.dll` next to the executable. If you move the app, keep the entire `Release` directory together.

<details>
<summary>Linux development builds (macOS not supported)</summary>

**macOS is not supported.** CI builds and tests only Windows and Linux. The macOS runner is kept only as an unmaintained experimental scaffold: `libagy_core.dylib` is not bundled into the `.app`, and App Sandbox entitlements and microphone permissions are not configured.

Install the Flutter desktop toolchain for [Linux](https://docs.flutter.dev/platform-integration/linux/setup), plus stable Rust. On Debian and Ubuntu, the native window library also needs the GTK 3, X11 and Xi development packages (`libgtk-3-dev`, `libx11-dev`, `libxi-dev`).

From the repository root, run the following commands.

```sh
cargo build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter run -d linux --no-pub
```

The [FFI loader](lib/core/agy_ffi.dart) looks for `libagy_core.so` in `rust/target/release` when you launch from the repository root.

</details>

## First session

Choose **Settings → General → Display language** to switch between English (default), Latvian (**Latviešu**), and Russian (**Русский**). This setting is independent of the speech recognition language.

1. Open **Settings → Application → Language Server**. If the server is running, skip to step 3.
2. Select **Start** if the server is already configured. Otherwise, choose a server first, then select **Start**.
   - **Use an existing server.** Go to **Binary path → Select binary** and choose the executable.
   - **Install a server.** On Windows, install 7-Zip first with `winget install 7zip.7zip`. Select **Check updates**, choose a version and click **Install v…**. If you see **Load packages**, select it first. To use a version you already installed, click **Switch to v…**.
3. Open the account card in Settings and select **Sign in**. Under **General → Permissions**, choose which actions require your approval.
4. Choose **Create New Project** beside **Projects**, select a folder and start a conversation.

**Check updates** manages the Antigravity server. To update Repultion itself, open **Settings → Application → Version & Updates** and click **Check for updates** (then **Update** for Windows installer, Windows portable, or Linux portable installs). For Nix or read-only/package installs, update through your package manager (for example, [Nix](#nix-and-nixos)) or download the [latest desktop release](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest).

Try a first request that you can check against the code.

> Find where the app handles search results. Explain what happens if two requests finish out of order, then write a regression test.

Open **Review** to inspect the patch. Press <kbd>Ctrl</kbd> + <kbd>J</kbd> to open the terminal, select **New** if there is no session, then run the test command.

## Features

| Task | How to do it |
| --- | --- |
| Give the agent context | Type `@` to attach files, folders or symbols. Use `@git` for repository context and `@terminal` for terminal context. |
| Plan a change | Choose **Planning** or **Fast** in the composer, or start a message with `/plan`. Follow live step checklists and focus status in chat, and expand work steps to inspect tool calls and command output. |
| Dictate a prompt | Click the microphone button beside **Send** in the main or split composer for live streaming speech transcription via Antigravity (`Esc` cancels). Configure the microphone and language in **Settings → General → Voice Input**. |
| Talk in Voice mode | Click the voice wave button beside **Send** to start a two-way live voice conversation with audio playback, speed control, mute and barge-in interruption (`language_server >= 2.43.0`). |
| Switch accounts | Open the account switcher in the bottom-left corner. Each Google profile has separate sign-in credentials and shows its plan and Gemini quota rings (`5h` / `7d`) when available. |
| Run a task across accounts | Open **Account Cluster** from the account switcher. Use **Auto-Split** to divide the task, **Custom** to assign work yourself or **Broadcast** to send the same prompt to each account. |
| Control file access in a cluster | Select **Read-Only**, isolate changes in Git **Worktrees** or use a **Shared** workspace. Review permission requests and results for each account. |
| Create projects | Choose **This Computer** for local folders, **SSH** for a remote host over a client-side SOCKS5 tunnel, or **Remote** to create a Cloud project. |
| Set where new chats run | Use the environment picker in the composer or **Settings → Environment** to switch between **This Computer**, **Remote** (Antigravity Cloud ACE on-demand / Capsule sandboxes) and connected **SSH** hosts. |
| Ask a side question | Type `/btw` to fork a side conversation with its own composer and model picker, and insert its answer back into the main conversation. |
| Manage a long session | Search the conversation, use `/compact` to summarize earlier work, or export the chat as Markdown. |
| Review edits | Compare text or images, comment on individual lines and accept or revert a file or a single hunk. |
| Work with files | Expand folders in **Files**, search by name or content, jump to definitions and edit code beside the chat. Preview Markdown and notebooks in the same panel. |
| Work with Git | Stage changes, switch branches, manage stashes and worktrees, and inspect recent commits. |
| Extend the workspace | Configure MCP servers, skills and workflows. |
| Inspect Android apps | Add `adb` from Android SDK Platform-Tools to your `PATH` for Device Hub. For Compose Preview, install `android-cli` and make sure `android preview render` is available. |

In **Settings → General → Input Box**, choose **Queue** or **Send Immediately** for follow-up messages. You can edit or cancel queued messages before dispatch. The queue and unsaved file edits stay in memory, so save your files and wait for pending messages to send before closing the app.

## Screenshots

**Files** · Expand folders and inspect the changed code beside the conversation.

![Dark mode with the Atlas project tree expanded and search.dart open in the editor](docs/images/files-dark.png)

**Settings** · Choose a layout and control access to files, commands and the network.

![General settings in dark mode showing the layout selector, terminal sandbox and access permissions](docs/images/settings-dark.png)

<sub>Captured from the Flutter UI with a sample project and simulated agent responses.</sub>

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `Ctrl+K` | Open the command palette |
| `Ctrl+N` | Start a conversation |
| `Ctrl+Shift+N` | Open the current workspace in a new window |
| `Ctrl+F` | Find text in the chat or the focused editor |
| `Ctrl+S` | Save the file in the editor |
| `Ctrl+B` | Toggle the sidebar when the window is wide enough |
| <kbd>Ctrl</kbd> + <kbd>&#92;</kbd> | Toggle the inspector |
| `Ctrl+Shift+O` | Toggle the workspace overview |
| `Ctrl+J` | Toggle the terminal |
| `Ctrl+,` | Toggle settings |
| `Esc` | Close settings |
| `Enter` / `Shift+Enter` | Send a message / insert a new line with the default settings |

If you select **Ctrl+Enter** under **Settings → General → Input Box → Send message**, use `Ctrl+Enter` to send and `Enter` for a new line.

You can also open a workspace directly from the release directory.

```powershell
.\repultion.exe --workspace "file:///C:/Projects/atlas"
```

Pass `--new-window` to open a second window instead of focusing the running instance. Each account profile can be active in only one window at a time; starting a server for an account already open elsewhere shows `Account is open in another Repultion window`.

On Windows, closing the window hides Repultion to the system tray instead of exiting so active sessions keep running. Click the tray icon to restore the window, or right-click it and choose **Quit Repultion** to flush pending state and exit.

## Architecture

```text
Flutter desktop UI
        │  dart:ffi
        ▼
agy_core · Rust / Tokio
        │  ConnectRPC over HTTP / HTTPS (auto-detected)
        ▼
Antigravity language_server · localhost
```

[Flutter](lib/ui) renders chat, code, diagrams and diffs. The [Dart controller](lib/core/agy_controller.dart) tracks conversations and editor state. The [Rust core](rust/src) starts the server, monitors the process and delivers RPC responses and streaming events to Flutter.

The connection to the server is local. Signing in and using hosted models still require network access.

## Development

The [release workflow](.github/workflows/release.yml) checks pull requests and builds the Windows, Linux and Nix packages. A successful build of the latest commit on `main` publishes both desktop archives (`Repultion-windows-x64.zip` and `Repultion-linux-x64.tar.gz`), the Inno Setup installer (`Repultion-windows-x64-setup.exe`), the Gentoo overlay (`repultion-gentoo.zip`) and their SHA-256 checksums. The current release series starts at `v0.3`. Subsequent tags increment the latest published `v0.3.x` tag by one. Do not rerun older workflow runs on `main`: reruns leave published releases intact, and older runs skip publication if `main` has moved forward or a newer `v0.3.x` tag already covers the commit.

After a change to `pubspec.lock`, regenerate the Nix dependency snapshot with [yq v4](https://github.com/mikefarah/yq):

```sh
yq -o=json '.' pubspec.lock > nix/pubspec.lock.json
```

Run the checks from the repository root after installing the dependencies.

```sh
cargo test --locked --manifest-path rust/Cargo.toml
cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings
flutter analyze --no-pub
flutter test --no-pub
```

## Documentation

| Guide | Contents |
| --- | --- |
| [Development](docs/DEVELOPMENT.en.md) | Desktop toolchains, builds and debugging |
| [Architecture](docs/ARCHITECTURE.en.md) | FFI, server lifecycle, streams and account profiles |
| [Contributing](CONTRIBUTING.en.md) | Project conventions and the pull request checklist |

<div align="center">
<sub>Repultion is licensed under <a href="LICENSE">GPL-3.0</a>. Built with <a href="https://flutter.dev/">Flutter</a> and <a href="https://www.rust-lang.org/">Rust</a>.</sub>
</div>
