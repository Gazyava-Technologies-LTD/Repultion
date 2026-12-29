[English](DEVELOPMENT.en.md) · [Русский](DEVELOPMENT.md) · **Latviešu**

# Izstrāde un būvēšana

## Nepieciešamie rīki

Instalējiet [Flutter](https://docs.flutter.dev/get-started/install) (CI izmanto Flutter 3.50.3 un Dart 3.14.3), [Rust](https://rustup.rs/) ar `rustup`, `cargo` un `clippy`, kā arī Git.

### Windows

Izmantojiet Visual Studio 2022 vai Visual Studio Build Tools ar **Desktop development with C++**, ieskaitot MSVC un CMake. Instalējiet Rust rīkus vietējam kodolam.

```powershell
rustup toolchain install stable-x86_64-pc-windows-msvc
```

### Linux

Būvēšanai un testiem Debian vai Ubuntu sistēmā instalējiet `clang cmake ninja-build pkg-config libgtk-3-dev libx11-dev libxi-dev`. Pakotnes `window_manager` izmantotajam `cnativeapi` būvēšanas āķim vajag GTK 3, X11 un Xi galvenes.

Papildu izpildlaika atkarības ir atkarīgas no izmantotajām iespējām.

- [Nix pakotne](../flake.nix) ar `extraWrapProgramArgs` pievieno `git`, `xdg-utils` (`xdg-open` failu un saišu atvēršanai ārējās programmās), `wl-clipboard` (`wl-paste` vidē Wayland), `xclip` (X11 starpliktuve), `gnutar` un `bzip2` (`sherpa-onnx` un runas modeļu izpakošanai). Starpliktuves rīki ļauj ielīmēt attēlus un failus ar `Ctrl+V`.
- `runtimeDependencies` nodrošina `libglvnd` OpenGL vajadzībām un `libpulseaudio` (`libpulse-simple.so.0`) un `alsa-lib` (`libasound.so.2`) mikrofona ierakstam.
- Ārpus flake pieejamās sistēmas rezerves komandas ir `pw-record` (`pipewire`), `parec` / `pactl` (`pulseaudio`) un `arecord` (`alsa-utils`).

macOS netiek atbalstīta. Skatiet [README](../README.lv.md).

### Android palīgprocesi pēc izvēles

**Android ierīču centram** pievienojiet `adb` un `emulator` no Android SDK Platform-Tools un Emulator mainīgajam `PATH`. **Compose priekšskatījumam** tajā vajag arī komandu `android`.

## Būvēšana un palaišana no repozitorija saknes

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

Palaižot no repozitorija saknes, `lib/core/agy_ffi.dart` ielādē `libagy_core.so` no `rust/target/release`.

## Lokālais `language_server`

Izmantojiet saderīgu izpildfailu no oficiālās Antigravity instalācijas vai versiju pārvaldnieka sadaļā **Iestatījumi → Lietotne → Valodas serveris**. Klients nolasa protokolu no palaišanas žurnāla. No versijas 2.42.0 izmanto `http://`, agrākās versijas izmanto `https://`.

Sānjoslas pārslēdzējā pievienoto kontu OAuth pilnvaras glabā atsevišķi failā `profiles/<folder>/home/.gemini/jetski-standalone-oauth-token`. Bloķēšanai izmanto `profiles/<folder>/.lease`. Sarunu vēsturei, projektiem un spraudņiem ir kopīga `--gemini_dir` mape. Profilu pamatmapi nosaka `ProjectDirs::from("dev", "gitveu", "AgyClient").config_dir()` failā `rust/src/config.rs`. Rezerves ceļš ir `~/.agy_client`.

- Windows — `%APPDATA%\gitveu\AgyClient\config`
- Linux — `$XDG_CONFIG_HOME/agyclient` (pēc noklusējuma `~/.config/agyclient`)

Ja ID ir tukšs, satur rakstzīmes ārpus `[A-Za-z0-9_-]` vai ir rezervēts Windows nosaukums (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`), `profile_gemini_dir` pievieno 16 heksadecimālu ciparu FNV-1a 64 bitu sufiksu. Rezultāts ir `<safe_id>-<fnv64>` vai tukšam un rezervētam nosaukumam `profile-<fnv64>`.

Pirmajā palaišanas reizē klients pārbauda standarta instalācijas ceļus un **Iestatījumi → Lietotne → Serveru mape**. Lai atvērtu darbvietu no komandrindas, norādiet tās URI.

```powershell
# Windows
repultion.exe --workspace file:///path/to/project
```

```bash
# Linux
./repultion --workspace file:///path/to/project
```

## Kvalitātes pārbaudes

Pirms izmaiņu iesniegšanas palaidiet pārbaudes repozitorija saknē.

```sh
cargo test --locked --manifest-path rust/Cargo.toml
cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
```

Lai pārbaudītu saskarni angļu, latviešu un krievu valodā, palaidiet `flutter test --no-pub test/l10n_test.dart test/ui/localization_test.dart test/ui/layout_sweep_test.dart`. Testi pārbauda vārdnīcu pilnību, valodas izvēles saglabāšanu, meklēšanu iestatījumos, vērtību ievietošanu tekstā un abus noformējumus dažādos loga izmēros un teksta mērogos.

Salīdziniet Nix momentuzņēmumu vidē Bash, izmantojot `yq` v4 un `jq`.

```bash
diff -u <(yq -o=json '.' pubspec.lock | jq -S .) <(jq -S . nix/pubspec.lock.json)
```

Ja mainījās Material ikonas, pirms `flutter build windows` iztīriet `build/flutter_assets` kešatmiņu, lai `--tree-shake-icons` pārbūvētu laidiena ikonu fontu.

## Laidienu parakstīšana ar minisign

Īpašnieks privāto atslēgu ģenerē lokāli un CI noslēpumus iestata manuāli. Privātās atslēgas datus nedrīkst pievienot Git.

1. **Ģenerējiet atslēgas** ārpus repozitorija (jāizmanto klasiskais Ed25519; versijā `minisign 0.12+` pievienojiet `-E`).

   ```bash
   # minisign 0.12+ (Ed25519):
   minisign -G -E -p repultion.pub -s repultion.key
   # minisign 0.11:
   minisign -G -p repultion.pub -s repultion.key
   ```

   Izvēlieties drošu paroli un saglabājiet tās un `repultion.key` rezerves kopiju bezsaistē. Ar `-W` atslēga nav šifrēta. Ikviens, kurš iegūst CI noslēpumu, to var izmantot uzreiz.

2. **Konfigurējiet GitHub Actions** sadaļā **Settings → Secrets and variables → Actions**. Iestatiet `MINISIGN_SECRET_KEY` uz visu divu rindu `repultion.key` saturu (komentārs un base64). Paroli norādiet `MINISIGN_PASSWORD` vai izlaidiet, ja lietots `-W`. Bez privātās atslēgas `publish` darbplūsmā `.github/workflows/release.yml` brīdina un publicē bez `SHA256SUMS.minisig`. Ja atslēga ir iestatīta, darbplūsma instalē minisign, paraksta `SHA256SUMS` un pievieno parakstu.

3. **Konfigurējiet klientu**, izmantojot `repultion.pub` otro rindu. Der arī divu rindu `.pub` formāts.

   ```sh
   flutter build linux --release --no-pub --dart-define=APP_UPDATE_PUBLIC_KEY="<base64>"
   ```

   Otro rindu nolasa ar `sed -n '2p' repultion.pub` vai PowerShell komandā `(Get-Content repultion.pub)[1]`. Var arī iestatīt `kRepultionUpdatePublicKey` lauku `defaultValue` failā `lib/core/updates/releases.dart`. Vajadzības gadījumā iestatiet `kRepultionUpdateSignatureCutoverVersion` uz pirmo parakstīto versiju (noklusējums `0.2.10`, maināms ar `--dart-define=APP_UPDATE_SIGNATURE_CUTOVER_VERSION=...`).

4. **Atslēgu nomaiņai** ģenerējiet `repultion-next.pub` un `repultion-next.key`. Publicējiet ar veco atslēgu parakstītu starpversiju, kas ietver jauno publisko atslēgu un vajadzības gadījumā jaunu robežversiju. Pēc tam nomainiet abus Actions noslēpumus. Līdz pārejai glabājiet veco atslēgu bezsaistē. Ja tā noplūdusi, nomainiet to tūlīt un informējiet lietotājus par manuālu atjaunināšanu.

5. **Windows Authenticode** darbojas atsevišķi no `SHA256SUMS` minisign pārbaudes. Lai SmartScreen vajadzībām parakstītu `Repultion-windows-x64-setup.exe` un `repultion.exe`, nepieciešams koda parakstīšanas sertifikāts (OV/EV vai Azure Trusted Signing) un `signtool` solis Windows būvē.

## Gentoo

Skatiet [instalēšanu un atjaunināšanu ar Portage](../tool/gentoo/README.lv.md). Pirms laidiena kontrolsummu aprēķināšanas `publish` izpilda `bash tool/prepare_gentoo.sh "$TAG" dist`. Skripts pārbauda Linux arhīva struktūru, pagaidu kopijā atjaunina ebuild versiju un `Manifest`, tad izveido `dist/repultion-gentoo.zip`. Atsevišķs zars nav vajadzīgs. Pakotni un dokumentāciju pārbauda ar `bash tool/prepare_gentoo_test.sh` un `bash tool/check_doc_links.sh`.
