[English](ARCHITECTURE.en.md) · **Русский** · [Latviešu](ARCHITECTURE.lv.md)

# Архитектура Repultion

## Общая схема

Repultion состоит из двух слоёв, соединённых через C-ABI FFI:

```text
Flutter UI (Dart, Material Design 3 Expressive)
    │
    │  dart:ffi (agy_core) + опрос очереди событий / async RPC
    ▼
Rust Core (rust/src/lib.rs, service/mod.rs, connect.rs, server.rs)
    │
    │  HTTP / HTTPS ConnectRPC v1 + x-codeium-csrf-token (схема по логу порта)
    ▼
language_server (standalone binary, управляется жизненным циклом ядра)
```

## 1. Rust-ядро (`rust/src/`)

- **`server.rs`**: поиск установленного или управляемого `language_server`, запуск процесса с аргументами из `build_ls_args_with_sidecars` (`--standalone --override_ide_name antigravity --subclient_type hub --override_ide_version 2.39.0 --override_user_agent_name antigravity --https_server_port 0 --app_data_dir <app_data_dir> --api_server_url https://generativelanguage.googleapis.com`, где `<app_data_dir>` берётся из профиля, по умолчанию `antigravity`; условный `--enable_sidecars`, который отключается при `disableSidecars`, например для probe-воркеров `poolStartProbeWorkerAsync`; условный `--gemini_dir <~/.gemini>` для изолированных профилей, чтобы чаты, проекты, `brain` и MCP оставались общими). Функция `build_server_env_overrides` / `profile_env_overrides` передаёт `ANTIGRAVITY_SERVER_CSRF_TOKEN` и `AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP=1`, а для изолированных профилей (`resolve_profile_isolation` возвращает `force_file_token_storage = true` и путь `profiles/<folder>/home`) также выставляет `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` (для хранения файла `jetski-standalone-oauth-token`) и направляет `USERPROFILE`, `APPDATA`, `LOCALAPPDATA` (на Windows) или `HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME` (на Unix) в `profiles/<folder>/home` и его подкаталоги. Парсер `parse_listening_endpoint` извлекает одновременно порт и схему (`http://` для `language_server >= 2.42.0` или `https://` для более ранних версий). На Windows при включённой настройке `killOnExitJob` (по умолчанию `true`) дочерний процесс создаётся с `CREATE_SUSPENDED`, привязывается к Win32 Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) и затем возобновляется через `ResumeThread` (отказы привязки пишутся в диагностический лог, а не игнорируются; при отказе ОС или `killOnExitJob = false` завершение дерева процессов не гарантируется). На Linux запускается вспомогательный процесс-супервизор (`linux_supervisor`) с `PR_SET_CHILD_SUBREAPER`, который при закрытии pipe от клиента (EOF) посылает `SIGKILL` группе `language_server` и усыновлённым потомкам (пока супервизор сам жив и не убит извне); при штатной остановке он не перехватывает `SIGTERM` группы сервера, сохраняя 3-секундный graceful shutdown. На macOS при штатной остановке Repultion завершает группу процессов `language_server`, однако при аварийном завершении клиента (в том числе через `SIGKILL`) сервер и его дочерние процессы могут остаться запущенными. Риск безопасности (`RC-15`): `ANTIGRAVITY_SERVER_CSRF_TOKEN` передаётся в `language_server` через переменную окружения (может быть прочитан процессами того же пользователя через `/proc/<pid>/environ` или системные API и унаследован дочерними процессами, если сервер не очищает env); альтернативный канал передачи не проверялся, так как живой бинарник `language_server` в тестовом окружении отсутствует.
- **`connect.rs`**: локальный HTTP/HTTPS клиент ConnectRPC v1 (`ConnectClient::new_with_scheme`). Поддерживает unary JSON (`application/json`) и server-streaming (`application/connect+json` с 5-байтовым фреймингом `[flags:1][len:4 BE]`), проверяет `Content-Type` ответа до разбора JSON/фреймов, чтобы HTML-ответы не вызывали ложный разбор длины фрейма.
- **`ssh_remote.rs`**: клиентский SSH-туннель (`ssh -T -D 127.0.0.1:<socks>` + удалённый `~/.antigravity-hub-server`) для работы с удалёнными хостами без удалённого в `language_server >= 2.43.0` сервиса `exa.remoting.RemotingService`.
- **`service/mod.rs`** создаёт `AgyService` и среду выполнения Tokio. Методы сервиса распределены по модулям, которые работают с одними и теми же блокировками и счётчиками. Точки входа C ABI и управление памятью строк остаются в `lib.rs`.
  - `events.rs` хранит очередь, ограничивает объём событий по подпискам и пробуждает Dart при поступлении данных.
  - `rpc.rs` регистрирует запросы, резервирует место для результатов и отменяет запросы при смене владельца.
  - `lifecycle.rs` запускает, отслеживает и останавливает процессы. При смене поколения сервера старые ответы и подписки теряют силу.
  - `streams.rs` управляет подписками и ждёт освобождения места в очереди. Перед публикацией проверяет поколение подписки.
  - `workers.rs` выбирает сервер по профилю и управляет пулом Repultion Cluster. Тесты этих модулей находятся в `service/tests/`.
- **`region_fix.rs`** определяет состояние экспериментального Region fix у x86-64 версии сервера (Windows PE64 и Linux ELF64, `(*PersonalAuthValidator).Validate` через `gopclntab` с резервным AOB-поиском) и обслуживает изменение файла на месте (`sync_alpha_override_on_disk`). Перед записью обязательно наличие каталога данных; резервные копии сохраняются по каждому пути в `alpha_gate_backup.json` (с обратной совместимостью с прежним однозаписным форматом), поэтому переключение версий не затирает бэкап предыдущего файла.
- **`error.rs`** определяет `CoreError` и `CoreResult` для ошибок жизненного цикла сервера, транспорта, RPC, входных данных, файлового ввода-вывода и JSON.
- **`diag_log.rs`**: персистентное диагностическое логирование с ротацией (2 MiB) и нативный watchdog зависаний UI (`agy-watchdog`, `[UI_FREEZE]` / `[SLOW_FFI]`).
- **`config.rs`**: хранение настроек клиента (`ClientSettings`, включая `plannerMode` для `Planning` / `Fast` и `killOnExitJob`), пути каталогов профилей (`profile_gemini_dir`, `remove_profile_dir`, межопроцессная блокировка `.lease` через `acquire_profile_lease`) и формирование аргументов запуска `language_server` (`build_ls_args` / `build_ls_args_with_sidecars`). Изоляция переменных окружения выполняется в `server.rs`, а синхронизация `userSettings` с `~/.gemini/config/config.json` — в Dart (`lib/core/controllers/settings.dart`).
- **`clipboard.rs`**: чтение медиа из буфера обмена реализовано на Windows (`CF_HDROP`, `PNG`, `CF_DIB`) и Linux (`wl-paste` на Wayland и `xclip` на X11 для `x-special/gnome-copied-files`, `text/uri-list` и `image/png`, `image/jpeg`, `image/webp`, `image/gif`); на macOS не реализовано.
- **`voice/`**: кроссплатформенный голосовой ввод и двусторонний Voice mode (`audio.rs` для захвата 16 kHz mono PCM через `winmm` на Windows, PulseAudio/ALSA/CLI на Linux и `AudioToolbox` на macOS; `stream.rs` для потоковой диктовки через `language_server` с промежуточным превью текста; `live_mode.rs` для двустороннего Voice mode по локальному WebSocket `/voice/ws` с субпротоколом `jetski-voice-proto` и бинарным Protobuf `VoiceClientMessage` / `VoiceServerMessage`; `playback.rs` для воспроизведения 24 kHz PCM16 с мгновенным сбросом буфера по `ClearAudio`; `mod.rs` для `VoiceController`, `VoiceModeController` и глобальных событий `voiceState` / `voiceTranscript` / `voiceModeState`).

## 2. Состояние и модели (`lib/core/`)

### Контроллер и события

`agy_controller.dart` создаёт компоненты и координирует запуск, смену профиля и завершение работы. В начале файла находятся конструктор, `initialize` и `dispose`. В конце собраны зависимости компонентов. Обратные вызовы обращаются к публичным методам, чтобы сохранить переопределения в подклассах.

Публичные методы `AgyController` сгруппированы в `api/` по областям ответственности. Примеси (mixins) делегируют вызовы контроллерам и сервисам. Например, `api/chat.dart` передаёт вызов `setDraftText` в `chat/drafts.dart`, где хранится текст черновика. В `session.dart` определены состояние текущего подключения и группы уведомлений `ChangeSlice` (включая изолированный `ChangeSlice.voice`, который не перестраивает оболочку и корневых подписчиков).

1. `agy_ffi.dart` передаёт команды нативному ядру. `services/rpc.dart` связывает запрос с профилем, контекстом сервера, таймером и ожидающим результатом.
2. `services/events.dart` выбирает интервал опроса и проверяет контекст сервера после получения пакета. При смене сервера он сохраняет ответы RPC, события рабочих процессов и глобальные события голосового ввода (`voiceState`, `voiceTranscript`).
3. `services/stream.dart` проверяет поколение подписки, отбрасывает устаревшие сообщения и восстанавливает подписки после переподключения.
4. Обработчики собирают изменения в общий набор. После обработки пакета `notifications.dart` оповещает подписчиков нужных областей. Основной чат, дополнительный чат и терминал можно слушать отдельно. Пока окно свёрнуто в трей, `services/events.dart` накапливает изменения из опроса событий до восстановления окна; прямые вызовы `_notify` (например, после RPC-запросов) продолжают срабатывать и в трее.

### Где искать реализацию

| Область | Файлы и ответственность |
| --- | --- |
| Модели | `models.dart` экспортирует классы из `models/`. Разбор шагов траектории находится в `chat.dart`, кэш вложений в `attachment.dart`, разбор данных плагинов в `plugin.dart`, состояние голосового ввода в `voice.dart`. |
| Голосовой ввод | `api/voice.dart` и `controllers/voice.dart` управляют потоковой диктовкой (выбор микрофона, язык, отмена по `Esc`, вставка результата в черновик) и двусторонним Voice mode (подключение к `/voice/ws`, воспроизведение, скорость, mute, прерывание). |
| Сервер и профили | `controllers/server.dart` обрабатывает запуск, остановку, смену статуса и повторную загрузку данных после подключения. `controllers/account.dart` управляет входом, профилями и списком моделей. `services/quota.dart` разделяет запросы квот по профилям и адресам электронной почты. |
| Чат | `controllers/chat.dart` координирует выбор диалога и действия пользователя. `chat/state.dart` хранит шаги и кэши обоих чатов. `drafts.dart` хранит черновики, `queue.dart` отслеживает отправку и подтверждение сообщений, `history.dart` загружает историю, `trajectory.dart` применяет потоковые обновления, `split.dart` управляет дополнительным чатом. |
| Файлы и Git | `controllers/workspace.dart` хранит открытые файлы, несохранённые изменения и историю переходов. `services/git.dart` выполняет команды Git, `services/review.dart` сверяет исходное содержимое и применяет изменения. |
| Терминал и рабочий стол | `controllers/terminal.dart` сопоставляет сессии с потоками вывода. `services/desktop.dart` работает с уведомлениями, внешними ссылками, буфером обмена и WSL. `services/tray.dart` следит за состоянием трея (на Windows через `agy_client/tray`) и фокусом окна (на Windows, Linux и macOS через `AppLifecycleListener` в `lib/main.dart`, плюс `WM_ACTIVATE` на Windows), передаёт сигналы активности нативному ядру и управляет условием показа системных уведомлений (`Shell_NotifyIcon` на Windows, `notify-send` на Linux при неактивном/свёрнутом окне). |
| Настройки и расширения | `controllers/settings.dart` упорядочивает запись настроек, синхронизирует `userSettings` с `~/.gemini/config/config.json` (чтение и запись через `Isolate.run`) и следит за внешними изменениями. `controllers/preferences.dart` управляет режимами чата, разрешениями (с синхронизацией на SSH-хост) и облачными окружениями (`BACKEND_TYPE_REMOTE_AICODE`: ACE on-demand и Capsule). `controllers/plugin.dart` управляет установленными плагинами и их конфигурацией. В `plugins/` каталог и установка находятся в `marketplace.dart`, авторизация и разрешения в `access.dart`, работа с серверами и приложениями MCP (включая версии серверов) в `mcp.dart`. |
| Обновления | `app_updater.dart` и `update_checker.dart` экспортируют API из `updates/`. Контроллер приложения в `application.dart` выбирает релиз, запускает загрузку через `transfer.dart` и проверяет подпись `SHA256SUMS.minisig` (в `verification.dart`) и контрольную сумму перед вызовом установщика в `handoff.dart`. Для серверных бинарных файлов используются `discovery.dart`, `verification.dart`, `installer.dart` и `backend.dart`. Сравнение версий вынесено в `version.dart`. |
| Repultion Cluster | `account_harness.dart` экспортирует API из `cluster/`. Оркестратор в `orchestration.dart` использует контракт `ClusterHost` из `host.dart`. Планирование и история запусков находятся в `planning.dart` и `history.dart`. Модуль `nodes.dart` запускает и проверяет узлы из пула `workers.dart`, а `turns.dart` открывает потоки ответов и отменяет запросы. Модуль `run_worktrees.dart` отслеживает рабочие деревья каждого запуска и координирует их создание, слияние и очистку с помощью `worktrees.dart`. |
| Диагностика | `diag_reporter.dart` записывает перехваченные ошибки в `agy_client.log` с подавлением повторов в течение пяти секунд. |

### Проверка и восстановление управляемой версии сервера

Смена установленной версии проверяет исходный `language_server` по правилам платформы. На Windows требуется действительная подпись Authenticode от Google LLC. При отказе проверки управляемой версии или когда её текущий статус показывает изменение на месте без доступной резервной копии, в настройках версий появляется **Reinstall v…**.

Переустановка загружает официальный пакет через штатный установщик. Под блокировкой установки он проверяет извлечённый файл во временном каталоге по правилам платформы и сверяет его SHA-256 с контрольной суммой, вычисленной при подготовке. Только после этого установщик заменяет файлы выбранной версии и сохраняет старые файлы для отката на время замены. Он оставляет соседние версии и пользовательские файлы на месте. Переустановка сохраняет выбор версии и состояние запущенного процесса. Если пакет недоступен либо установщик не может подтвердить управляемый путь или завершить замену, интерфейс показывает ошибку.

### Проверка подписи обновлений клиента (minisign)

Перед установкой обновления контроллер `AppUpdateController` (`lib/core/updates/application.dart`) проверяет подпись манифеста `SHA256SUMS` с помощью `verifyMinisign` (`lib/core/updates/verification.dart`) на чистом Dart (`package:cryptography`):

- **Ключ и формат:** публичный ключ (`kRepultionUpdatePublicKey`, задаётся через `--dart-define=APP_UPDATE_PUBLIC_KEY=...`) принимается в виде 2-строчного `.pub` (`untrusted comment: ...\n<base64>`) или одной строки `<base64>` (ровно 42 байта: префикс `"Ed"` `[0x45, 0x64]`, 8-байтный `keyId` и 32-байтный ключ Ed25519).
- **Файл подписи:** `AppUpdateRelease.fromJson` находит ассет `SHA256SUMS.minisig`, `SHA256SUMS.txt.minisig` или `<sumsAsset.name>.minisig` независимо от порядка ассетов в ответе GitHub Releases API. Парсер строго требует ровно 4 непустые строки (допускаются `\r\n` / `\n` и один завершающий перевод строки), строку 0 с префиксом `untrusted comment: `, строку 1 длиной 74 байта с алгоритмом `"Ed"` (`[0x45, 0x64]`, сырые байты) или `"ED"` (`[0x45, 0x44]`, `BLAKE2b-512` от сырых байт), совпадающий побайтно 8-байтный `keyId`, строку 2 с префиксом `trusted comment: ` и 64-байтную глобальную подпись в строке 3.
- **Двойная проверка над сырыми байтами:** `SHA256SUMS` загружается через `AppUpdateTransfer.getBytes` и проверяется до декодирования UTF-8. Сначала проверяется подпись Ed25519 над точными байтами `SHA256SUMS` (или их `BLAKE2b-512` для `"ED"`), затем — глобальная подпись Ed25519 над `sigBytes || utf8(trustedCommentBody)`. Любая ошибка формата, алгоритма, `keyId` или криптографии возвращает `false` и переводит обновление в `AppUpdatePhase.error` с удалением временного каталога.
- **Политика cutover:** граница задаётся `kRepultionUpdateSignatureCutoverVersion` (по умолчанию `'0.2.10'`, переопределяется через `--dart-define=APP_UPDATE_SIGNATURE_CUTOVER_VERSION=...`). Если публичный ключ задан, то:
  - отсутствие `SHA256SUMS.minisig` при `version >= cutover` или небезопасный (не-HTTPS) URL файла подписи отклоняются **до** загрузки большого ассета;
  - при наличии `SHA256SUMS.minisig` подпись обязательно проверяется для **любой** версии релиза (включая `< cutover`), и невалидная подпись блокирует установку;
  - при отсутствии `SHA256SUMS.minisig` на версии `< cutover` пишется предупреждение `WARN` (`APP_UPDATER_SIGNATURE_MISSING`) и выполняется проверка SHA-256.
  - Если публичный ключ пуст (ключи ещё не настроены владельцем), пишется предупреждение `WARN` (`APP_UPDATER_NO_PUBLIC_KEY`) и обновление проверяется только по SHA-256.

## 3. Интерфейс (`lib/ui/`)

`ClientSettings.uiLanguage` хранит язык интерфейса (`en` по умолчанию, `lv` или `ru`) независимо от `voiceLanguage`. `lib/main.dart` передаёт локаль в `MaterialApp`. Для строк приложения используйте `context.tr` и словари `lib/l10n/lv.dart` и `lib/l10n/ru.dart`. Передавайте имена и пути отдельными параметрами. Текст пользователя, ответы модели и идентификаторы протокола переводить не нужно.

`app_shell.dart` собирает окно из компонентов `shell/`. В `sidebar/` находятся списки, строки проектов и диалогов. `layout.dart` задаёт размеры и переходы панелей, `workspace.dart` связывает рабочие области, `banners.dart` выводит уведомления.

Страницы сохраняют исходные точки входа в `pages/`. В `settings/` находятся разделы настроек (включая `Voice Input` в `general.dart`), навигация, диагностика и функции SSH. В `extensions/` находятся каталог, установленные плагины, MCP, автоматизация, авторизация, разрешения и настройки плагинов. В `chat/input.dart` компонент `ChatComposer` управляет фокусом, вводом и синхронизацией черновика, `chat/voice_controls.dart` отвечает за потоковую диктовку и панель двустороннего Voice mode (`ComposerVoiceModeBar`) рядом с кнопкой отправки (в том числе в `SplitChatPane`), а `design/loading_indicator.dart` рендерит индикатор `Working` в стиле Material Design 3 Expressive. Модуль `candidates.dart` подбирает команды и упоминания, `timeline_index.dart` группирует шаги через общий `buildChatTimelineEntries` и кэширует данные для поиска. Диалоги редактирования и отката находятся в `message_actions.dart`.

- **`app_shell.dart`**: трёхколоночный каркас с плавным перетаскиваемым разделителем на `ValueNotifier` (без лишних перестроек дерева при ресайзе), поиском по проектам и диалогам, модальными настройками и `SplitChatPane` для `/btw`.
- **`chat_page.dart`**: виртуализированная обратная лента, группировка шагов по фазам `update_focus` (`WorkStepsGroupCard` с 1-секундным таймером и живой строкой фокуса без инструментов), дедуплицированные живые карточки планов `update_steps` (с объединением прошлых групп работы и индикатором активного пункта с учётом reduced motion), раскрываемый список `N files changed` для каждого хода, поиск `Ctrl+F`, предпросмотр картинок по клику.
- **`pages/inspector_panel.dart`** сохраняет состояние при переключении вкладок. В `pages/inspector/` модуль `diff_store.dart` ограничивает размер кэша и число одновременных сравнений. Модуль `git_actions.dart` проверяет актуальность рабочей области перед применением результатов команд Git. Файл `previews.dart` отвечает за просмотр изображений, двоичных файлов, Markdown и блокнотов. Библиотека `widgets/code_syntax.dart` экспортирует подсветку из `widgets/code/` и вычисление и отображение изменений из `widgets/diff/`.
  - `Overview`: `Context Window`, быстрая навигация, `Side Questions`, `Background Tasks`, `Goals`, `Artifacts`.
  - `Review`: `VirtualizedReviewDiffList` (один `CustomScrollView` со `SliverList.builder` на файл), фоновый расчёт диффов в `Isolate.run` (`computeUnifiedDiffAsync`) через Patience-якоря и плоский `Int32List` LCS, word-level подсветка, `SelectionArea`, горизонтальный скролл без вложенных `ScrollView`, гранулярный `Accept`/`Revert` по файлам и ханкам, `VisualImageDiffCard`.
  - `Files`: `CodeEditingController` с подсветкой синтаксиса, автоотступами, скобками, `Find & Replace`, полнотекстовым `grep`, поиском символов и Split-просмотром.
  - `Terminal`: `AnsiTerminalView` с разбором SGR-цветов и прямой передачей клавиш в PTY.
  - `Sidecars`: `NativeSidecarsPanel` (Android Device Hub через `adb` / `emulator` и Compose `@Preview` через `android preview render`).
