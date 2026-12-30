**English** · [Русский](ARCHITECTURE.md) · [Latviešu](ARCHITECTURE.lv.md)

# Repultion architecture

## Overview

The Flutter interface and Rust core communicate through a C ABI. The core manages the standalone language server.

```text
Flutter UI (Dart, Material Design 3 Expressive)
    │  dart:ffi (agy_core) · event queue · async RPC
    ▼
Rust (rust/src/lib.rs, service/mod.rs, connect.rs, server.rs)
    │  HTTP / HTTPS ConnectRPC v1 + x-codeium-csrf-token
    ▼
language_server
```

## 1. Rust core (`rust/src/`)

### Server lifecycle

`server.rs` locates an installed or managed `language_server`. `build_ls_args_with_sidecars` constructs its arguments. The profile supplies `<app_data_dir>`, which defaults to `antigravity`.

```text
--standalone --override_ide_name antigravity --subclient_type hub
--override_ide_version 2.39.0 --override_user_agent_name antigravity
--https_server_port 0 --app_data_dir <app_data_dir>
--api_server_url https://generativelanguage.googleapis.com
```

`disableSidecars` omits `--enable_sidecars`, for example for `poolStartProbeWorkerAsync` probes. Isolated profiles pass `--gemini_dir <~/.gemini>` to share chats, projects, `brain` and MCP. `parse_listening_endpoint` reads the port and scheme from the startup log. Servers from 2.42.0 use HTTP and older versions use HTTPS.

`build_server_env_overrides` and `profile_env_overrides_with` set `ANTIGRAVITY_SERVER_CSRF_TOKEN` and `AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP=1`. For isolated accounts, `resolve_profile_isolation` returns `force_file_token_storage = true` and `profiles/<folder>/home`. `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` stores the account token in `jetski-standalone-oauth-token` under the profile home, while intentionally preserving host credential and toolchain paths for child tools spawned by the agent or terminal:

- Windows — isolates `USERPROFILE`; leaves `APPDATA` and `LOCALAPPDATA` inherited, anchors unset `CARGO_HOME`/`RUSTUP_HOME`, and writes `profiles/<folder>/home/.gitconfig` including host Git configs in native precedence order (XDG config then `~/.gitconfig`).
- Unix — isolates `HOME`; anchors unset `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, `XDG_CACHE_HOME`, `CARGO_HOME`, `RUSTUP_HOME`, `PUB_CACHE` to the real home, and writes `profiles/<folder>/home/.gitconfig` including `~/.gitconfig` so both XDG and global Git configs stay active.

**Known limitation (RC-15).** Other processes running as the same user may be able to read the CSRF token from the environment, and child processes may inherit it. No alternate delivery method was tested because the test environment lacked a live server binary.

| Platform | Process ownership and shutdown |
| --- | --- |
| Windows | With `killOnExitJob` enabled by default, the core uses `CREATE_SUSPENDED`, attaches the process to a Win32 Job Object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` and calls `ResumeThread`. Attachment failures are logged. Process tree cleanup is uncertain if attachment fails or the option is disabled. |
| Linux | `linux_supervisor` uses `PR_SET_CHILD_SUBREAPER`. At EOF on the client pipe it sends `SIGKILL` to the server group and adopted descendants, provided the supervisor is alive. Normal shutdown allows three seconds after `SIGTERM`. |
| macOS | Normal shutdown terminates the server process group. A client crash or `SIGKILL` can leave descendants running. |

### Transport and services

`connect.rs` provides `ConnectClient::new_with_scheme` for local ConnectRPC v1 over HTTP or HTTPS. Unary calls use `application/json`. Server streams use `application/connect+json` with a five-byte header `[flags:1][len:4 BE]`.

`service/mod.rs` creates `AgyService` and the Tokio runtime. Service modules share locks and counters. `lib.rs` owns C ABI entry points and string memory management. Tests live in `service/tests/`.

- `events.rs` holds the queue, caps events per subscription and wakes Dart when data arrives.
- `rpc.rs` registers requests, reserves space for results and cancels work when ownership changes.
- `lifecycle.rs` starts, monitors and stops processes. A new server generation invalidates previous replies and subscriptions.
- `streams.rs` waits for queue space and checks each subscription generation before posting.
- `workers.rs` selects a server for each profile and manages the Repultion Cluster worker pool.

### Native modules

- `config.rs` persists `ClientSettings`, including `uiLanguage`, `plannerMode` (Planning or Fast) and `killOnExitJob`. It manages profile paths (`profile_gemini_dir`, `remove_profile_dir`), the interprocess `.lease` lock via `acquire_profile_lease` and arguments via `build_ls_args` and `build_ls_args_with_sidecars`. `server.rs` isolates the environment. Dart synchronizes `userSettings` with `~/.gemini/config/config.json`.
- `region_fix.rs` detects the experimental Region fix state on Windows (PE64) and Linux (ELF64 x86-64) binaries and manages in-place updates via `sync_alpha_override_on_disk`. A data directory is required before writing, and `alpha_gate_backup.json` stores per-path backup entries (backwards-compatible with the legacy single-entry format) so switching versions preserves earlier backups.
- `error.rs` defines `CoreError` and `CoreResult` for lifecycle, transport, RPC, input, file I/O and JSON failures. `diag_log.rs` rotates persistent logs at 2 MiB. The native `agy-watchdog` reports `[UI_FREEZE]` and `[SLOW_FFI]`.
- `clipboard.rs` reads Windows `CF_HDROP`, `PNG` and `CF_DIB`. Linux uses `wl-paste` on Wayland or `xclip` on X11 for `x-special/gnome-copied-files`, `text/uri-list` and PNG, JPEG, WebP or GIF images. macOS clipboard media is unimplemented.

### Voice input (`voice/`)

`audio.rs` captures mono 16 kHz PCM through Windows `winmm`, Linux PulseAudio, ALSA or command-line tools, or macOS `AudioToolbox`. `models.rs` checks exact sizes and SHA-256 for `sherpa-onnx` and all catalog models, cleans abandoned `.staging-*` directories, restores `old-dest` and supports cancellable extraction with `tokio::process`.

`stt.rs` handles offline recognition and an OpenAI-compatible API with a duration-based timeout. It cleans old `agy-voice-*` directories once and removes the temporary WAV directory after terminating and waiting for the child process. In `mod.rs`, `VoiceController` remains in `cancelling` until the background task finishes, preserves the last buffer after recognition errors and emits global `voiceState` and `voiceTranscript` events.

## 2. State and models (`lib/core/`)

`agy_controller.dart` assembles components and coordinates startup, profile changes and shutdown. Its constructor, `initialize` and `dispose` appear first, with wiring at the end. Callbacks go through public methods to preserve subclass overrides. The mixins in `api/` delegate to controllers and services. For example, `api/chat.dart` passes `setDraftText` to `chat/drafts.dart`.

### Event flow

1. `agy_ffi.dart` sends commands to the core. `services/rpc.dart` ties each request to a profile, server context, timer and pending result.
2. `services/events.dart` adjusts polling and verifies the server context after reading each batch. It retains RPC replies, worker events and global voice events across server changes.
3. `services/stream.dart` checks subscription generations, discards stale messages and resubscribes after reconnection.
4. `session.dart` stores connection state and `ChangeSlice` groups. After each batch `notifications.dart` notifies the relevant listeners. Main chat, split chat and terminal have separate subscriptions. `ChangeSlice.voice` leaves the shell and root listeners alone. While minimized to the tray, polling changes accumulate until restore, but direct `_notify` calls still run.

### Implementation map

| Area | Responsibilities |
| --- | --- |
| Models | `models.dart` exports `models/`. See `chat.dart` for trajectory parsing, `attachment.dart` for attachment caching, `plugin.dart` for plugin data and `voice.dart` for voice state. |
| Voice | `api/voice.dart` and `controllers/voice.dart` manage recording, local installation, microphone selection, `Esc` cancellation and inserting transcripts at the cursor or into the saved draft. |
| Server and profiles | `controllers/server.dart` handles startup, shutdown, status and reloading after connection. `controllers/account.dart` manages sign-in, profiles and models. `services/quota.dart` separates queries by profile and email. |
| Chat | `controllers/chat.dart` coordinates selection and actions. Under `chat/`, `state.dart` caches both timelines, `drafts.dart` stores drafts, `queue.dart` tracks delivery and acknowledgements, `history.dart` loads history, `trajectory.dart` applies streamed updates and `split.dart` manages the second chat. |
| Files and Git | `controllers/workspace.dart` tracks open files, unsaved edits and navigation history. `services/git.dart` runs Git. `services/review.dart` checks original content and applies edits. |
| Desktop | `controllers/terminal.dart` connects sessions to output streams. `services/desktop.dart` handles notifications, links, clipboard and WSL. `services/tray.dart` signals activity to the core. `TrayLifecycle.attach` runs only on Windows, so Linux `notify-send` notifications gated by `inTray` currently do not fire. |
| Settings and plugins | `controllers/settings.dart` serializes writes, synchronizes `userSettings` via `Isolate.run` and monitors external edits. `controllers/preferences.dart` manages chat modes, permissions and cloud environments. `controllers/plugin.dart` manages plugins. In `plugins/`, `marketplace.dart` handles discovery and installation, `access.dart` covers authorization and `mcp.dart` handles MCP servers and apps. |
| Updates | `app_updater.dart` and `update_checker.dart` export `updates/`. `application.dart` selects releases, `transfer.dart` downloads them, `verification.dart` checks signatures and hashes, and `handoff.dart` starts installation. Server binaries also use `discovery.dart`, `installer.dart` and `backend.dart`. `version.dart` compares versions. |
| Repultion Cluster | `account_harness.dart` exports `cluster/`. `orchestration.dart` uses `ClusterHost` from `host.dart`. `planning.dart` and `history.dart` handle plans and history. `nodes.dart` checks workers from `workers.dart`, `turns.dart` manages streams and cancellation, and `run_worktrees.dart` tracks worktrees while `worktrees.dart` creates, merges and removes them. |
| Diagnostics | `diag_reporter.dart` writes caught errors to `agy_client.log` and suppresses duplicates for five seconds. |

### Managed server recovery

Switching versions verifies the original `language_server` according to platform rules. Windows requires a valid Google LLC Authenticode signature. A failed check or an in-place change without a backup exposes **Reinstall v…**.

Under the installation lock, the installer downloads the official package, validates the extracted temporary binary and compares its SHA-256 with the value calculated during preparation. It retains the old files for rollback during replacement. Other versions, user files, version selection and the running process remain intact. Missing packages, unconfirmed paths and failed replacements surface as errors.

### Client updates and minisign

`AppUpdateController` calls `verifyMinisign` in `updates/verification.dart` using Dart `package:cryptography`. `kRepultionUpdatePublicKey` (`--dart-define=APP_UPDATE_PUBLIC_KEY=...`) accepts a two-line `.pub` or its base64 line. The decoded 42 bytes contain `Ed`, an 8-byte key ID and the 32-byte Ed25519 public key.

`AppUpdateRelease.fromJson` finds `SHA256SUMS.minisig`, `SHA256SUMS.txt.minisig` or `<sumsAsset.name>.minisig` regardless of asset order. The parser requires four nonempty lines, accepting LF or CRLF and one optional trailing newline. They hold an `untrusted comment: ` line, the 74-byte signature record with matching key ID, a `trusted comment: ` line and a 64-byte global signature.

Before UTF-8 decoding, verification uses the exact bytes from `AppUpdateTransfer.getBytes` for `Ed` or their BLAKE2b-512 digest for `ED`. A second Ed25519 check covers `sigBytes || utf8(trustedCommentBody)`. An invalid format, algorithm, key ID or signature yields `AppUpdatePhase.error` and temporary directory cleanup.

`kRepultionUpdateSignatureCutoverVersion` defaults to `0.2.10` and accepts `--dart-define=APP_UPDATE_SIGNATURE_CUTOVER_VERSION=...`. With a configured key, a missing signature at or after that version or a non-HTTPS signature URL blocks the download before the large asset. Any supplied signature must pass, even on older versions. Older unsigned releases log `APP_UPDATER_SIGNATURE_MISSING` and use SHA-256. With no public key, the updater logs `APP_UPDATER_NO_PUBLIC_KEY` and uses SHA-256 alone.

## 3. User interface (`lib/ui/`)

`ClientSettings.uiLanguage` stores the interface language (`en` by default, `lv`, or `ru`) independently of `voiceLanguage`. `lib/main.dart` sets the locale on `MaterialApp`. Use `context.tr` for application text and add translations to `lib/l10n/lv.dart` and `lib/l10n/ru.dart`. Pass names and paths as arguments. Leave user content, model output and protocol identifiers unchanged.

- `app_shell.dart` composes three columns from `shell/`. `sidebar/` provides searchable project and conversation rows. `layout.dart` handles transitions and a draggable `ValueNotifier` divider, `workspace.dart` connects workspaces and `banners.dart` displays notices. Settings open as a modal. `SplitChatPane` handles `/btw`.
- `pages/settings/` includes navigation, diagnostics, SSH and voice input in `general.dart`. `pages/extensions/` contains the marketplace, installed plugins, MCP, automations, authorization, permissions and configuration.
- `ChatComposer` in `chat/input.dart` manages focus, input and draft synchronization. `voice_controls.dart` provides recording controls for both chats. `candidates.dart` finds commands and mentions. `message_actions.dart` provides edit and revert dialogs. `timeline_index.dart` groups steps with `buildChatTimelineEntries` and caches search data.
- `chat_page.dart` renders a virtualized reverse timeline. `WorkStepsGroupCard` groups `update_focus` phases and updates the timer every second. Live `update_steps` cards consolidate past groups and respect reduced motion. Each turn can expand its changed files. `Ctrl+F` searches the chat and clicking an image opens its preview.

### Inspector

`pages/inspector_panel.dart` preserves tab state. In `pages/inspector/`, `diff_store.dart` limits caching and concurrent comparisons, `git_actions.dart` checks workspace identity before applying results, and `previews.dart` shows images, binary files, Markdown and notebooks. `widgets/code_syntax.dart` exports highlighting from `widgets/code/` and comparisons from `widgets/diff/`.

- **Overview** shows context usage, shortcuts, side questions, background tasks, goals and artifacts.
- **Review** uses `VirtualizedReviewDiffList` with a `CustomScrollView` and per-file `SliverList.builder`. `computeUnifiedDiffAsync` runs in `Isolate.run` with Patience anchors and a flat `Int32List` LCS table. The view supports word highlighting, `SelectionArea`, horizontal scrolling without nested scroll views, accept or revert by file or hunk, and `VisualImageDiffCard`.
- **Files** uses `CodeEditingController` for highlighting, indentation, brackets, find and replace, full-text `grep`, symbol search and split views.
- **Terminal** uses `AnsiTerminalView` to parse SGR colors and forward keys to the PTY.
- **Sidecars** uses `NativeSidecarsPanel` for Android Device Hub (`adb` and `emulator`) and Compose `@Preview` via `android preview render`.
