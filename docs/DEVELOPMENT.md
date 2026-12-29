[English](DEVELOPMENT.en.md) · **Русский** · [Latviešu](DEVELOPMENT.lv.md)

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
    - `extraWrapProgramArgs`: `git`, `xdg-utils` (`xdg-open` — открытие ссылок и файлов во внешних приложениях), `wl-clipboard` (`wl-paste` для Wayland) и `xclip` (для X11 — вставка изображений и файлов по `Ctrl+V`), `gnutar` (`tar`) и `bzip2` (распаковка архивов);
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

Для работы клиента требуется совместимый бинарник `language_server` (или установленный официальный Antigravity, или скачанный через встроенный менеджер версий в `Settings → Application → Language Server`). Клиент автоматически определяет локальный протокол по логу запуска сервера (`http://` в `language_server >= 2.42.0`, `https://` в более ранних версиях). Начиная с `2.43.0` поддерживаются потоковая диктовка, двусторонний Voice mode (`/voice/ws`), клиентский SSH-туннель и облачные песочницы (`BACKEND_TYPE_REMOTE_AICODE`: ACE on-demand и Capsule).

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

Для проверки английского, латышского и русского интерфейса запустите `flutter test --no-pub test/l10n_test.dart test/ui/localization_test.dart test/ui/layout_sweep_test.dart`. Тесты проверяют покрытие словарей, сохранение языка, поиск по настройкам, подстановку значений и обе темы при разных размерах окна и масштабах текста.

Проверку снимка зависимостей Nix запустите в Bash. Для сравнения снимка нужны `yq` v4 и `jq`.

```bash
diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)
```

Если в релизной сборке под Windows добавлялись или менялись иконки Material, перед `flutter build windows` удалите кэш `build/flutter_assets`, чтобы `--tree-shake-icons` пересобрал шрифт иконок.

## Подпись релизов (`minisign`)

Приватный ключ подписи **не хранится** в репозитории — владелец создаёт его локально и настраивает секреты CI вручную.

1. **Генерация пары ключей** (локально, вне репозитория; нужен классический Ed25519 — на `minisign 0.12+` обязательно укажите `-E`):
   ```bash
   # minisign 0.12+ (Ed25519):
   minisign -G -E -p repultion.pub -s repultion.key
   # minisign 0.11:
   minisign -G -p repultion.pub -s repultion.key
   ```
   - Задайте надёжный пароль и сохраните `repultion.key` и пароль в офлайн-резервной копии. (Для ключа без пароля используется флаг `-W`, тогда секрет `MINISIGN_PASSWORD` не задаётся, но при компрометации секретов CI ключ окажется незашифрованным.)
   - Файл `repultion.key` ни в коем случае не коммитьте в Git.

2. **Секреты GitHub Actions** (`Settings → Secrets and variables → Actions`):
   - `MINISIGN_SECRET_KEY` — полное содержимое файла `repultion.key` (2 строки: комментарий и base64).
   - `MINISIGN_PASSWORD` — пароль от `repultion.key` (оставьте не заданным, если ключ создан с `-W`).
   - Пока `MINISIGN_SECRET_KEY` не задан, джоба `publish` в `.github/workflows/release.yml` публикует релиз с предупреждением без `SHA256SUMS.minisig`. После настройки секрета джоба автоматически ставит `minisign`, подписывает `SHA256SUMS` и прикладывает `SHA256SUMS.minisig` к релизу.

3. **Настройка публичного ключа в клиенте**:
   - Передайте вторую строку `<base64>` из `repultion.pub` (переносимый однострочный вариант; 2-строчный формат `.pub` также поддерживается):
     ```sh
     flutter build linux --release --no-pub --dart-define=APP_UPDATE_PUBLIC_KEY="<base64-из-2-й-строки-repultion.pub>"
     ```
     (в Bash/sh вторую строку можно получить через `sed -n '2p' repultion.pub`, в PowerShell — через `(Get-Content repultion.pub)[1]`) либо закрепите её в значении `defaultValue` константы `kRepultionUpdatePublicKey` в `lib/core/updates/releases.dart`.
   - При необходимости обновите границу принудительной проверки `kRepultionUpdateSignatureCutoverVersion` (по умолчанию `'0.2.10'`, переопределяется через `--dart-define=APP_UPDATE_SIGNATURE_CUTOVER_VERSION=...`) на первую версию релиза, выпущенную с `SHA256SUMS.minisig`.

4. **Ротация ключа**:
   - Сгенерируйте новую пару ключей (`repultion-next.pub` / `repultion-next.key`).
   - Сначала выпустите промежуточный релиз, подписанный старым ключом, в который уже встроен новый публичный ключ (и, при смене политики, обновлённый cutover).
   - После выхода промежуточного релиза замените `MINISIGN_SECRET_KEY` (и `MINISIGN_PASSWORD`) в GitHub Secrets на новый ключ. Старый ключ держите в резервной копии до миграции пользователей; при компрометации старого ключа смените ключ немедленно и опубликуйте уведомление о ручном обновлении.

5. **Примечание про Authenticode для Windows (`setup.exe`)**:
   - Подпись `minisign` защищает целостность и подлинность `SHA256SUMS` внутри автообновления Repultion, но не заменяет подпись Windows Authenticode для `Repultion-windows-x64-setup.exe` и `repultion.exe`. Чтобы убрать предупреждения SmartScreen при ручной установке, потребуется отдельный сертификат подписи кода (OV/EV или Azure Trusted Signing) и шаг `signtool` в Windows-сборке.

## Gentoo

[Установка и обновление через Portage](../tool/gentoo/README.ru.md). Задание `publish` запускает `bash tool/prepare_gentoo.sh "$TAG" dist` до вычисления контрольных сумм. Скрипт проверяет структуру Linux-архива, обновляет версию ebuild и `Manifest` во временной копии, затем создаёт `dist/repultion-gentoo.zip`. Отдельная ветка не нужна. Для проверки запустите `bash tool/prepare_gentoo_test.sh` и `bash tool/check_doc_links.sh`.
