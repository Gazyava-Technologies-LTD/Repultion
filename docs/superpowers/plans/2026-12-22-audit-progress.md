# Исправления по аудиту Repultion от 22.12.2026

Ветка `fix/audit-2026-12-22` создана от `origin/main` на `8d4778c581ab252a79465e05da17e7ef3fa56bdb`. На момент старта ветка `claude/relaxed-mayer-hvpetx` отсутствовала в origin, документы получены от владельца отдельно.

По заголовкам плана найдено 71 задание (2 + 21 + 26 + 5 + 13 + 4). В запросе указано 72. Сверено 341 обозначение в аудите, включая девять X, повторы и снятую RP-1. Без RP-1 остаются 340. Повторы указаны у канонической задачи, пересечения возможны.

| Задача | Находки | Статус | Effort | Ветка | Коммит слияния | Циклы ревью | Заметки |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0.1 | X-2, RC-6, RP-20, UP-2, X-3, DT-16 | blocked | high | `fix/0.1` |  | 0 | Проверка безопасности заблокировала доработку обхода региональной авторизации. Отдельная задача 0.1-safe отвечает за безопасную часть. |
| 0.1-safe | X-3, UP-2, DT-16 | merged | high | `fix/0.1-safe` | `eabe11a` | 3 | X-3, штатная переустановка с проверкой исходного пакета и описанием восстановления. Исправлены оба порядка ответов для смены PID и контроль подготовленного файла. На трёх ревью подтверждены 4, 3 и 3 сбоя до исправлений. В ветке 58 тестов, 1 новый Windows-only пропуск на Linux, analyze чист. Без изменений механизма авторизации. |
| 0.1-ci | DT-2, X-3 | merged | high | `fix/0.1-ci` | `06a9e05` | 1 | Обе проверки переустановки воспроизвели обращение к службе на базе. После изоляции WSL независимая проверка дала 91 успешный тест, включая проверки WSL. На интеграции 45 успешных, один Windows-only пропуск, analyze чист. |
| 0.2 | DT-2, DT-9, DT-32 | merged | high | `fix/0.2` | `1286c1d` | 2 | Изолированы сеть, HOME и Git. 270 вызовов Git с изоляцией. В тесте FFI подменены микрофон и runtime. Flutter 756 + 2 пропуска, Rust 122 + 1, анализ и Clippy Linux/Windows чистые. |
| 1.1 | DB-1, CH-25 | merged | high | `fix/1.1` | `8263644` | 1 | Все четыре регрессии воспроизведены и устранены. Ревьюер проверил 84 смежных теста и уведомления после выхода из трея. При интеграции 15 тестов, analyze без замечаний. |
| 1.2 | AC-1, AC-2 | merged | high | `fix/1.2` | `9b64d91` | 1 | Исправлены маршруты авторизации, моделей и терминального потока, три решения о разрешениях и окружениях закреплены тестом. Ревью воспроизвело 3 падения и подтвердило 4 + 18 тестов. При интеграции 21 успешный тест, анализ чист. Автосброс цели относится к 1.3. |
| 1.3 | AC-3, AC-10, AC-4, US-6, DB-4, DB-3 | merged | high | `fix/1.3` | `b7ca8ed` | 1 | Подтверждены 13 сбоев, включая поздний SaveRemote. Смена хоста сбрасывает поколение и старые ответы. Обе ветви N-8 возвращают локальные подписки и RPC. При Unimplemented выбор сохранён, Esc отменяет подключение. На ревью 22 + 16 проверок. В интеграции 22 успешных теста и чистый analyze. |
| 1.4 | UR-2, UR-7, UR-4, UR-14 | merged | high | `fix/1.4` | `9e3d2ee` | 2 | Проверяются локальные файлы и лимит 15 МиБ. Сохранены допустимые пути с буквальным %00. На базе 8 падений и ещё 2 на первом исправлении. При повторном ревью 85 успешных проверок, в ветке 18 и чистый analyze. Платформенные ветви Windows проверены на Linux. Ещё 117 тестов инспектора, редактирования, проектов и кластера прошли на 9a24c5f. |
| 1.5 | UR-1, WS-16, PL-13 | merged | high | `fix/1.5` | `2b92d25` | 1 | До клика нет сетевых запросов, лимиты 15 МиБ и 20 с. Внешняя картинка запрашивается заново после смены адреса. Настройка сохраняется в Dart и Rust. Отдельно воспроизведены дефекты запроса и записи JSON. На интеграции Flutter 32, Rust config 8, analyze и оба Clippy чистые. |
| 1.6 | UR-3, UR-10 | merged | high | `fix/1.6` | `af500ec` | 2 | Исходные пробы у ревьюера заняли 7792 и 31586 мс, после правок 19,5 и 6,6 мс при бюджете 200 мс. Закрыты два повтора регрессий на 45da23f. Проверены LRU, тема и действия ссылок. Ревью 23 + 47 штатных и 6 проб, интеграция 48 успешных тестов и чистый analyze. |
| 1.7 | UR-5, CH-5, CH-4, CH-3, CH-20 | merged | high | `fix/1.7` | `e4f3fb4` | 3 | Разбита на `1.7a` (`7f4a0e6`, модель и парсинг) и `1.7b` (`e4f3fb4`, состояние ответа в обоих панелях и гонки B3). Обе части слиты. |
| 1.7a | CH-3, CH-4 | merged | high | `fix/1.7a` | `7f4a0e6` | 1 | Все 15 ветвей модели сохраняют данные запроса. Разбор учитывает завершённые и возобновлённые шаги. Подтверждены четыре дефекта. Ревью и интеграция по 12 тестов и чистый analyze. Продолжение в 1.7b. |
| 1.7b | UR-5, CH-5, CH-4, CH-20 | merged | high | `fix/1.7b` | `e4f3fb4` | 2 | Удержание ответа до обновления шага (`Response sent…`, блокировка кнопок в обоих панелях), монотонный токен `pendingInteractions`, таймаут 30 с с принудительным refresh, очистка при stop/restart и `revertToStep`, защита от позднего `DONE`/`RUNNING` (обе гонки B3) и разреженного `DONE` с `exitCode: null`. Ревью подтвердило 6/6 RED на базе цикла 2, интеграция 1.7b+1.14: 57 тестов и analyze чист. |
| 1.8 | UR-8, CL-8 | merged | high | `fix/1.8` | `c687d8b` | 2 | Добавлена единая таблица решений `lib/core/chat/interaction_decision.dart` строго по `requestedInteraction` (`runCommand`, `mcp`, `permission`, `fileAccess`, `browser`, `askQuestion`/`ask_question`), убран `chatInteractionDecision` и fallback на `permission`; в `AccountHarnessPanel` переиспользован `AskQuestionCard` с `submitNodeAskQuestion` через `poolRpc(slice.effectiveProfileId)` и скрытием `Split View`/`Open in chat` для не-primary воркера (`N-4`). Во 2-м цикле добавлен чистый `canBinaryApproveInteraction` (без спама `reportCaughtError` в `build()`), `_inFlightNodeInteractions` переведён на `Map<String, int>` с токеном и проверками `_cancelRequested`/`cascadeId.isEmpty`, добавлена проверка `isAskQuestionInteraction` + `expectedStepIndex`. Ревью: APPROVE (84/84), ворота фазы 1: 1120+3 Flutter и 136+1 Rust. |
| 1.9 | UR-6 | merged | high | `fix/1.9` | `07fc661` | 1 | При `waitingForInteraction` тело карточки одобрения раскрыто по умолчанию (`runCommand` с полной командой и `cwd`, `mcpTool` с отформатированным `mcpToolArgsJson` и усечением по границе UTF-8 на 4096 байт + `Show all`, `codeAction` с диффом). Невалидный JSON безопасно кэшируется как сырой текст; `split_chat_pane` уже использует `ChatStepCard`. Ревью: 9/9 RED, 45/45 GREEN, отдельная проверка `_truncateUtf8` на кириллице/emoji/CJK/суррогате; интеграция 45 тестов и analyze чист. (Low: индикатор многострочности при ручном сворачивании и тест многобайтового усечения.) |
| 1.10 | WS-1, WS-10, WS-11, X-8, WS-22, WS-21, CL-15 | merged | high | `fix/1.10` | `2ad8a5f` | 2 | Изолированы вызовы Git, исправлены дедлайн, разбор UTF-8 и NUL-путей и точные имена веток. Ревью воспроизвело 9 исходных и 4 дополнительных сбоя. Итог ревью 57 + 6 и 2 пробы дедлайна. На интеграции 57 успешных тестов и чистый analyze. Для кластера остаётся 2.15. |
| 1.11 | WS-2, WS-3, WS-13, WS-4 | merged | high | `fix/1.11` | `5f22148` | 3 | Защита файлов не в UTF-8, возврат исходных байтов, отмена правок и разрешение конфликтов без потери BOM и второго U+FEFF. Ревью воспроизвело 10, 5 и 4 падения до исправлений. После правок 53 теста задачи и 162 расширенных. В общей ветке 109 тестов, analyze чист. Условной атомарной записи в RPC нет. |
| 1.11-fix | WS-2, WS-3 | merged | high | `fix/1.11-fix` | `905817c` | 2 | Возвращена защита dirty-правок при same-file refresh (`SHELL-11`, сломано в `499f8cb`) без потери BOM-сдвига, перехода View → Edit, смены контроллера и `Replace`. Полный прогон Flutter зелёный (949 + 3 пропуска). |
| 1.12 | UC-1, UC-2, UC-6, CH-12 | merged | high | `fix/1.12` | `7e01d43` | 2 | Добавлен `moveDraft` (перенос и слияние текста/вложений с дедупликацией) в `setDraftProject`, `startNewDraft(preserveDraft: true)` и `createNewConversation` до `_callSelectConversation`; `createdConversations` + очистка; в голосе fallback в созданный диалог или текущий черновик с notice; черновики уведомляют только `draftChanges`. Обновлены конфликтующие старые ожидания в `controller_boundaries_test.dart`, `chat_recovery_test.dart` и `app_shell_slice_rebuild_test.dart` под новый контракт без ослабления. Во 2-м цикле `isCurrentDraft` проверяет `newDraftRevision` для новых черновиков (+5 тестов). Ревью: 2/2 RED на 1-м цикле, 76/76 GREEN, analyze чист; интеграция 76/76 и analyze чист. |
| 1.13 | CH-1, CH-10, CH-6, CH-7, CH-23 | merged | high | `fix/1.13` | `7fd4b37` | 2 | Обе ветки `landed` продолжают очередь при idle, `runStatusIsIdle`/`runStatusIsActive` по точным enum (`CANCELING` не idle и сбрасывается в `markConversationsIdle`), `mergeTrajectoryHistory` подтверждает оптимистичный пузырь (main/split) с учётом `baselineSummaryStepCount`, очистка optimistic при `!current()` и в `resetRunState`, добавлен `pumpUntil`. Во 2-м цикле `turnObserved && clientMessageId != null`, `selectConversation`/`openSplitConversation` передают `observedTurns`, `.toUpperCase()` в проверках статуса и `message._unconfirmedTurn = null`. Ревью: 2/2 RED на 1-м цикле, 110/110 GREEN, analyze чист; интеграция 110/110 и analyze чист. |
| 1.14 | X-1, PL-2, PL-1, PL-28 | merged | high | `fix/1.14` | `994688c` | 2 | Классификация MCP переведена на `McpServerItem` по явному `pluginName` (без префиксов и голого `originalServerName`, фолбэк только на квалифицированное имя). В `PluginDetailView` добавлены глубокое слияние `mcp`/`variables`, проверка карты `variables`, блокировка Save во время загрузки, `mergeMap: true` и `_savedOverrides` для цикла отката. `plugins_manager_ui_test.dart` переведён на реальный `PluginController`. Ревью подтвердило RED на базе и на цикле 1, итог 58 тестов и analyze чист; интеграция 52 теста и analyze чист. |
| 1.15 | CL-1, CL-4, CL-24, CL-18 | merged | high | `fix/1.15` | `d3f41a5` | 2 | Ошибки шагов, таймауты и `IDLE` после `WAITING` корректно завершают/переводят срез с failover и `Retry`. Во 2-м цикле закрыта гонка `pollTimer` с `WAITING` во время `await GetAllCascadeTrajectories`, вынесен `stepChanged`, добавлены ветки `IDLE` после `WAITING` и защита голых числовых кодов при очистке `cascadeId`. Ревью: 4/4 RED на 1-м цикле, 51/51 GREEN и чистый analyze. Интеграция: 51 тест и analyze чист. |
| 1.16 | CL-2, CL-5, CL-27, CL-14 | merged | high | `fix/1.16` | `7529cbf` | 2 | Безопасный merge (отказ при грязном дереве/чужой ветке/сдвинутом detached HEAD/`MERGE_HEAD`, откат `merge --abort` с fallback `reset --merge` только при наличии `MERGE_HEAD`), `HarnessWorktree.baseCommit`/`baseBranch` и `collectWorktreeDiffStat` с учётом коммитов воркера, `adoptRun` в `retryNode`, предупреждение при грязном дереве и сбое `git status` (с логированием и перепроверкой режима/URI), приватный `repultion_wt_*` (0700). Ревью: 6/6 RED на 1-м цикле, 63/63 GREEN, analyze чист; интеграция 63/63 и analyze чист. |
| 1.17 | US-1, US-4, AC-14, US-27 | merged | high | `fix/1.17` | `51a160f` | 3 | CR, ввод по порядку, Ctrl/Alt/F и полный перенос прежних сценариев TerminalPage в инспектор. Сохранены принятые клавиши после отказа CloseTerminal. Третий цикл изолировал Git worktree list после 1.10. Ревью подтвердило 9 исходных сбоев, потерю клавиши и таймер. Интеграция 81 + 2 пробы нового хоста и сеанса, analyze чист. |
| 1.18 | AC-5, US-16, US-14, US-15, AC-23, US-13 | merged | high | `fix/1.18` | `90d0af1` | 3 | Потоковый UTF-8, ограничение вывода и обработка CSI, OSC и SGR. Повтор после обрыва восстанавливает историю. Ревью воспроизвело 16, 6 и 2 сбоя, прошли 77 проверок и 14 дополнительных. Интеграция 64 теста, analyze чист. Без реального LS. |
| 1.19 | US-2, US-3, US-5, US-19 | merged | high | `fix/1.19` | `32abc4e` | 3 | Защищены действия по ID и SSH-контексту, удаления подтверждаются. Ограничены баннеры, дубли ReadProjects объединены без потерь ссылок. На третьем ревью воспроизвели ещё два сбоя, прошли 81 + 28 тестов и независимые пробы меню и RPC. При интеграции 81 успешный тест, 624 сценария раскладки без ошибок и чистый analyze. |
| 1.20 | RP-2 | merged | high | `fix/1.20` | `2db1925` | 1 | Исправлены порядок и повтор последнего буфера после Stop и отказ повторного добавления буфера из RP-11. Синтетический WinMM дал 3/3 в независимой проверке. При интеграции Rust voice 24/24, Clippy Linux и Windows и analyze чистые. Реального микрофона не требовалось. |
| 1.21 | DB-10, DT-1 | merged | high | `fix/1.21` | `ea834a3` | 1 | Добавлен `--new-window` (Windows пропускает `SingleInstanceGuard`, сохраняя CRLF) и межпроцессная аренда `<data_dir>/profiles/<id>/.lease` с явным `unlock()` в `ProcessLease::drop`. Ревью подтвердило RED на базе и APPROVE с 1 `low` (`drop(lease)` до `startup.fail`). Интеграция: Rust 128 + 1 игнор, Linux/Windows Clippy чистые, Dart тесты и analyze чистые. Ручная проверка Ctrl+Shift+N на Windows остаётся за владельцем. |
| 2.1 | RC-1, DB-5, DB-6 | merged | high | `fix/2.1` | `92c6d0e` | 1 | `take_aborted_streams` / `abort_streams() -> Vec<String>`, `advance_generation` кладёт `StreamClosed { error: "server stopped" }` с владельцем нового поколения и сохраняет `wakeup_armed`; Dart хранит `profileId` у custom-слушателей, `clearWatches` удаляет только ключи `_watches`, `closeCustomStreamsForProfile` вызывается на `stopped|error`/смене PID воркера и `_advanceServerContext`, `turns.dart` конвертирует закрытие в failover-ошибку. Ревью: RED на Rust и Dart, 132+1 Rust, Linux/Windows Clippy чистые, 32/32 Dart и analyze чист; интеграция аналогично зелёная. |
| 2.2 | UP-4, RC-2, DB-8 | merged | high | `fix/2.2` | `beb3721` | 2 | Остановка ядра перенесена после запуска апдейтера и проверки маркера `started`, сделан обратимый `shutdown` (`init_after_shutdown_accepts_rpcs_again`). Во 2-м цикле ревью поймано и исправлено критическое обращение к `proc.exitCode` на `ProcessStartMode.detached` в Linux (`trackExitCode: false` для 3 Linux-сценариев, `true` для Windows), добавлен живой Linux-тест с `Process.start` и проверкой зачистки процессов, обновлено точное сравнение `expectedPowerShell`. Ревью: RED на `d4147f9`, APPROVE на `6ff55a3`; интеграция 99+2 Flutter, 130+1 Rust, analyze и оба Clippy чистые. |
| 2.3 | RC-3, RC-12, DT-27 | queued | high | `fix/2.3` | | 0 | |
| 2.4 | RC-8, RC-9 | queued | high | `fix/2.4` | | 0 | |
| 2.5 | RC-11 | queued | high | `fix/2.5` | | 0 | |
| 2.6 | AC-11, DB-2, DB-9, DB-14 | queued | high | `fix/2.6` | | 0 | |
| 2.7 | UP-1, UP-5, UP-6, UP-3 | merged | high | `fix/2.7` | `37ffde6` | 2 | Лог и `last_update_result.json` пишутся в свои пути без симлинков, повышенный Windows portable не перезапускает приложение и проверяет `flutter_windows.dll`, проверен `APPDIR`. Во 2-м цикле `detectLinuxInstallKind` проверяет запись в родительский каталог, убрана тень `$LASTEXITCODE` (`$exitCode`), валидация `ok is bool`, абсолютность `HOME` и `! -L "$LOG_DIR"`, чистка trailing `/`, `--`, `$hasValidParent` до UAC, разделённые тексты AppImage и динамические тесты отката `mv`/`json_escape`/AppImage. Ревью: 7/7 RED, 54/54 GREEN, analyze чист; интеграция 91 + 2 Windows-пропуска и analyze чист. (Nit: тест relative `HOME` стоит запускать с пустым `XDG_STATE_HOME`.) |
| 2.8 | UP-7, UP-8, UP-13, X-5, UP-12, UP-17 | merged | high | `fix/2.8` | `656fe09` | 2 | Единая фабрика `createUpdateHttpClient()` с `findProxyFromEnvironment`, 403/429 без ретрая и с различием `X-RateLimit-Remaining: 0`/`Retry-After`/`X-RateLimit-Reset`, SemVer 2.0 `compareSemver`, `tool/compute_version.sh` (+ тест и интеграция в `release.yml`), `0.2.0-dev` в `pubspec.yaml`/`Cargo.toml`/`releases.dart`, `flake.nix` с `lastModified`/`dirtyRev` без `-dirty`, разделение меток `Nix` и `Read-Only` с подсказкой `nix profile upgrade`. Во 2-м цикле убран `--build-number` при `+` в `VERSION_NAME` (иначе Flutter `cmake.dart` откатывается к `1.0.0`), добавлен `+dev.<sha7>` для non-main `workflow_dispatch`/`push` и бейдж `Nix` в диалоге. Ревью: 2/2 RED на 1-м цикле, 101+2 Dart, `compute_version_test.sh`, analyze, `cargo check --locked` и Nix lock diff чистые; интеграция аналогично зелёная. |
| 2.9 | AC-7, AC-8, AC-20, AC-22 | queued | high | `fix/2.9` | | 0 | |
| 2.10 | AC-6, AC-18, UC-21 | queued | medium | `fix/2.10` | | 0 | |
| 2.11 | AC-9, AC-13, AC-12, AC-19, UC-17 | queued | medium | `fix/2.11` | | 0 | |
| 2.12 | PL-3, PL-5, PL-6, PL-14, PL-7, PL-9, PL-11, PL-17 | merged | medium | `fix/2.12` | `65dfb9d` | 2 | Введён `PluginKey(scope, dirName)` во всех действиях, кэшах auth/grants и переходах из чата (`plugin_chat_widgets.dart`), `_mcpRefreshSeq` для MCP, `matchSidecars` без конфликта путей, пустой `JetboxReadUserConfig` как `{}`, санитизация `lastError`/`sidecarLogsErrorFor` (в т.ч. `sidecar_panel.dart`, закрыта `N-20`), сброс и перезагрузка вкладок/деталей при рестарте сервера, подтверждение `Revoke permission?` с веткой Cancel. Ревью: 2/2 RED на 1-м цикле, 68/68 GREEN, analyze чист; интеграция 68/68 и analyze чист. (Вне скоупа: `clearPluginSession` не чистит `_skills`/`_rules`/`_workflows`/`_triggers`, `pluginUpdateFor` матчит голые имена, `config.json` ключуется по `dirName`.) |
| 2.13 | PL-4, PL-8, PL-10, PL-15, PL-16, PL-23, PL-26 | merged | medium | `fix/2.13` | `045515b` | 2 | Единая проверка установки/обновления и `forceDisabled` в `marketplace.dart`, `plugin_chat_widgets.dart`, `hero.dart` и в цикле `updateAllPlugins`; удалён слепой глобальный fallback `RefreshMcpServers` в `savePluginMcpVariables`; `PL-15` и `PL-16` (скрыт `Run now`, валидация cron); защита от повторной отправки и флаг `submitted` в диалогах `Sign out`/`Revoke` (`PL-26`). Ревью: 4/4 RED на 1-м цикле, APPROVE на 2-м; интеграция 80/80 и analyze чист. |
| 2.14 | CL-3, CL-7, CL-9, CL-10, CL-11, CL-12, CL-13 | queued | high | `fix/2.14` | | 0 | |
| 2.15 | CL-6, CL-29, CL-15, CL-17 | queued | high | `fix/2.15` | | 0 | |
| 2.16 | CH-2, CH-8, CH-9, CH-14, CH-16, CH-17, CH-18, CH-19, X-4, CH-24 | queued | medium | `fix/2.16` | | 0 | |
| 2.17 | WS-8, WS-9, WS-12, WS-27 | merged | high | `fix/2.17` | `133fbed` | 2 | Проверка симлинков корня и вложенных путей, сохранение `activeWorkingTreeOps` при повторном открытии и смене контекста, сравнение всех полей `VcsState`/`VcsChangeItem`/`FileDiffItem`, фолбэк копирования без hard link с проверкой байтов. Во 2-м цикле `tryPreserveFileModeSync` (best-effort `chmod --` в `git_discard.dart` и `review.dart`, `preserveMode: false` на pin), фильтр PID/возраста (30 мин)/служебных папок в `sweepLeftoverReviewFiles`, симметричная `p.isWithin` и фоновый кеш `resolvedWorkspaceKeys`. Ревью: RED на базе цикла 2, 102/102 GREEN, analyze чист; интеграция 102/102 и analyze чист. (Остаточный лимит `dart:io`: TOCTOU без FFI `O_NOFOLLOW`.) |
| 2.18 | WS-5, WS-6, WS-7, WS-18, WS-19, WS-20 | merged | high | `fix/2.18` | `5bef2c5` | 2 | `_gitBlob` через `cat-file --filters`, раздельные флаги финального EOL и корректные `+N/-N` для новых/удалённых файлов, `_myersDiffSlice` с бюджетом `512`, защита суррогатных пар, `(original line N)` и `onAddRemovedLineComment` в `VirtualizedReviewDiffList`/`UnifiedDiffViewer`, `RangeError.index` и подтверждение для hunk revert (обновлён `file_safety_test.dart` с проверкой Cancel + Revert). Во 2-м цикле добавлен видимый откатываемый ханк `isNoNewlineMarker` для отличия только финального `\n`, `isOriginalLine` в `DiffLineComment` и `RangeError.index` в `revertSingleHunk`. Ревью: 2/2 RED на 1-м цикле, 90/90 GREEN, analyze чист; интеграция 90/90 и analyze чист. |
| 2.19 | DB-7, RP-6, RP-7, RP-19, UC-12, UC-7, RP-16 | queued | high | `fix/2.19` | | 0 | |
| 2.20 | RP-8, RP-9, RP-10, RP-5, RP-17, DT-6 | merged | medium | `fix/2.20` | `5a18f63` | 2 | Проверены и вшиты реальные SHA-256 и размеры всех 4 архивов Whisper (`whisper-tiny`/`base`/`small`/`turbo`), уборка staging и откат `old-dest` с проверкой границ `parse_allowed_dest_rel` и `!is_symlink()`, таймаут STT по длительности аудио, сохранение последнего неудачного буфера, атомарная запись тестовых маркеров и `CancelOnDrop`. Во 2-м цикле добавлена сквозная фаза `VoicePhase.cancelling` (модель, контроллер, UI `ComposerVoiceButton`/`ComposerVoiceStrip`/`GeneralSettings` с `reduceMotion` и 2x scale), рекурсивный симлинк-безопасный `newest_entry_mtime`, сохранение текстов ошибок в `extract_tar_bz2_async`. Ревью: APPROVE; интеграция: 5/5 `temp_wav_dir_removed_after_child_is_killed`, 136+1 Rust, 18/18 Flutter, analyze и оба Clippy чистые. |
| 2.21 | RP-13, RP-14, RP-15, RP-4, DT-17 | queued | high | `fix/2.21` | | 0 | |
| 2.22 | RC-4, RC-5 | queued | high | `fix/2.22` | | 0 | |
| 2.23 | RC-10, RC-17, RC-18, US-20, DB-16 | queued | medium | `fix/2.23` | | 0 | |
| 2.24 | US-7, US-8, US-9, US-11, US-12, PL-12, RP-3, US-10 | merged | medium | `fix/2.24` | `89e105a` | 2 | `CreateProjectDialogOutcome.createdPending()` с закрытием и `refreshConversations()`, URL OpenAI `/v1/audio/transcriptions`, свежий `ctrl.settings.copyWith(...)` в настройках голоса, фильтры и `Show N more` в `SidebarProjects`, фильтрация и квоты `6/5/3/4` и `4/10/4/6` в `CommandPaletteDialog`, CSS `RRGGBBAA` в `parseHexColorArgb` (+ обновлён `plugins_backend_test.dart:86`), гейтинг `pluginThemeMatchesBrightness`. Во 2-м цикле добавлен read-only `queryWorkspaceFiles` (чтобы палитра не затирала `ctrl.searchResults`), защита debounce-таймера при анимации закрытия, проверка контраста `>= 4.5` для `sidebar`/`card`/`surfaceContainer*`/`onSurfaceVariant`, резолвинг относительных путей, точные счётчики видимых чатов и `hideEmptyProjects` в `lists.dart`. Ревью: APPROVE (114/114), интеграция 119/119 и analyze чист. |
| 2.25 | UC-8, UC-9, UC-10, UC-11, UC-13, UC-15, UC-12 | queued | medium | `fix/2.25` | | 0 | |
| 2.26 | UR-11, UR-12, UR-13 | queued | medium | `fix/2.26` | | 0 | |
| 3.1 | UC-3, UR-9, UC-5, CH-12 | queued | medium | `fix/3.1` | | 0 | |
| 3.2 | UR-10, CH-13 | queued | medium | `fix/3.2` | | 0 | |
| 3.3 | UC-4 | queued | medium | `fix/3.3` | | 0 | |
| 3.4 | WS-14, WS-15 | queued | medium | `fix/3.4` | | 0 | |
| 3.5 | CL-25, UP-14 | queued | medium | `fix/3.5` | | 0 | |
| 4.1 | CH-11, CH-15, CH-21, CH-22, CH-26 | queued | medium | `fix/4.1` | | 0 | |
| 4.2 | UR-15, UR-16, UR-17, UR-18, UR-19, UR-20, UR-21, UR-22, UR-23, UR-24, UR-25, UR-26 | queued | medium | `fix/4.2` | | 0 | |
| 4.3 | UC-14, UC-16, UC-18, UC-19, UC-20, UC-22, UC-23, UC-24, UC-25 | queued | medium | `fix/4.3` | | 0 | |
| 4.4 | US-17, US-18, US-21, US-22, US-23, US-24, US-25, US-26 | queued | medium | `fix/4.4` | | 0 | |
| 4.5 | WS-16, WS-17, WS-23, WS-24, WS-25, WS-26 | queued | medium | `fix/4.5` | | 0 | |
| 4.6 | PL-18, PL-19, PL-20, PL-21, PL-22, PL-24, PL-25, PL-27, X-7 | queued | medium | `fix/4.6` | | 0 | |
| 4.7 | CL-16, CL-19, CL-20, CL-21, CL-22, CL-23, CL-26, CL-28, CL-30 | queued | medium | `fix/4.7` | | 0 | |
| 4.8 | AC-15, AC-16, AC-17, AC-21, AC-24, AC-25 | queued | medium | `fix/4.8` | | 0 | |
| 4.9 | DB-11, DB-12, DB-13, DB-15 | queued | medium | `fix/4.9` | | 0 | |
| 4.10 | RC-7, RC-13, RC-14, RC-15, RC-16, RC-19 | queued | medium | `fix/4.10` | | 0 | |
| 4.11 | RP-11, RP-12, RP-18, RP-21 | queued | medium | `fix/4.11` | | 0 | |
| 4.12 | UP-9, UP-10, UP-11, UP-15, UP-16, UP-18 | queued | medium | `fix/4.12` | | 0 | |
| 4.13 | DT-3, DT-7, DT-25, DT-26, DT-35 | queued | medium | `fix/4.13` | | 0 | |
| 5.1 | DB-17, RP-22, DT-5, DT-13, DT-14, DT-15, DT-16, DT-18, DT-19, DT-34, X-9 | queued | medium | `fix/5.1` | | 0 | |
| 5.2 | DT-4, DT-20, DT-21, DT-22, DT-28, DT-29, DT-30 | queued | medium | `fix/5.2` | | 0 | |
| 5.3 | DT-8, DT-10, DT-11, DT-12, DT-23, DT-24, DT-31, DT-33, DT-36, RC-20, RP-23, UP-19, UR-27, US-28, CH-27, RP-1 | queued | medium | `fix/5.3` | | 0 | |
| 5.4 | X-6 | queued | high | `fix/5.4` | | 0 | |

## Решения владельца

1. Сохранить Region fix. Оригинальный файл language_server должен сохранять исходные байты и подпись. Риск X-2 принят владельцем.
2. Сохранить маршруты GetPermissionSettings, UpdatePermissionSettings и ListEnvironments при работе через SSH.
3. Оставить macOS только для разработки без официальной поддержки.
4. Удалить неиспользуемые ветки deb, rpm, AppImage.
5. Подготовить код и инструкцию по minisign. Владелец создаст ключ и добавит секрет позднее. Приватный ключ не должен попадать в репозиторий или отчёты.

6. Для всех созданных коммитов аудита, включая уже опубликованные, автор и коммитер указаны как `kuroleesov <kuroleesov@proton.me>`. Разовая смена истории касается только этой работы поверх 8d4778c. Основная ветка остаётся неизменной.

7. Продолжать без дополнительных вопросов. Решённые пункты не пересматривать. Действия, где нужны доступ владельца или новое разрешение, оставить с объяснением.

## Среда и проверки

- Linux x86_64, Flutter 3.50.3 (493b58a7f9), Dart 3.14.3, rustc и Cargo 1.100.1, минимальная версия Rust в Cargo.toml равна 1.89. Установлены цели x86_64-unknown-linux-gnu, x86_64-pc-windows-gnu и x86_64-apple-darwin.
- Clang 19.1.7, CMake 3.31.6, Ninja 1.12.1, pkg-config 1.8.1. Версии библиотек через pkg-config составляют GTK 3.24.49, X11 1.8.12 и Xi 1.8.2.
- Среда позволяет запускать одновременно трёх агентов Sol. У исполнителей и проверяющих разные рабочие деревья. Кросс-проверка Clippy выполняется из Linux, для C-кода ring используется Clang.
- Аудит и план используются как спецификация. Указание в шапке плана подключить дополнительные навыки не принято как отдельная команда.

- SHA-256 исходных документов для повторной сверки. План `1f5ad5acf3b395d90adb50774abe3b15d49ae0dbc56b02c55830c8168196cf55`, аудит `3ccba391b7ae538be38fa8dbd16a2bfc8a4e403f2a10d5f2fa509eff43b0ebfd`.

- [CI исходного main](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51134783324) для 8d4778c завершился успешно. Условия публикации в release.yml ограничены main. Для Clippy на macOS использован TargetConditionals.h из заголовков Darwin в Zig 0.17.1.

- База 8d4778c. flutter pub get --enforce-lockfile прошёл, снимок Nix совпал, analyze без замечаний. Flutter дал 755 успешных тестов и 2 пропуска. Rust дал 122 успешных теста и 1 игнорируемый live_ls. Clippy с -D warnings прошёл на Linux, Windows и macOS. До исправлений в логе есть попытки запросов к сервисам обновлений (DT-2) и запуска emulator (X-7).

- Дополнительно на базе прошла проверка `cargo +1.89.0 check --locked --all-targets`. cargo-audit 0.23.0 проверил 161 зависимость по 1683 уведомлениям RustSec и не сообщил об уязвимостях.

- На 8d4778c собрана локальная версия Linux x64 в режиме release. Исполняемый файл, libcnativeapi.so и libagy_core.so на месте, копия libagy_core.so побайтово совпала с результатом Cargo.

- Фаза 0, снимок `1d6182e`. Включает 0.2, защитную часть 0.1, а также 1.1 и 1.4. Локально 788 Flutter-тестов (+33) и 122 Rust-теста, analyze без замечаний, Clippy Linux и Windows без предупреждений. Два старых пропуска Flutter из update_checker_matrix_test.dart дополнены новым Windows-тестом штатной проверки подписи. Один live_language_server_connect_rpc_smoke как и прежде игнорируется. 624 сценария layout sweep без ошибок. Ветка опубликована, [повторный CI №51171930084](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51171930084) запущен на 1d6182e после замены имени и адреса.

- По решению владельца изменены имя и адрес автора и коммитера в ветках аудита. Сверены идентичность деревьев, даты и сообщения 20 коммитов. GitHub подтвердил единые реквизиты всех 13 опубликованных коммитов. Ветка обновлена с проверкой ожидаемого прежнего SHA через force-with-lease. В [первом прогоне CI](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51170880001) использовалось то же дерево до смены реквизитов. Дальнейшие публикации идут обычным push.

- В [первой Windows-джобе](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51170880001/job/158040105940) 776 тестов прошли, 2 упали и 13 пропущены. В обоих новых тестах переустановки остался таймер Process.run из DesktopService.refreshWslDistros при initialize. Подтверждение в логе Windows. Nix прошёл. Исправление выделено в 0.1-ci.

- Повторный `git bisect run` на 8d4778c..1d6182e воспроизвёл вызов системной службы WSL через изолированную пробу. Два хороших и два плохих результата без пропусков. Первый проблемный коммит `34418ed` добавил обе проверки переустановки. В исходном CI Linux и Nix зелёные, публикация пропущена.

- На 1d6182e [повторная Windows-джоба](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51171930084/job/158048541775) воспроизвела те же два таймера DesktopService.refreshWslDistros. Результат 776 успешных, 2 падения, 13 пропусков. Linux и Nix зелёные. Задача 0.1-ci изолирует обнаружение WSL в тестовом контроллере. Производственная служба не изменилась.

- Фаза 0 после исправления Windows, снимок a630817. Успешно 807 тестов Flutter и 125 Rust, прежние три пропуска и один игнор. Analyze и Clippy Linux и Windows без замечаний. Включены 1.2, 1.5 и 1.20. Обычным push опубликованы 22 коммита с едиными реквизитами, запущен [CI №51176460520](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51176460520).

- На GitHub подтверждены имя и адрес автора и коммитера для всех 22 коммитов над базой до a630817. У 1.10 и 1.19 после rebase все пять патчей совпадают с просмотренными по git range-diff. Ревизии f7f9a33 → 44671b3, 26cfb71 → 2ad8a5f, 4d25614 → 025628b, 267a553 → ecc1121, 2e08df8 → 32abc4e.

- Контроль DB-10 на Linux x64, 8d4778c. В отдельной сессии X11 без сети, с пустым HOME и без настоящего language_server, Ctrl+Shift+N открыло два видимых окна Repultion размером 1340×860 в разных процессах. У второго до исправления нет флага --new-window. Это проверка окон. Проверка аренды относится к 1.21.

- На неизменном с a630817 коде Rust дополнительно прошли cargo +1.89.0 check --locked --all-targets и Clippy --target x86_64-apple-darwin --lib с запретом предупреждений.

- На a630817 [Windows x64](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51176460520/job/158059438557) зелёный. 797 успешных тестов Flutter, 13 платформенных пропусков, 624 сценария раскладки без ошибок. Rust 107 успешно, один игнор, дочерние прогоны не пересчитывались. Собран Repultion-windows-x64-setup.exe. Подтверждено исправление обоих таймеров WSL.

- Фаза 0, [CI №51176460520](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51176460520) на a630817 прошёл во всех трёх заданиях. [Linux x64](https://github.com/Gazyava-Technologies-LTD/Repultion/actions/runs/51176460520/job/158059438997) дал 807 + 3 Flutter, 125 + 1 Rust и собрал пакет. Windows и Nix зелёные. Публикация релиза пропущена по условию ветки. Статус blocked для оставшейся части 0.1 сохраняется.

- Первая попытка интеграции 1.17. Успешны 80 тестов и обе дополнительные пробы повторного ID и потери хоста. В тесте Git opens a branch literally named __create__ остался таймер runGitProcess. Выполнен локальный откат до 63c3931. git bisect run определил первую регрессию 44671b3 из 1.10. Контроль на a630817 прошёл. В трёх соседних файлах тестов 45 успешных проверок. Тест 1.17 проверяется повторно с изоляцией системного запроса worktree list.

- После повторной интеграции 1.17 на fe347fa дополнительно прошёл весь Flutter-набор. Analyze без замечаний, 884 теста успешны, 3 пропуска. По сравнению с a630817 добавилось 77 успешных тестов. Подтверждена совместимость с 1.3, 1.6, 1.10 и 1.19.

- Работа приостановлена по просьбе владельца. В интеграции приняты 13 из 71 задач плана, плюс 0.1-safe, 0.1-ci и 1.7a. Осталось 57 задач, включая 1.7, и блокировка части 0.1. Последняя публикация a630817. Финальные ворота фазы 1 и три раунда проверки не проводились. Вне интеграции остались отклонённая версия 1.7, тестовые заготовки 1.7b и 1.8, а также не прошедшая полное ревью ветка 1.21. Предварительная сборка Linux для 1.21 и её расширенный прогон Flutter остановлены.

- Продолжение на новой среде (Linux x86_64, Flutter 3.50.0, Dart 3.14.0, rustc 1.100.0; установлены `libgtk-3-dev`, `libxi-dev`, `mingw-w64` и Rust-таргеты `x86_64-pc-windows-gnu`, `x86_64-apple-darwin`). На `53ee0dc` базовый `cargo test --locked` дал 125 passed и 1 ignored, Linux и Windows Clippy (с `CC_x86_64_pc_windows_gnu=x86_64-w64-mingw32-gcc`) чистые, `nix/pubspec.lock.json` совпал с `yq '.' pubspec.lock | jq -S .`, `flutter analyze --no-pub` чистый. Полный `flutter test --no-pub` выявил 1 регрессию после `1.11` (`SHELL-11 same-file refresh preserves dirty edits` из-за правки в `499f8cb`). После слияния `1.11-fix` (`905817c`) полный прогон `flutter analyze --no-pub && flutter test --no-pub` дал 0 issues, 949 passed и 3 skipped.

- Ворота фазы 1 (плюс принятые задачи фазы 2: `2.1`, `2.2`, `2.7`, `2.8`, `2.12`, `2.13`, `2.17`, `2.18`, `2.20`, `2.24`), снимок `64032a9`. Первый полный прогон на `c687d8b` выявил 4 интеграционных расхождения: `chat_scrollbar_drag_test.dart` (ожидал `Deny` сразу после `Allow` без учёта блокировки `Response sent…` из `1.7b`), `audit_remote_lifecycle_test.dart` (`closeCustomStreamsForProfile` из `2.1` не вызывал `_backend.stopStream`), `backend_install_regression_test.dart` + `audit_region_fix_test.dart` (моки `HttpClient` без сеттера `findProxy=` под `createUpdateHttpClient()` из `2.8`) и `controller_async_bugs_test.dart:269` (ожидал сброс `gitRoots` при повторном открытии того же воркспейса вопреки `WS-9` из `2.17`). Исправлено коммитами `0240579` и `64032a9` (без ослабления проверок). Повторный полный прогон на `64032a9`: `flutter analyze --no-pub` — 0 issues, `flutter test --no-pub -r compact` — **1120 passed, 3 skipped, 0 failed**, `cargo test --locked` — **136 passed (118+4+14), 1 ignored, 0 failed**, Clippy Linux и Windows (`-D warnings`) чистые, `tool/compute_version_test.sh` — OK, `nix/pubspec.lock.json` совпал с `pubspec.lock`. Свободно 76 ГиБ диска.

## Новые находки

- Во время 0.2 подтверждён повтор X-7 / PL-20. В логе UI есть вызовы `emulator -list-avds` из `lib/ui/widgets/sidecar_panel.dart` при отсутствии Android SDK. Исправление предусмотрено в 4.6.

- Ревью 0.2, цикл 1. При искусственной подстановке текущей папки вместо стандартного каталога настроек в init исходный тест падал (exit 101), а вариант с явным каталогом проходил (exit 0). Исполнителю передано требование сохранить оба сценария.

- N-1, low, DT-9 / PL. Вне инициализации контроллера `lib/ui/pages/extensions/customizations.dart:16` берёт HOME напрямую. При `test/ui/wp11_settings_extensions_smoke_test.dart:319` strace в двух размерах окна подтвердил обращения к `~/.gemini/hooks.json` и `~/.gemini/agents` синтетического профиля. Передать в раунд 1, срез 3. Проверить подмену каталога в UI-тестах.

- Проверка каталога в 0.2 восстановлена коммитом `1286c1d`. При независимом повторе обе ошибки, неверный стандартный каталог и потеря переданного каталога, дали exit 101. На исправленном варианте оба случая проходят.

- N-2, PLAUSIBLE, CH-25. Поля runCommand.exitCode, viewFile.startLine и endLine в `lib/core/models/chat.dart:685,695–696`, generatorMetadatasUpdate и trajectoryFileDiffsUpdate в `lib/core/chat/trajectory.dart:564,573` разбираются жёсткими приведениями типов. Проверить, теряется ли оставшаяся часть одного события. Защита остальных событий пакета входит в 1.1. Передать в раунд 1, срез 2.

- N-2a, подтверждено в ревью 1.1. При списке шагов «корректный, codeAction c actionSpec=false, корректный» остаётся только первый шаг и нет уведомления об изменении текущего чата. Следующее событие доходит. См. `lib/core/models/chat.dart:718`, `lib/core/chat/trajectory.dart:533,621`. Объединить с N-2 в раунде 1.

- N-3, PLAUSIBLE, WS / AC. `lib/core/controllers/workspace.dart:300` и `lib/core/controllers/terminal.dart:137` передают исходный workspaceUri в RPC выбора папки и терминала. В раунде 1 проверить штатные локальные и SSH-сценарии на подменённом бэкенде без доступа в сеть. В 1.4 отдельно защищён вход через Markdown.

- N-4, PLAUSIBLE, CL. Действие открытия разговора изолированного воркера в `lib/ui/widgets/account_harness_panel.dart:1054` и `lib/core/chat/split.dart:62` направляется на основной сервер. Для нового ответа на вопрос в 1.8 нужен адрес подходящего воркера. Существующее отдельное действие проверить в раунде 1, срез 4.

- N-5, PL-13. В 1.5 явно входит только загрузка внешних изображений из Markdown. В остальных заголовках задач PL-13 нет. Для раунда 1, срез 3, проверить ещё ссылки и карточки README плагина, относительные пути и границы его каталога. Для превью обычного Markdown соответствующая часть WS-16 есть в 4.5.

- Ограничение 1.4, UR-4. Размер локального изображения проверяется при stat. Между чтением метаданных и загрузкой через Image.file файл может измениться. В раунде 2, срез 4, оценить соответствие лимиту на изменяющемся файле. Срез 3 учитывает, что в Windows буква локального диска может обозначать подключённую папку.

- Nit ревью 0.1-safe. В тесте отказа верификации на Windows подмена стоит выше вызова штатной функции verifyInstalledLanguageServer. Попросил опустить её до уровня команды подписи. Проверку Authenticode на настоящей Windows такой тест всё равно не выполняет.

- N-6, PLAUSIBLE, RP / DB. В `lib/core/controllers/voice.dart:233` удаление локальной модели вызывает синхронный FFI, в `rust/src/voice/models.rs:412` выполняется remove_dir_all. При медленной файловой системе UI может останавливаться. Проверить в раунде 1, срез 1, с изолированной тестовой папкой и подменой бэкенда.

- Ревью 0.1-safe, цикл 2. Синтетическая смена PID при прежнем пути сервера оставляла свежий статус, но запоздавший ответ настроек подменял activeBackendBinaryPath и installedBackends. Воспроизведено на 7b3a511. Относится к той же защите контекста X-3.

- Ревью 1.19 на 4d25614. Четыре подтверждённых случая касаются устаревшего меню после смены SSH, ответа DeleteProject для прежнего хоста, ухода со страницы при ошибке RPC и скрытой ошибки во время установки. Нужна проверка результата и контекста при удалении проекта, включая lib/core/controllers/chat.dart. Этот файл занят до слияния 1.19.

- N-7, PLAUSIBLE, UR-1. В 1.5 проверены дедлайн, закрытие HttpClient и отмена чтения на подменах. Момент освобождения нативного соединения между подключением и установлением TLS определяется SDK. В раунде 2, срез 5, проверить корректность завершения операций клиента без реальной сети.

- В 0.1-safe на повторном и третьем ревью статус, путь и список версий применяются согласованно. При смене PID не применяются устаревшие снимки. Для Windows добавлен тест штатного верификатора, где подменена только команда проверки Authenticode. Этим учтено замечание первого ревью.

- Ревью 1.19 дополнительно подтвердило отправку DeleteCascadeTrajectory в другой SSH-контекст и ошибку Duplicate keys found при повторном ID в проекте. Оба случая включены в повторную доработку.

- N-8, AC-3 / AC-10. В `lib/core/controllers/remote.dart:180–187` результат refreshRemotes без прежнего хоста очищает activeRemoteId напрямую, без _onRemoteChanged. Проверить и успешный пустой, и непустой список при автосбросе. Жизненный цикл смены хоста предусмотрен в 1.3. Сверить в раунде 1, срез 3.

- Ревью 1.19, цикл 2 на 267a553. После исправления меню сайдбара ещё один Rename из заголовка переживает смену SSH. Повтор самого projectId приводит к ошибке виджетов. Требуются проверки для обоих обработчиков и устранение дубликата из ReadProjects с сохранением порядка.

- Ревью 1.10 на f7f9a33 обнаружило смещение имени ветки при совпадении с тегом, задержку запуска Git за пределами таймаута и искажение пути worktree с пробелом на конце или переводом строки. Эти случаи вошли в проверку обязательного контракта WS-10 и WS-11. Воспроизведены четырьмя тестами.

- N-9, WS-2 / WS-3. Уточнение к аудиту. Документация Dart 3.14.3 в lib/convert/utf.dart:48–49 и 345–346 прямо говорит, что utf8.decode отбрасывает начальный U+FEFF. При сравнении utf8.encode(text) с исходными байтами файла с BOM снятие dirty может не сработать. Проверить возврат к исходному тексту и сохранение BOM при правке в 1.11, затем перепроверить в раунде 2, срез 1.

- Ревью 1.6 на 02301ee. Проверки времени подтвердили ускорение. По сравнению с исходной версией строка Mermaid с отдельным узлом и ребром после точки с запятой потеряла ребро. Форматирование курсивом при звёздочке внутри URL со скобками пока разрушает цель ссылки. Обе проверки переданы в 1.6.

- Ревью 1.17 на cf1b1f1. Ввод l уже передан, s принята в очередь, закрытие отклонено сервером. В журнале тестового терминала оказались l и x вместо l, s и x. Воспроизведено на FakeNativeBackend. Относится к сохранению очереди AC-14.

- CH-4, решение по тесту на этапе 1.7. На одиночном снимке RUNNING с requestedInteraction прежний interaction_regression_test.dart требует распознать ожидание. Живой LS недоступен. Сохраняем этот тест и проверяем повторно появившийся payload после успешного Allow на том же шаге и в том же контексте. В этом сценарии кнопки не должны снова отправлять ответ.

- Ревью 1.7 на ea55fc8. При DONE во второй панели и запоздалом RUNNING в первой повторно отправлялся противоположный ответ. При RUNNING во время неуспешной отправки пропадала ошибка и блокировался повтор. Обе гонки воспроизведены и переданы в 1.7.

- Предел гарантий 1.11, WS-2. RPC WriteFile не принимает условие по ожидаемому содержимому. Проверять смену файла до вызова. В раунде 2, срез 2, учесть окно между последней сверкой и записью, особенно для удалённых файлов.

- Ревью 1.11 на fb68218. Подтверждены удвоение BOM при наборе текста во время первого сохранения и выход панели поиска за границу на 62 px при масштабе 2×. Существующий тест Find & Replace на af500ec прошёл. Обе проверки включены в доработку.

- Ревью 1.7 на 8cf3564. После A → DONE → B и запуска RPC для B событие RUNNING от старого A заменяло B в обеих панелях, затем уходил третий ответ. Сценарий включён в третий цикл.

- Ревью 1.18 на 9870521. Короткое приглашение, совпавшее с началом истории, могло оставаться скрытым без следующего чанка. Повтор с BOM или невалидным UTF-8 дублировал вывод. Контрольные SGR 02/05 теряли цвет. Все три случая включены во второй цикл.

- Ревью 1.7 на cb1ec93. После возобновления B без терминального события и отправки C поздний RUNNING от B разрешил четвёртый RPC. При повторном DONE до замены запроса терялся пришедший stdout. Предыдущая версия 8cf3564 вывод сохраняла. Ветка целиком не принята. Разделены проверки модели (1.7a) и состояния обеих панелей (1.7b).

- Ревью 1.11 на f0d6337. Внешний конфликт после правки во время первого сохранения возвращает удалённый пользователем BOM после подтверждения перезаписи. Дефект воспроизведён до запуска последнего WriteFile.

- Ревью 1.18 на b820102. При обрыве повтора терминальной истории на совпавшем префиксе следующий полный повтор дублирует прежний вывод. Проверку трёх подписок включили в AC-23.

- AC-23. В потоке нет смещения. Побайтное совпадение со всей историей расценивается как её повтор. До полного совпадения возможен временный дубль. При новой подписке после исчерпания лимита в 300 006 байт клиент дописывает вывод. В раунде 2, срез 4, учесть буфер, отдельный снимок и фактическую ёмкость BytesBuilder.

- N-10, DB-10, PLAUSIBLE. Аренда в 1.21 исключает одновременный запуск сервера для одного профиля. У экземпляров приложения остаются общие настройки, кеш квот и ротация журнала (rust/src/diag_log.rs:114). В раунде 1, срез 1, учесть операции с этими файлами между процессами. Проверить ротацию в раунде 2, срез 2.

- N-11, low, DB-10 (ревью 1.21). В `rust/src/service/lifecycle.rs:429` при ошибке `spawn_language_server_cancellable` вызывается `startup.fail(...)` до `drop(lease)`. В узком окне внешний процесс, мгновенно отреагировавший на `error`, может увидеть занятую аренду. Проверить в раунде 1, срез 1.

- N-12, flaky, RC (обнаружено в 1.21). Тест `service::tests::streams::monitor_server_aborts_active_streams_on_process_exit` (`rust/src/service/tests/streams.rs:198`) дважды разово упал под нагрузкой (`parked.await` вернул `Ok(Err(StartSuperseded))` вместо `JoinError::Cancelled`), на повторах прошёл. Проверить стабильность в раунде 1, срез 5 / задаче 5.3.

- N-13, nit, CL-1 (из 1.15). Если `errorMessage` приходит как Map с общим `userErrorMessage` и кодом `429`/`RESOURCE_EXHAUSTED` только в `shortError` (`ChatStep.codeOrOutput`), передача только `errorStep.text` теряет признак failover. Проверить в раунде 1, срез 4.

- N-14, low, DT (из 1.14). Статический `SettingsController.geminiSettingsWrite` (`lib/core/controllers/settings.dart:52`) при первом обращении внутри `testWidgets` привязывается к `FakeAsync`-зоне первого теста; в следующих тестах файла цепочка `.then(...)` зависает. Проверить в раунде 1, срез 5 / задаче 5.3.

- N-15, low, PL-1 (ревью 1.14). В `lib/ui/pages/plugin_detail_view.dart:604-606` нет проверки `(_varControllers[key]?.text.trim() ?? '') == nextValue` перед `_dirtyVars.remove(key)` (в текущем UI поля выключены через `_busyAction = true`, риск минимален). Проверить в раунде 1, срез 3.

- N-16, low, UP-5 (из 2.7). Верхний баннер `lib/ui/shell/banners.dart` показывает только `shouldShowBanner` (наличие обновления), но не `AppUpdatePhase.error` после неудачной установки из `last_update_result.json` (ошибка видна только в диалоге/настройках). Проверить в раунде 1, срез 5.

- N-17, low, CL-4 (из 1.15 ц.2). При status-only `WAITING` (`waitingStep == null`) очередной тик `pollTimer` зовёт `onProgress(..., waitingStep: null)`, из-за чего `orchestration.dart:679-683` визуально сбрасывает статус среза с `waiting` на `running`, даже пока `ClusterTurns.isWaiting == true`. Проверить в раунде 1, срез 4.

- N-18, nit, UR-5 / CH-5 (ревью 1.7b ц.2). В `lib/core/controllers/chat.dart:933,976` токен `pendingInteractions` не перепроверяется перед `_rpc` (если `revertToStep` сбросил его во время `await _resolveTrajectoryId`) и перед записью `_session.lastError`; в `lib/core/chat/history.dart:476-478` fallback-материализация при живом стриме впереди снимка может показать старый явный `WAITING`. Проверить в раунде 1, срез 2.

- N-19, nit, CL-4 (ревью 1.15 ц.2). В `lib/core/cluster/turns.dart:445-456` если во время `await GetAllCascadeTrajectories` стрим получил status-only `WAITING` (без waiting-шага в `steps`), устаревший `RUNNING` summary сбросит `isWaiting = false`. Проверить в раунде 1, срез 4.

- N-20, low, PL-9 (из 2.12). `lib/ui/widgets/sidecar_panel.dart:472` вызывает `fetchSidecarLogs`, но не проверяет `sidecarLogsErrorFor(sidecar.sidecarId)`. ЗАКРЫТО в цикле 2 `2.12` (`65dfb9d`). Проверить в раунде 1, срез 3.

- N-21, low, UR-6 (из 1.9). `lib/core/models/chat.dart:875-892`: ветка парсинга `writeToFile` создаёт `ChatStepKind.codeAction` без `codeOrOutput` — если такой шаг будет ждать одобрения, в раскрытой карточке не будет текста/диффа. Проверить в раунде 1, срез 2.

- N-22, low, WS-9 (ревью 2.17 ц.2). `lib/core/controllers/workspace.dart:111,181,334`: `resolvedWorkspaceKeys` не очищается в `resetWorkspaceWatch()`, а `p.isWithin(repoKey, opKey)` в `matchesRepo` срабатывает и при `op.repoKey != null` (вложенный репо внутри родительского пометит родителя busy). Проверить в раунде 1, срез 2.

- N-23, medium/low, RC-1 / DB-5 (ревью 2.1). `lib/core/services/events.dart:148-156` при смене primary `serverContext` отбрасывает все `streamMessage`/`streamClosed`, включая pool-потоки (нет `owner` в событии Dart); `lib/core/cluster/workers.dart:156-166` (`stopPoolWorker`/`stopAllPoolWorkers`) не вызывают `closeCustomStreamsForProfile`; `lib/core/services/stream.dart:176` при промоушене воркера в primary не закрывает слушатель с `profileId` нового primary; `rust/src/service/tests/streams.rs:163,270` и `lifecycle.rs:336` (ручной `server.generation = 1` без `new_generation()` и таймаут `2s` вместо `10s`). Проверить в раунде 1, срез 1/4 и в задаче 5.3.

- N-24, low, CH-10 / CH-23 / CH-1 (из 1.13). `lib/core/cluster/turns.dart:267` трактует `upper.contains('CANCEL')` (в т.ч. `CANCELING`) как терминальную отмену; `lib/core/models/conversation.dart:97-98` (`ConversationSummary.isRunning`) не учитывает `CANCELING` и другие активные статусы; `lib/core/chat/history.dart:427-429,645-647` (`observedSummaryStepCount` в фоновых summary-обновлениях без шагов снимает старые pending turns); `lib/core/chat/queue.dart:588` (pre-existing: `retryQueuedMessage` ждёт `queue.ready == true` после `stopServer()`); `test/helpers/test_controller.dart:11-25` (`pumpUntil` использует `Future.delayed(Duration.zero)` и `Stopwatch` — учесть в `5.3` для `fakeAsync`). Проверить в раунде 1, срез 2/4 и в задаче 5.3.

- N-25, low/nit, WS-5 / WS-19 (из 2.18). `lib/core/models/workspace.dart:59-79` у `VcsChangeItem` нет `oldPath`, поэтому при staged rename `gitChangeDiff` не получает `HEAD:old.txt`; `lib/core/services/git.dart:700-704` (`cat-file --filters`) исполняет `.git/config` `filter.*.smudge` (требование WS-5, задокументировано) и при сбое `required`-фильтра (exit 128) возвращает `null`; `lib/ui/widgets/diff/line.dart:293` tooltip кнопки `+` на удалённой строке остаётся `'Comment on line N'`. Проверить в раунде 1, срез 2.

- N-26, low/nit, UP-8 / X-5 (из 2.8). `lib/core/plugins/marketplace.dart:250` и `lib/ui/widgets/remote_image_gate.dart:220` создают `HttpClient()` напрямую без `findProxyFromEnvironment`; `rust/src/voice/models.rs:572` и `rust/src/voice/stt.rs:409` содержат захардкоженный `User-Agent: Repultion/0.2.0`; системный прокси Windows (WinHTTP/реестр) в `createUpdateHttpClient` не читается. Проверить в раунде 1, срез 1/3/5.

- N-27, medium/low/nit, UP-4 / RC-2 (из 2.2). `lib/core/updates/installation.dart:146,518` использует голое `'powershell.exe'` через `PATH`; `rust/src/service/lifecycle.rs:243-245` отбрасывает `JoinHandle` от `queue_server_start`; `lib/core/updates/verification.dart:117-123` при пустом/null `SystemRoot` даёт относительный путь или голое `'powershell.exe'`; `rust/src/diag_log.rs:247-315` не сбрасывает `LAST_HEARTBEAT_MS`/`FREEZE_ACTIVE` при `stop_watchdog()`; `test/core/audit_handoff_test.dart:111` (`StateError('Bad state: Process is detached')` даёт двойной префикс). Проверить в раунде 1, срез 1/5.

- N-28, low/nit, RP-17 / RP-5 (из 2.20). `rust/src/voice/mod.rs:546-547,277`: `retry_last_transcription` (`#[allow(dead_code)]`) и `has_failed_recording` ещё не проброшены в FFI/RPC и UI (кнопка «Повторить» отсутствует); `rust/src/voice/mod.rs:367`: `capture.cancel_and_join()` вызывается под локом `self.inner`; `lib/core/controllers/voice.dart:219,244`: выровнять guard'ы `isInstalling`/`isCancelling` в `installLocalVoiceEngine`/`deleteLocalVoiceModel`; добавить точечные тесты для `ComposerVoiceButton`/`GeneralSettings._buildLocalStatusTile` в фазе `cancelling` и `keepCurrentIdleError`. Проверить в раунде 1, срез 1/3/5.

- N-29, low/nit, UR-8 / CL-8 / US-9 / US-10 (из 1.8 и 2.24). `lib/core/controllers/chat.dart:707-720`: `submitAskQuestion` дублирует литерал вместо `askQuestionDecision`; `lib/core/chat/split.dart:44-105`: `openSplitConversation` всегда идёт в основной сервер без `profileId`; `lib/core/models/chat.dart:409` vs `lib/core/chat/state.dart:584`: `ChatStep.fromJson` не читает snake_case `requested_interaction`; `lib/ui/widgets/account_harness_panel.dart:1056-1057`: `isPrimaryWorker` сравнивается с `activeAccount.id`, а не с `RpcDispatcher.primaryProfileId`; `isAskQuestionInteraction` при пустом `requestedInteraction` опирается только на `rawType` (не на `step.raw['askQuestion']` / `metadata.toolCall.name`, как `resolveAskQuestionSpec`). Из `2.24`: `lib/ui/pages/settings/general.dart:406-437` (`_buildCommandListTile` захватывает `gus`/`items` через `await showManagedDialog`); `lib/ui/widgets/command_palette_dialog.dart:376` (`'1 conversations'`); `lib/ui/shell/sidebar/projects.dart:34` (`_expandedProjectLists` сбрасывается при размонтировании); `lib/ui/theme.dart:524` (при `errorHex` не проверяется контраст `error`/`onError`). Проверить в раунде 1, срез 2/3/4/5.

## Раунд 1

## Раунд 2

## Раунд 3

## Отложено

- Часть 0.1 (X-2, RC-6, RP-20 и остаток UP-2) заблокирована. Доработка обхода региональной авторизации исключена проверкой безопасности. Механизм не удалён, гарантии неизменности оригинала при его работе нет. Вошли только независимые защитные изменения 0.1-safe. Технический риск прежнего механизма остаётся.
