[English](CONTRIBUTING.en.md) · [Русский](CONTRIBUTING.md) · **Latviešu**

# Līdzdalība Repultion izstrādē

Paldies par līdzdalību! Šie norādījumi attiecas uz visa projekta izmaiņām.

## Pirms darba sākšanas

1. Izlasiet [arhitektūras pārskatu](docs/ARCHITECTURE.lv.md) un [būvēšanas pamācību](docs/DEVELOPMENT.lv.md).
2. Krāsām un komponentiem izmantojiet `lib/ui/theme.dart` un `lib/ui/design/` (`DynamicSchemeVariant.tonalSpot`). Ievērojiet Antigravity izkārtojumu un nepārslogojiet saskarni.
3. Nepievienojiet Git lokālos failus (`backend/`, `language_server*`).

## Pārbaudes pirms izmaiņu pieprasījuma

- [ ] `cargo test --locked --manifest-path rust/Cargo.toml` pabeidz visus testus sekmīgi.
- [ ] `cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings` neizdod brīdinājumus.
- [ ] `flutter pub get --enforce-lockfile` izpildās bez kļūdām.
- [ ] `flutter analyze --no-pub` neatrod kļūdas vai brīdinājumus.
- [ ] `flutter test --no-pub` izpildās sekmīgi, iekļaujot jaunās loģikas testus.
- [ ] Bash komanda `diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)` neuzrāda atšķirības.
- [ ] Kodā, testos un dokumentācijā nav konkrēta datora ceļu, piekļuves pilnvaru vai noslēpumu.
- [ ] Ja mainīta FFI saskarne, pārbaudiet abas puses — `rust/src/lib.rs` un `lib/core/agy_ffi.dart`.
