# Исправления по аудиту Repultion от 22.12.2026

Ветка `fix/audit-2026-12-22` создана от `origin/main` на `8d4778c581ab252a79465e05da17e7ef3fa56bdb`. На момент старта ветка `claude/relaxed-mayer-hvpetx` отсутствовала в origin, документы получены от владельца отдельно.

По заголовкам плана найдено 71 задание (2 + 21 + 26 + 5 + 13 + 4). В запросе указано 72. Сверено 341 обозначение в аудите, включая девять X, повторы и снятую RP-1. Без RP-1 остаются 340. Повторы указаны у канонической задачи, пересечения возможны.

| Задача | Находки | Статус | Effort | Ветка | Коммит слияния | Циклы ревью | Заметки |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0.1 | X-2, RC-6, RP-20, UP-2, X-3, DT-16 | blocked | high | `fix/0.1` |  | 0 | Проверка безопасности заблокировала доработку обхода региональной авторизации. Отдельная задача 0.1-safe отвечает за безопасную часть. |
| 0.1-safe | X-3, UP-2, DT-16 | changes | high | `fix/0.1-safe` |  | 1 | Ревью подтвердило потерю более свежего статуса. Нужна повторная проверка стадии переустановки перед публикацией. |
| 0.2 | DT-2, DT-9, DT-32 | merged | high | `fix/0.2` | `775cfc1` | 2 | Изолированы сеть, HOME и Git. 270 вызовов Git с изоляцией. В тесте FFI подменены микрофон и runtime. Flutter 756 + 2 пропуска, Rust 122 + 1, анализ и Clippy Linux/Windows чистые. |
| 1.1 | DB-1, CH-25 | merged | high | `fix/1.1` | `a084dac` | 1 | Все четыре регрессии воспроизведены и устранены. Ревьюер проверил 84 смежных теста и уведомления после выхода из трея. При интеграции 15 тестов, analyze без замечаний. |
| 1.2 | AC-1, AC-2 | queued | high | `fix/1.2` | | 0 | |
| 1.3 | AC-3, AC-10, AC-4, US-6, DB-4, DB-3 | queued | high | `fix/1.3` | | 0 | |
| 1.4 | UR-2, UR-7, UR-4, UR-14 | merged | high | `fix/1.4` | `2870be2` | 2 | Проверяются локальные файлы и лимит 15 МиБ. Сохранены допустимые пути с буквальным %00. На базе 8 падений и ещё 2 на первом исправлении. При повторном ревью 85 успешных проверок, в ветке 18 и чистый analyze. Платформенные ветви Windows проверены на Linux. |
| 1.5 | UR-1, WS-16, PL-13 | running | high | `fix/1.5` |  | 0 |  |
| 1.6 | UR-3, UR-10 | queued | high | `fix/1.6` | | 0 | |
| 1.7 | UR-5, CH-5, CH-4, CH-3, CH-20 | queued | high | `fix/1.7` | | 0 | |
| 1.8 | UR-8, CL-8 | queued | high | `fix/1.8` |  | 0 | Подтверждена отправка permission вместо fileAccess. Для скрытия неизвестных действий нужен chat_step_card.dart. Продолжить после 1.4 и 1.7. |
| 1.9 | UR-6 | queued | high | `fix/1.9` | | 0 | |
| 1.10 | WS-1, WS-10, WS-11, X-8, WS-22, WS-21, CL-15 | queued | high | `fix/1.10` | | 0 | |
| 1.11 | WS-2, WS-3, WS-13, WS-4 | queued | high | `fix/1.11` | | 0 | |
| 1.12 | UC-1, UC-2, UC-6, CH-12 | queued | high | `fix/1.12` | | 0 | |
| 1.13 | CH-1, CH-10, CH-6, CH-7, CH-23 | queued | high | `fix/1.13` | | 0 | |
| 1.14 | X-1, PL-2, PL-1, PL-28 | queued | high | `fix/1.14` | | 0 | |
| 1.15 | CL-1, CL-4, CL-24, CL-18 | queued | high | `fix/1.15` | | 0 | |
| 1.16 | CL-2, CL-5, CL-27, CL-14 | queued | high | `fix/1.16` | | 0 | |
| 1.17 | US-1, US-4, AC-14, US-27 | queued | high | `fix/1.17` | | 0 | |
| 1.18 | AC-5, US-16, US-14, US-15, AC-23, US-13 | queued | high | `fix/1.18` | | 0 | |
| 1.19 | US-2, US-3, US-5, US-19 | running | high | `fix/1.19` |  | 0 |  |
| 1.20 | RP-2 | queued | high | `fix/1.20` | | 0 | |
| 1.21 | DB-10, DT-1 | queued | high | `fix/1.21` | | 0 | |
| 2.1 | RC-1, DB-5, DB-6 | queued | high | `fix/2.1` | | 0 | |
| 2.2 | UP-4, RC-2, DB-8 | queued | high | `fix/2.2` | | 0 | |
| 2.3 | RC-3, RC-12, DT-27 | queued | high | `fix/2.3` | | 0 | |
| 2.4 | RC-8, RC-9 | queued | high | `fix/2.4` | | 0 | |
| 2.5 | RC-11 | queued | high | `fix/2.5` | | 0 | |
| 2.6 | AC-11, DB-2, DB-9, DB-14 | queued | high | `fix/2.6` | | 0 | |
| 2.7 | UP-1, UP-5, UP-6, UP-3 | queued | high | `fix/2.7` | | 0 | |
| 2.8 | UP-7, UP-8, UP-13, X-5, UP-12, UP-17 | queued | high | `fix/2.8` | | 0 | |
| 2.9 | AC-7, AC-8, AC-20, AC-22 | queued | high | `fix/2.9` | | 0 | |
| 2.10 | AC-6, AC-18, UC-21 | queued | medium | `fix/2.10` | | 0 | |
| 2.11 | AC-9, AC-13, AC-12, AC-19, UC-17 | queued | medium | `fix/2.11` | | 0 | |
| 2.12 | PL-3, PL-5, PL-6, PL-14, PL-7, PL-9, PL-11, PL-17 | queued | medium | `fix/2.12` | | 0 | |
| 2.13 | PL-4, PL-8, PL-10, PL-15, PL-16, PL-23, PL-26 | queued | medium | `fix/2.13` | | 0 | |
| 2.14 | CL-3, CL-7, CL-9, CL-10, CL-11, CL-12, CL-13 | queued | high | `fix/2.14` | | 0 | |
| 2.15 | CL-6, CL-29, CL-15, CL-17 | queued | high | `fix/2.15` | | 0 | |
| 2.16 | CH-2, CH-8, CH-9, CH-14, CH-16, CH-17, CH-18, CH-19, X-4, CH-24 | queued | medium | `fix/2.16` | | 0 | |
| 2.17 | WS-8, WS-9, WS-12, WS-27 | queued | high | `fix/2.17` | | 0 | |
| 2.18 | WS-5, WS-6, WS-7, WS-18, WS-19, WS-20 | queued | high | `fix/2.18` | | 0 | |
| 2.19 | DB-7, RP-6, RP-7, RP-19, UC-12, UC-7, RP-16 | queued | high | `fix/2.19` | | 0 | |
| 2.20 | RP-8, RP-9, RP-10, RP-5, RP-17, DT-6 | queued | medium | `fix/2.20` | | 0 | |
| 2.21 | RP-13, RP-14, RP-15, RP-4, DT-17 | queued | high | `fix/2.21` | | 0 | |
| 2.22 | RC-4, RC-5 | queued | high | `fix/2.22` | | 0 | |
| 2.23 | RC-10, RC-17, RC-18, US-20, DB-16 | queued | medium | `fix/2.23` | | 0 | |
| 2.24 | US-7, US-8, US-9, US-11, US-12, PL-12, RP-3, US-10 | queued | medium | `fix/2.24` | | 0 | |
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

## Новые находки

- Во время 0.2 подтверждён повтор X-7 / PL-20. В логе UI есть вызовы `emulator -list-avds` из `lib/ui/widgets/sidecar_panel.dart` при отсутствии Android SDK. Исправление предусмотрено в 4.6.

- Ревью 0.2, цикл 1. При искусственной подстановке текущей папки вместо стандартного каталога настроек в init исходный тест падал (exit 101), а вариант с явным каталогом проходил (exit 0). Исполнителю передано требование сохранить оба сценария.

- N-1, low, DT-9 / PL. Вне инициализации контроллера `lib/ui/pages/extensions/customizations.dart:16` берёт HOME напрямую. При `test/ui/wp11_settings_extensions_smoke_test.dart:319` strace в двух размерах окна подтвердил обращения к `~/.gemini/hooks.json` и `~/.gemini/agents` синтетического профиля. Передать в раунд 1, срез 3. Проверить подмену каталога в UI-тестах.

- Проверка каталога в 0.2 восстановлена коммитом `775cfc1`. При независимом повторе обе ошибки, неверный стандартный каталог и потеря переданного каталога, дали exit 101. На исправленном варианте оба случая проходят.

- N-2, PLAUSIBLE, CH-25. Поля runCommand.exitCode, viewFile.startLine и endLine в `lib/core/models/chat.dart:685,695–696`, generatorMetadatasUpdate и trajectoryFileDiffsUpdate в `lib/core/chat/trajectory.dart:564,573` разбираются жёсткими приведениями типов. Проверить, теряется ли оставшаяся часть одного события. Защита остальных событий пакета входит в 1.1. Передать в раунд 1, срез 2.

- N-2a, подтверждено в ревью 1.1. При списке шагов «корректный, codeAction c actionSpec=false, корректный» остаётся только первый шаг и нет уведомления об изменении текущего чата. Следующее событие доходит. См. `lib/core/models/chat.dart:718`, `lib/core/chat/trajectory.dart:533,621`. Объединить с N-2 в раунде 1.

- N-3, PLAUSIBLE, WS / AC. `lib/core/controllers/workspace.dart:300` и `lib/core/controllers/terminal.dart:137` передают исходный workspaceUri в RPC выбора папки и терминала. В раунде 1 проверить штатные локальные и SSH-сценарии на подменённом бэкенде без доступа в сеть. В 1.4 отдельно защищён вход через Markdown.

- N-4, PLAUSIBLE, CL. Действие открытия разговора изолированного воркера в `lib/ui/widgets/account_harness_panel.dart:1054` и `lib/core/chat/split.dart:62` направляется на основной сервер. Для нового ответа на вопрос в 1.8 нужен адрес подходящего воркера. Существующее отдельное действие проверить в раунде 1, срез 4.

- N-5, PL-13. В 1.5 явно входит только загрузка внешних изображений из Markdown. В остальных заголовках задач PL-13 нет. Для раунда 1, срез 3, проверить ещё ссылки и карточки README плагина, относительные пути и границы его каталога. Для превью обычного Markdown соответствующая часть WS-16 есть в 4.5.

- Ограничение 1.4, UR-4. Размер локального изображения проверяется при stat. Между чтением метаданных и загрузкой через Image.file файл может измениться. В раунде 2, срез 4, оценить соответствие лимиту на изменяющемся файле. Срез 3 учитывает, что в Windows буква локального диска может обозначать подключённую папку.

- Nit ревью 0.1-safe. В тесте отказа верификации на Windows подмена стоит выше вызова штатной функции verifyInstalledLanguageServer. Попросил опустить её до уровня команды подписи. Проверку Authenticode на настоящей Windows такой тест всё равно не выполняет.

## Раунд 1

## Раунд 2

## Раунд 3

## Отложено
