# Разработка и сборка

## Необходимые инструменты

### Общие
- [Flutter SDK](https://docs.flutter.dev/get-started/install) (в CI используется Flutter 3.50.3 с Dart 3.14.3)
- [Rust](https://rustup.rs/) (`rustup` + `cargo` + `clippy`)
- Git

### Windows
- Visual Studio 2022 или Build Tools for Visual Studio с рабочей нагрузкой **Desktop development with C++** (включая MSVC и CMake).
- Для сборки Rust-ядра используется toolchain `stable-x86_64-pc-windows-msvc`:
  ```powershell
  rustup toolchain install stable-x86_64-pc-windows-msvc
  ```

### Linux
- На Debian и Ubuntu для сборки и тестов установите `clang cmake ninja-build pkg-config libgtk-3-dev libx11-dev libxi-dev`. Заголовки GTK 3, X11 и Xi нужны хуку нативной сборки `cnativeapi`, от которого зависит `window_manager`.
- Опциональные зависимости во время выполнения:
  - **Входят в Nix-пакет (`flake.nix`):**
    - `extraWrapProgramArgs`: `git`, `xdg-utils` (`xdg-open` — открытие ссылок и файлов во внешних приложениях), `wl-clipboard` (`wl-paste` для Wayland) и `xclip` (для X11 — вставка изображений и файлов по `Ctrl+V`), `gnutar` (`tar`) и `bzip2` (распаковка архивов `sherpa-onnx` и моделей голосового ввода);
    - `runtimeDependencies`: `libglvnd` (OpenGL), `libpulseaudio` (`libpulse-simple.so.0`) и `alsa-lib` (`libasound.so.2`) для записи с микрофона.
  - **Системные CLI-фолбэки (не входят в `flake.nix`):** `pw-record` (`pipewire`), `parec` / `pactl` (`pulseaudio`) и `arecord` (`alsa-utils`).
- macOS не поддерживается (см. `README.md`).

### Опционально (для панели Sidecars)
- `adb` и `emulator` (Android SDK Platform-Tools / Emulator) в `PATH` — для **Android Device Hub**.
- `android` CLI в `PATH` — для рендера **Compose Preview**.

## Сборка и запуск в режиме разработки

Из корня репозитория:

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

При запуске из корня репозитория `lib/core/agy_ffi.dart` подгружает `libagy_core.so` из `rust/target/release`.

## Локальный `language_server`

Для работы клиента требуется совместимый бинарник `language_server` (или установленный официальный Antigravity, или скачанный через встроенный менеджер версий в `Settings → Application → Language Server`). Клиент автоматически определяет локальный протокол по логу запуска сервера (`http://` в `language_server >= 2.42.0`, `https://` в более ранних версиях).

Для изолированных аккаунтов (добавленных через переключатель внизу сайдбара) OAuth-токен хранится в отдельном каталоге профиля `profiles/<folder>/home/.gemini/jetski-standalone-oauth-token` (а блокировка `.lease` — в `profiles/<folder>/.lease`), тогда как история чатов, проекты и плагины остаются общими в `--gemini_dir`. Каталог `profiles/` создаётся относительно базового каталога конфигурации клиента (`ProjectDirs::from("dev", "gitveu", "AgyClient").config_dir()` в `rust/src/config.rs`, резервный вариант — `~/.agy_client`):
- Windows: `%APPDATA%\gitveu\AgyClient\config`
- Linux: `$XDG_CONFIG_HOME/agyclient` (по умолчанию `~/.config/agyclient`)

Если `<id>` профиля пуст, содержит символы вне `[A-Za-z0-9_-]` или совпадает с зарезервированным именем Windows (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`), `profile_gemini_dir` добавляет 16-символьный hex-суффикс FNV-1a 64-bit: `<safe_id>-<fnv64>` или `profile-<fnv64>` (для пустого или зарезервированного имени).

При первом запуске клиент автоматически ищет бинарник в стандартных путях установки и в каталоге, указанном в `Settings → Application → Backends folder`. Для работы с отдельным воркспейсом из CLI можно передать:

```powershell
# Windows
repultion.exe --workspace file:///path/to/project
```

```bash
# Linux
./repultion --workspace file:///path/to/project
```

## Проверки качества

Перед отправкой изменений выполните из корня репозитория:

```powershell
# Rust
cargo test --locked --manifest-path rust/Cargo.toml
cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings

# Flutter / Dart
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
```

Проверку снимка зависимостей Nix запустите в Bash. Для сравнения снимка нужны `yq` v4 и `jq`.

```bash
diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)
```

Если в релизной сборке под Windows добавлялись или менялись иконки Material, перед `flutter build windows` удалите кэш `build/flutter_assets`, чтобы `--tree-shake-icons` пересобрал шрифт иконок.
