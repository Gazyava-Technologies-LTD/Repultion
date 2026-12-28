[English](CONTRIBUTING.en.md) · [Русский](CONTRIBUTING.md) · **Latviešu**

# Līdzdalība Repultion izstrādē

Paldies par līdzdalību! Šie norādījumi attiecas uz visa projekta izmaiņām.

## Pirms darba sākšanas

1. Izlasiet [arhitektūras pārskatu](docs/ARCHITECTURE.lv.md) un [būvēšanas pamācību](docs/DEVELOPMENT.lv.md).
2. Krāsām un komponentiem izmantojiet `lib/ui/theme.dart` un `lib/ui/design/` (`DynamicSchemeVariant.tonalSpot`). Ievērojiet Antigravity izkārtojumu un nepārslogojiet saskarni.
3. Nemainiet ārējos izpildfailus Antigravity instalācijas mapē. Nepievienojiet Git lokālos failus (`backend/`, `language_server*`). Vienīgais pašreizējais izņēmums ir **Reģiona labojums (eksperimentāls)** failā `rust/src/region_fix.rs`. Tas atbalsta x86-64 `language_server` bināros failus sistēmā Windows (PE64) un Linux (ELF64), pirms rakstīšanas pieprasa datu mapi un saglabā rezerves kopijas ierakstus pa ceļiem failā `alpha_gate_backup.json`, nepārrakstot citu versiju rezerves kopijas. Pirms šīs darbības paplašināšanas saņemiet atsevišķu piekrišanu.

## Pārbaudes pirms izmaiņu pieprasījuma

- [ ] `cargo test --locked --manifest-path rust/Cargo.toml` pabeidz visus testus sekmīgi.
- [ ] `cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings` neizdod brīdinājumus.
- [ ] `flutter pub get --enforce-lockfile` izpildās bez kļūdām.
- [ ] `flutter analyze --no-pub` neatrod kļūdas vai brīdinājumus.
- [ ] `flutter test --no-pub` izpildās sekmīgi, iekļaujot jaunās loģikas testus.
- [ ] Bash komanda `diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)` neuzrāda atšķirības.
- [ ] Kodā, testos un dokumentācijā nav konkrēta datora ceļu, piekļuves pilnvaru vai noslēpumu.
- [ ] Ja mainīta FFI saskarne, pārbaudiet abas puses — `rust/src/lib.rs` un `lib/core/agy_ffi.dart`.
