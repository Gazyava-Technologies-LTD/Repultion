[English](CONTRIBUTING.en.md) · **Русский** · [Latviešu](CONTRIBUTING.lv.md)

# Участие в разработке Repultion

Спасибо за интерес к проекту! Ниже собраны базовые правила для контрибьюторов организации.

## Перед началом работы

1. Ознакомьтесь с [архитектурой](docs/ARCHITECTURE.md) и [инструкцией по сборке](docs/DEVELOPMENT.md).
2. Убедитесь, что `lib/ui/theme.dart` и `lib/ui/design/` используются как основа палитры и компонентов (`DynamicSchemeVariant.tonalSpot`), а изменения UI соответствуют компоновке Antigravity без лишнего визуального шума.
3. Не модифицируйте внешние бинарники в папке установки Antigravity и не добавляйте в индекс Git локальные файлы (`backend/`, `language_server*`). Единственное существующее исключение — экспериментальный переключатель **Region fix (experimental)** (`rust/src/region_fix.rs`): в текущей реализации он изменяет выбранный x86-64 бинарник (`language_server.exe` / `language_server`) на месте с сохранением одной резервной копии в `alpha_gate_backup.json` (изменение механизма на отдельную копию ещё не внедрено). Не расширяйте это поведение без отдельного согласования.

## Чеклист перед Pull Request

- [ ] `cargo test --locked --manifest-path rust/Cargo.toml` проходит полностью.
- [ ] `cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings` проходит без предупреждений.
- [ ] `flutter pub get --enforce-lockfile` проходит без ошибок.
- [ ] `flutter analyze --no-pub` проходит без ошибок и предупреждений.
- [ ] `flutter test --no-pub` проходит полностью, для новой логики добавлены тесты.
- [ ] `diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)` в Bash не показывает различий.
- [ ] В коде, тестах и документации нет жёстко зашитых локальных путей конкретной машины, токенов или секретов.
- [ ] При изменении FFI-контрактов проверены обе стороны (`rust/src/lib.rs` и `lib/core/agy_ffi.dart`).
