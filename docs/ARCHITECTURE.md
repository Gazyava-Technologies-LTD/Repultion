# Архитектура Repultion

## Общая схема

Repultion состоит из двух слоёв, соединённых через C-ABI FFI:

```text
Flutter UI (Dart, Material Design 3 Expressive / kequi)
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

- **`server.rs`**: поиск установленного или управляемого `language_server`, запуск процесса с `--standalone --override_ide_name antigravity --subclient_type hub --https_server_port 0 --app_data_dir antigravity --enable_sidecars`. Парсер `parse_listening_endpoint` извлекает одновременно порт и схему (`http://` для `language_server >= 2.42.0` или `https://` для более ранних версий). На Windows дочерний процесс привязывается к Win32 Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), на Linux в `pre_exec` на постоянном worker-потоке Tokio устанавливается `PR_SET_PDEATHSIG(SIGKILL)`, чтобы гарантированно завершать сервер при закрытии или падении клиента. На macOS при штатной остановке Repultion завершает группу процессов `language_server`, однако при аварийном завершении клиента (в том числе через `SIGKILL`) сервер и его дочерние процессы могут остаться запущенными, так как защита через `PR_SET_PDEATHSIG` доступна только на Linux.
- **`connect.rs`**: локальный HTTP/HTTPS клиент ConnectRPC v1 (`ConnectClient::new_with_scheme`). Поддерживает unary JSON (`application/json`) и server-streaming (`application/connect+json` с 5-байтовым фреймингом `[flags:1][len:4 BE]`).
- **`service/mod.rs`** создаёт `AgyService` и среду выполнения Tokio. Методы сервиса распределены по модулям, которые работают с одними и теми же блокировками и счётчиками. Точки входа C ABI и управление памятью строк остаются в `lib.rs`.
  - `events.rs` хранит очередь, ограничивает объём событий по подпискам и пробуждает Dart при поступлении данных.
  - `rpc.rs` регистрирует запросы, резервирует место для результатов и отменяет запросы при смене владельца.
  - `lifecycle.rs` запускает, отслеживает и останавливает процессы. При смене поколения сервера старые ответы и подписки теряют силу.
  - `streams.rs` управляет подписками и ждёт освобождения места в очереди. Перед публикацией проверяет поколение подписки.
  - `workers.rs` выбирает сервер по профилю и управляет пулом Repultion Cluster. Тесты этих модулей находятся в `service/tests/`.
- **`diag_log.rs`**: персистентное диагностическое логирование с ротацией (2 MiB) и нативный watchdog зависаний UI (`agy-watchdog`, `[UI_FREEZE]` / `[SLOW_FFI]`).
- **`config.rs`**: хранение настроек клиента (`ClientSettings`, включая `plannerMode` для `Planning` / `Fast`), изоляция профилей аккаунтов (отдельный `USERPROFILE`/`HOME` с `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` для файла `jetski-standalone-oauth-token` при общем `--gemini_dir` для чатов, проектов, MCP и скиллов) и синхронизация `userSettings` с `~/.gemini/config/config.json`.
- **`clipboard.rs`**: чтение медиа из буфера обмена реализовано только на Windows. Для вставки скриншотов и файлов по `Ctrl+V` используются `CF_HDROP`, `PNG` и `CF_DIB`.
- **`voice/`**: кроссплатформенный голосовой ввод без новых внешних зависимостей (`audio.rs` для захвата 16 kHz mono PCM через `winmm` на Windows, PulseAudio/ALSA/CLI на Linux и `AudioToolbox` на macOS; `models.rs` для загрузки и проверки SHA-256 рантайма `sherpa-onnx` и моделей; `stt.rs` для офлайн-распознавания и OpenAI-compatible HTTP API; `mod.rs` для состояния `VoiceController` и глобальных событий `voiceState` / `voiceTranscript`).

## 2. Состояние и модели (`lib/core/`)

### Контроллер и события

`agy_controller.dart` создаёт компоненты и координирует запуск, смену профиля и завершение работы. В начале файла находятся конструктор, `initialize` и `dispose`. В конце собраны зависимости компонентов. Обратные вызовы обращаются к публичным методам, чтобы сохранить переопределения в подклассах.

Публичные методы `AgyController` сгруппированы в `api/` по областям ответственности. Примеси (mixins) делегируют вызовы контроллерам и сервисам. Например, `api/chat.dart` передаёт вызов `setDraftText` в `chat/drafts.dart`, где хранится текст черновика. В `session.dart` определены состояние текущего подключения и группы уведомлений `ChangeSlice` (включая изолированный `ChangeSlice.voice`, который не перестраивает оболочку и корневых подписчиков).

1. `agy_ffi.dart` передаёт команды нативному ядру. `services/rpc.dart` связывает запрос с профилем, контекстом сервера, таймером и ожидающим результатом.
2. `services/events.dart` выбирает интервал опроса и проверяет контекст сервера после получения пакета. При смене сервера он сохраняет ответы RPC, события рабочих процессов и глобальные события голосового ввода (`voiceState`, `voiceTranscript`).
3. `services/stream.dart` проверяет поколение подписки, отбрасывает устаревшие сообщения и восстанавливает подписки после переподключения.
4. Обработчики собирают изменения в общий набор. После обработки пакета `notifications.dart` оповещает подписчиков нужных областей. Основной чат, дополнительный чат и терминал можно слушать отдельно. Пока окно свёрнуто в трей, `services/events.dart` накапливает изменения до восстановления окна.

### Где искать реализацию

| Область | Файлы и ответственность |
| --- | --- |
| Модели | `models.dart` экспортирует классы из `models/`. Разбор шагов траектории находится в `chat.dart`, кэш вложений в `attachment.dart`, разбор данных плагинов в `plugin.dart`, состояние голосового ввода в `voice.dart`. |
| Голосовой ввод | `api/voice.dart` и `controllers/voice.dart` управляют состоянием записи, установкой локального движка, выбором микрофона, отменой по `Esc` и вставкой результата по позиции курсора или в сохранённый черновик. |
| Сервер и профили | `controllers/server.dart` обрабатывает запуск, остановку, смену статуса и повторную загрузку данных после подключения. `controllers/account.dart` управляет входом, профилями и списком моделей. `services/quota.dart` разделяет запросы квот по профилям и адресам электронной почты. |
| Чат | `controllers/chat.dart` координирует выбор диалога и действия пользователя. `chat/state.dart` хранит шаги и кэши обоих чатов. `drafts.dart` хранит черновики, `queue.dart` отслеживает отправку и подтверждение сообщений, `history.dart` загружает историю, `trajectory.dart` применяет потоковые обновления, `split.dart` управляет дополнительным чатом. |
| Файлы и Git | `controllers/workspace.dart` хранит открытые файлы, несохранённые изменения и историю переходов. `services/git.dart` выполняет команды Git, `services/review.dart` сверяет исходное содержимое и применяет изменения. |
| Терминал и рабочий стол | `controllers/terminal.dart` сопоставляет сессии с потоками вывода. `services/desktop.dart` работает с уведомлениями, внешними ссылками, буфером обмена и WSL. `services/tray.dart` следит за состоянием окна в трее и передаёт сигналы активности нативному ядру. |
| Настройки и расширения | `controllers/settings.dart` упорядочивает запись настроек и следит за внешними изменениями. `controllers/preferences.dart` управляет режимами чата, разрешениями и облачными окружениями. `controllers/plugin.dart` управляет установленными плагинами и их конфигурацией. В `plugins/` каталог и установка находятся в `marketplace.dart`, авторизация и разрешения в `access.dart`, работа с серверами и приложениями MCP в `mcp.dart`. |
| Обновления | `app_updater.dart` и `update_checker.dart` экспортируют API из `updates/`. Контроллер приложения в `application.dart` выбирает релиз, запускает загрузку через `transfer.dart` и проверяет контрольную сумму перед вызовом установщика в `handoff.dart`. Для серверных бинарных файлов используются `discovery.dart`, `verification.dart`, `installer.dart` и `backend.dart`. Сравнение версий вынесено в `version.dart`. |
| Repultion Cluster | `account_harness.dart` экспортирует API из `cluster/`. Оркестратор в `orchestration.dart` использует контракт `ClusterHost` из `host.dart`. Планирование и история запусков находятся в `planning.dart` и `history.dart`. Модуль `nodes.dart` запускает и проверяет узлы из пула `workers.dart`, а `turns.dart` открывает потоки ответов и отменяет запросы. Модуль `run_worktrees.dart` отслеживает рабочие деревья каждого запуска и координирует их создание, слияние и очистку с помощью `worktrees.dart`. |
| Диагностика | `diag_reporter.dart` записывает перехваченные ошибки в `agy_client.log` с подавлением повторов в течение пяти секунд. |

## 3. Интерфейс (`lib/ui/`)

`app_shell.dart` собирает окно из компонентов `shell/`. В `sidebar/` находятся списки, строки проектов и диалогов. `layout.dart` задаёт размеры и переходы панелей, `workspace.dart` связывает рабочие области, `banners.dart` выводит уведомления.

Страницы сохраняют исходные точки входа в `pages/`. В `settings/` находятся разделы настроек (включая `Voice Input` в `general.dart`), навигация, диагностика и функции SSH. В `extensions/` находятся каталог, установленные плагины, MCP, автоматизация, авторизация, разрешения и настройки плагинов. В `chat/input.dart` компонент `ChatComposer` управляет фокусом, вводом и синхронизацией черновика, а `chat/voice_controls.dart` отвечает за кнопку микрофона и панель записи рядом с кнопкой отправки (в том числе в `SplitChatPane`). Модуль `candidates.dart` подбирает команды и упоминания, `timeline_index.dart` группирует шаги через общий `buildChatTimelineEntries` и кэширует данные для поиска. Диалоги редактирования и отката находятся в `message_actions.dart`.

- **`app_shell.dart`**: трёхколоночный каркас с плавным перетаскиваемым разделителем на `ValueNotifier` (без лишних перестроек дерева при ресайзе), поиском по проектам и диалогам, модальными настройками и `SplitChatPane` для `/btw`.
- **`chat_page.dart`**: виртуализированная обратная лента, группировка шагов по фазам `update_focus` (`WorkStepsGroupCard` с 1-секундным таймером и живой строкой фокуса без инструментов), дедуплицированные живые карточки планов `update_steps` (с объединением прошлых групп работы и индикатором активного пункта с учётом reduced motion), раскрываемый список `N files changed` для каждого хода, поиск `Ctrl+F`, предпросмотр картинок по клику.
- **`pages/inspector_panel.dart`** сохраняет состояние при переключении вкладок. В `pages/inspector/` модуль `diff_store.dart` ограничивает размер кэша и число одновременных сравнений. Модуль `git_actions.dart` проверяет актуальность рабочей области перед применением результатов команд Git. Файл `previews.dart` отвечает за просмотр изображений, двоичных файлов, Markdown и блокнотов. Библиотека `widgets/code_syntax.dart` экспортирует подсветку из `widgets/code/` и вычисление и отображение изменений из `widgets/diff/`.
  - `Overview`: `Context Window`, быстрая навигация, `Side Questions`, `Background Tasks`, `Goals`, `Artifacts`.
  - `Review`: `VirtualizedReviewDiffList` (один `CustomScrollView` со `SliverList.builder` на файл), фоновый расчёт диффов в `Isolate.run` (`computeUnifiedDiffAsync`) через Patience-якоря и плоский `Int32List` LCS, word-level подсветка, `SelectionArea`, горизонтальный скролл без вложенных `ScrollView`, гранулярный `Accept`/`Revert` по файлам и ханкам, `VisualImageDiffCard`.
  - `Files`: `CodeEditingController` с подсветкой синтаксиса, автоотступами, скобками, `Find & Replace`, полнотекстовым `grep`, поиском символов и Split-просмотром.
  - `Terminal`: `AnsiTerminalView` с разбором SGR-цветов и прямой передачей клавиш в PTY.
  - `Sidecars`: `NativeSidecarsPanel` (Android Device Hub через `adb` / `emulator` и Compose `@Preview` через `android preview render`).
