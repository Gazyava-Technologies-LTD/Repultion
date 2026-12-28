<div align="center">

<img src="docs/images/repultion.svg" width="88" alt="Repultion">

# Repultion

[English](README.md) · **Русский** · [Latviešu](README.lv.md)

**Настольный клиент Antigravity для Windows и Linux.**

Общайтесь с агентом, проверяйте изменения и запускайте тесты в одном окне. Repultion Cluster позволяет распределить задачу между несколькими аккаунтами.

[![Flutter](https://img.shields.io/badge/Flutter-3.50-02569B?logo=flutter&logoColor=white)](pubspec.lock)
[![Dart](https://img.shields.io/badge/Dart-3.14-0175C2?logo=dart&logoColor=white)](pubspec.lock)
[![Rust](https://img.shields.io/badge/Rust-1.89%2B-b65c30?logo=rust&logoColor=white)](rust/Cargo.toml)
[![UI](https://img.shields.io/badge/Material_3-Expressive-65558F)](lib/ui/design/design.dart)
[![Protocol](https://img.shields.io/badge/ConnectRPC-HTTP%2FHTTPS-14786b)](#архитектура)

[Релизы](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest) · [Быстрый старт](#быстрый-старт) · [Gentoo](#gentoo) · [Nix](#nix-и-nixos) · [Первый сеанс](#первый-сеанс) · [Возможности](#возможности) · [Снимки экрана](#снимки-экрана) · [Горячие клавиши](#горячие-клавиши) · [Разработка](#разработка) · [Документация](#документация)

<img src="docs/images/review-dark.png" width="100%" alt="Тёмная тема Repultion. Рядом с обсуждением поиска в проекте Atlas показаны предложенное исправление и регрессионный тест.">

<sub>Проверяйте изменения по фрагментам, сохраняя диалог перед глазами.</sub>

</div>

## Быстрый старт

Repultion запускает официальный `language_server` Antigravity на вашем компьютере. Подойдёт уже установленный Antigravity. Совместимый сервер также можно установить из Repultion при первом запуске.

### Скачать релиз

Скачайте [последний релиз](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest). В Windows запустите установщик или полностью распакуйте переносной архив. Храните исполняемый файл, библиотеки и каталог данных вместе. Сервер устанавливается отдельно.

| Платформа | Файл | Запуск |
| --- | --- | --- |
| Windows x64 (установщик) | `Repultion-windows-x64-setup.exe` | Меню «Пуск» или ярлык на рабочем столе |
| Windows x64 (переносная версия) | `Repultion-windows-x64.zip` | `repultion.exe` |
| Linux x64 (Ubuntu 24.04 или совместимая система) | `Repultion-linux-x64.tar.gz` | `./repultion` |

- **Windows** — для операций Git установите [Git for Windows](https://git-scm.com/downloads/win). Если не хватает среды выполнения MSVC, установите [Visual C++ Redistributable для x64](https://aka.ms/vs/17/release/vc_redist.x64.exe).
- **Ubuntu 24.04** — установите библиотеки и Git командой `sudo apt install libgtk-3-0t64 libgles2 libxi6 git`. В [пакет Nix](flake.nix) Git включён через `extraWrapProgramArgs`, а `libglvnd` для OpenGL через `runtimeDependencies`.
  - Для отдельных функций нужны дополнительные программы.
    - **В пакет Nix входят** `xdg-utils` (`xdg-open` открывает ссылки и файлы), `wl-clipboard` для Wayland и `xclip` для X11 (вставка изображений и файлов по `Ctrl+V`), `gnutar` и `bzip2` для распаковки `sherpa-onnx` и голосовых моделей, а также `libpulseaudio` и `alsa-lib` для записи с микрофона.
    - **Системные резервные утилиты** вне `flake.nix` — `pw-record` (`pipewire-bin`), `parec` / `pactl` (`pulseaudio-utils`) и `arecord` (`alsa-utils`).

Каждый релиз содержит `SHA256SUMS`. Проверьте скачанный файл командой `Get-FileHash` в PowerShell или `sha256sum --check --ignore-missing SHA256SUMS` в Linux.

### Gentoo

Установите `dev-util/repultion-bin` из [оверлея Portage](tool/gentoo/README.ru.md). В инструкции описаны локальная установка из репозитория и синхронизация с ZIP-архивом новых релизов.

### Nix и NixOS

На `x86_64-linux` включите в Nix функции `nix-command` и `flakes`. Запустите Repultion прямо из GitHub без клонирования репозитория.

```sh
nix run github:Gazyava-Technologies-LTD/Repultion
```

Эта команда использует ветку `main`. Для конкретного релиза укажите тег, например `nix run github:Gazyava-Technologies-LTD/Repultion/v0.1.9`. [Flake](flake.nix) собирает приложение Flutter и библиотеку Rust из исходников, поэтому первый запуск может занять время.

**Установите для своего пользователя**, чтобы команда `repultion` была доступна в оболочке.

```sh
nix profile install github:Gazyava-Technologies-LTD/Repultion
repultion
```

Для обновления выполните `nix profile upgrade --refresh Repultion`. Если установлено несколько копий, уточните имя через `nix profile list`.

<details>
<summary>Установка через системный flake NixOS</summary>

Добавьте Repultion во входные зависимости системного `flake.nix`.

```nix
inputs.repultion.url = "github:Gazyava-Technologies-LTD/Repultion";
```

Включите `repultion` в аргументы `outputs` (например, `{ nixpkgs, repultion, ... }:`). Добавьте этот модуль в список `modules` для вашего хоста.

```nix
{ environment.systemPackages = [ repultion.packages.x86_64-linux.default ]; }
```

В каталоге системного flake замените `my-host` именем своей конфигурации и выполните `sudo nixos-rebuild switch --flake .#my-host`. Для обновления выполните `nix flake update repultion` и пересоберите систему.

</details>

**Из локальной копии** также можно собрать пакет или открыть оболочку разработки.

```sh
nix run .           # Собрать и запустить Repultion
nix build .         # Создать ./result/bin/repultion
nix develop         # Открыть оболочку разработки Flutter и Rust
```

В NixOS отдельно установленному `language_server` Antigravity может понадобиться [nix-ld](https://wiki.nixos.org/wiki/Nix-ld). Совместимый исполняемый файл можно выбрать в **Settings → Application → Language Server**.

### Сборка в Windows

Установите [Git](https://git-scm.com/downloads), [Flutter](https://docs.flutter.dev/platform-integration/windows/setup), [Rust](https://rustup.rs/) и Visual Studio с набором **Desktop development with C++**. [Сборка релизов](.github/workflows/release.yml) использует Flutter 3.50.3.

Выполните эти команды в PowerShell с доступом к репозиторию.

```powershell
git clone https://github.com/Gazyava-Technologies-LTD/Repultion.git
cd Repultion
rustup toolchain install stable-x86_64-pc-windows-msvc
cargo +stable-x86_64-pc-windows-msvc build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter build windows --release --no-pub
.\build\windows\x64\runner\Release\repultion.exe
```

Сначала соберите Rust, чтобы [CMake](windows/CMakeLists.txt) скопировал `agy_core.dll` рядом с исполняемым файлом. При переносе приложения сохраняйте весь каталог `Release`.

<details>
<summary>Сборка для разработки в Linux (macOS не поддерживается)</summary>

**macOS не поддерживается.** CI собирает и тестирует версии для Windows и Linux. Экспериментальная заготовка для macOS не сопровождается. В `.app` отсутствует `libagy_core.dylib`, разрешения App Sandbox и микрофона не настроены.

Установите инструменты Flutter для рабочего стола [Linux](https://docs.flutter.dev/platform-integration/linux/setup) и стабильный Rust. В Debian и Ubuntu нужны также заголовки GTK 3, X11 и Xi (`libgtk-3-dev`, `libx11-dev`, `libxi-dev`).

Из корня репозитория выполните следующие команды.

```sh
cargo build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter run -d linux --no-pub
```

При запуске из корня репозитория [загрузчик FFI](lib/core/agy_ffi.dart) ищет `libagy_core.so` в `rust/target/release`.

</details>

## Первый сеанс

По умолчанию интерфейс на английском. Для перехода на русский или латышский выберите **Settings → General → Display language → Русский** (или **Latviešu**). Язык распознавания речи задаётся отдельно. Ниже указаны английские названия элементов управления.

1. Откройте **Settings → Application → Language Server**. Если сервер уже запущен, перейдите к шагу 3.
2. Если сервер настроен, нажмите **Start**. Иначе сначала выберите сервер, затем нажмите **Start**.
   - **Существующий сервер.** Укажите исполняемый файл через **Binary path → Select binary**.
   - **Новый сервер.** В Windows сначала установите 7-Zip командой `winget install 7zip.7zip`. Нажмите **Check updates**, выберите версию и нажмите **Install v…**. Если видна кнопка **Load packages**, нажмите её первой. Для установленной версии используйте **Switch to v…**.
3. Откройте карточку аккаунта в настройках и нажмите **Sign in**. В **General → Permissions** выберите действия, требующие подтверждения.
4. Нажмите **Create New Project** рядом с **Projects**, выберите папку и начните диалог.

**Check updates** управляет сервером Antigravity. Для обновления Repultion откройте **Settings → Application → Version & Updates**, нажмите **Check for updates** и затем **Update** для установленных или переносных сборок Windows и переносной сборки Linux. Для Nix, установки из пакета или каталога только для чтения используйте [пакетный менеджер](#nix-и-nixos) или скачайте [последний релиз](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest).

Начните с запроса, который легко проверить по коду.

> Найди обработчик результатов поиска. Объясни, что произойдёт, если два запроса завершатся в обратном порядке, и напиши регрессионный тест.

Откройте **Review**, чтобы проверить изменения. Нажмите <kbd>Ctrl</kbd> + <kbd>J</kbd> для открытия терминала, выберите **New**, если нет сеанса, и запустите тест.

## Возможности

| Задача | Как выполнить |
| --- | --- |
| Задать контекст | Введите `@` для добавления файлов, папок или символов. Используйте `@git` для контекста репозитория и `@terminal` для вывода терминала. |
| Спланировать изменения | Выберите **Planning** или **Fast** в поле ввода либо начните с `/plan`. Следите за шагами и текущей задачей, раскрывайте вызовы инструментов и результаты команд. |
| Продиктовать запрос | Нажмите микрофон рядом с **Send** в основном или дополнительном чате. `Esc` отменяет запись. Настройте локальные модели `sherpa-onnx` или совместимый с OpenAI API в **Settings → General → Voice Input**. |
| Сменить аккаунт | Откройте переключатель внизу слева. У каждого профиля Google свои данные входа и, если доступно, указан тариф. |
| Распределить задачу | В переключателе откройте **Account Cluster**. **Auto-Split** делит работу автоматически, **Custom** позволяет распределить её вручную, **Broadcast** отправляет один запрос всем. |
| Ограничить доступ к файлам | Выберите **Read-Only**, изолируйте изменения в Git **Worktrees** или используйте общую область **Shared**. Проверяйте запросы разрешений и результаты каждого аккаунта. |
| Создать проект | Выберите **This Computer** для локальных папок или **Remote** для облачного проекта. |
| Выбрать среду чата | В **Settings → Environment → New conversations run on** выберите **This Computer** или **Cloud**. |
| Задать побочный вопрос | `/btw` открывает второй чат со своим полем ввода и выбором модели. |
| Работать с длинным диалогом | Используйте поиск, `/compact` для сводки или экспорт в Markdown. |
| Проверить изменения | Сравнивайте текст или изображения, комментируйте строки, принимайте или откатывайте отдельный фрагмент либо весь файл. |
| Работать с файлами | В **Files** раскрывайте папки, ищите по имени или содержимому, переходите к определениям и правьте код рядом с чатом. Здесь же можно просматривать Markdown и блокноты. |
| Работать с Git | Добавляйте изменения в индекс, переключайте ветки, управляйте отложенными изменениями и рабочими деревьями, просматривайте последние коммиты. |
| Расширить рабочую область | Настройте серверы MCP, навыки и рабочие процессы. |
| Проверить приложение Android | Для Device Hub добавьте `adb` из Android SDK Platform-Tools в `PATH`. Для Compose Preview установите `android-cli` и проверьте доступность `android preview render`. |

В **Settings → General → Input Box** выберите **Queue** или **Send Immediately** для последующих сообщений. До отправки их можно менять и отменять. Очередь и несохранённые изменения хранятся в памяти. Перед закрытием сохраните файлы и дождитесь отправки сообщений.

## Снимки экрана

**Files** · Откройте дерево каталогов и проверьте изменения рядом с чатом.

![Дерево проекта Atlas и файл search.dart в редакторе в тёмной теме](docs/images/files-dark.png)

**Settings** · Выберите компоновку и настройте доступ к файлам, командам и сети.

![Общие настройки, выбор компоновки, изоляция терминала и разрешения](docs/images/settings-dark.png)

<sub>Снимки интерфейса Flutter с демонстрационным проектом и имитацией ответов агента.</sub>

## Горячие клавиши

| Сочетание | Действие |
| --- | --- |
| `Ctrl+K` | Открыть палитру команд |
| `Ctrl+N` | Начать диалог |
| `Ctrl+Shift+N` | Открыть текущую рабочую область в новом окне |
| `Ctrl+F` | Искать в чате или активном редакторе |
| `Ctrl+S` | Сохранить файл |
| `Ctrl+B` | Показать или скрыть боковую панель, если хватает ширины |
| <kbd>Ctrl</kbd> + <kbd>&#92;</kbd> | Показать или скрыть инспектор |
| `Ctrl+Shift+O` | Переключить обзор рабочей области |
| `Ctrl+J` | Показать или скрыть терминал |
| `Ctrl+,` | Открыть или закрыть настройки |
| `Esc` | Закрыть настройки |
| `Enter` / `Shift+Enter` | Отправить сообщение / вставить перенос строки при стандартных настройках |

Если в **Settings → General → Input Box → Send message** выбран **Ctrl+Enter**, отправляйте сообщения через `Ctrl+Enter`, а новую строку вставляйте через `Enter`.

Рабочую область можно открыть прямо из каталога релиза.

```powershell
.\repultion.exe --workspace "file:///C:/Projects/atlas"
```

Параметр `--new-window` открывает второе окно. Профиль может быть активен только в одном окне. Для уже открытого аккаунта при запуске сервера появляется сообщение `Account is open in another Repultion window`.

В Windows при закрытии окна Repultion продолжает работу в трее. Нажмите значок для восстановления окна или щёлкните правой кнопкой и выберите **Quit Repultion**, чтобы сохранить состояние и выйти.

## Архитектура

```text
Интерфейс Flutter
        │  dart:ffi
        ▼
agy_core · Rust / Tokio
        │  ConnectRPC по HTTP / HTTPS (автоопределение)
        ▼
Antigravity language_server · localhost
```

[Flutter](lib/ui) отображает чат, код, диаграммы и изменения. [Контроллер Dart](lib/core/agy_controller.dart) отслеживает диалоги и состояние редактора. [Ядро Rust](rust/src) запускает и контролирует процесс сервера, передаёт ответы RPC и потоковые события во Flutter.

Связь с сервером локальная. Для входа и удалённых моделей нужен доступ к сети.

## Разработка

[Рабочий процесс релизов](.github/workflows/release.yml) проверяет запросы на слияние и собирает пакеты Windows, Linux и Nix. Успешная сборка последнего коммита `main` публикует оба архива, установщик Inno Setup, оверлей Gentoo (`repultion-gentoo.zip`) и суммы SHA-256. Серия начинается с `v0.3`. Каждый следующий тег увеличивает последнее число в `v0.3.x` на единицу. Не перезапускайте старые сборки `main`. Они сохраняют опубликованные релизы и пропускают публикацию, если `main` продвинулась или коммит уже включён в более новый тег.

После изменения `pubspec.lock` обновите снимок зависимостей Nix через [yq v4](https://github.com/mikefarah/yq).

```sh
yq -o=json '.' pubspec.lock > nix/pubspec.lock.json
```

Установите зависимости и запустите проверки из корня репозитория.

```sh
cargo test --locked --manifest-path rust/Cargo.toml
cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings
flutter analyze --no-pub
flutter test --no-pub
```

## Документация

| Руководство | Содержание |
| --- | --- |
| [Разработка](docs/DEVELOPMENT.md) | Инструменты, сборка и отладка |
| [Архитектура](docs/ARCHITECTURE.md) | FFI, жизненный цикл сервера, потоки и профили |
| [Участие в разработке](CONTRIBUTING.md) | Правила проекта и проверка перед отправкой изменений |

<div align="center">
<sub>Лицензия Repultion — <a href="LICENSE">GPL-3.0</a>. Проект использует <a href="https://flutter.dev/">Flutter</a> и <a href="https://www.rust-lang.org/">Rust</a>.</sub>
</div>
