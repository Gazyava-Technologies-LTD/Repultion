<div align="center">

<img src="docs/images/repultion.svg" width="88" alt="Repultion">

# Repultion

[English](README.md) · [Русский](README.ru.md) · **Latviešu**

**Antigravity darbvirsmas klients sistēmām Windows un Linux.**

Sarunājieties ar aģentu, pārskatiet izmaiņas un palaidiet testus vienā logā. Repultion Cluster var sadalīt uzdevumu starp vairākiem kontiem.

[![Flutter](https://img.shields.io/badge/Flutter-3.50-02569B?logo=flutter&logoColor=white)](pubspec.lock)
[![Dart](https://img.shields.io/badge/Dart-3.14-0175C2?logo=dart&logoColor=white)](pubspec.lock)
[![Rust](https://img.shields.io/badge/Rust-1.89%2B-b65c30?logo=rust&logoColor=white)](rust/Cargo.toml)
[![UI](https://img.shields.io/badge/Material_3-Expressive-65558F)](lib/ui/design/design.dart)
[![Protocol](https://img.shields.io/badge/ConnectRPC-HTTP%2FHTTPS-14786b)](#arhitektūra)

[Laidieni](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest) · [Darba sākšana](#darba-sākšana) · [Gentoo](#gentoo) · [Nix](#nix-un-nixos) · [Pirmā sesija](#pirmā-sesija) · [Iespējas](#iespējas) · [Ekrānuzņēmumi](#ekrānuzņēmumi) · [Īsinājumtaustiņi](#īsinājumtaustiņi) · [Izstrāde](#izstrāde) · [Dokumentācija](#dokumentācija)

<img src="docs/images/review-dark.png" width="100%" alt="Repultion tumšajā režīmā. Blakus sarunai par meklēšanu projektā Atlas redzams ierosinātais labojums un regresijas tests.">

<sub>Pārskatiet katru izmaiņu fragmentu atsevišķi, paturot sarunu acu priekšā.</sub>

</div>

## Darba sākšana

Repultion jūsu datorā palaiž oficiālo Antigravity `language_server`. Izmantojiet jau instalētu Antigravity vai pirmajā palaišanas reizē instalējiet saderīgu serveri no Repultion.

### Laidiena lejupielāde

Lejupielādējiet [jaunāko laidienu](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest). Sistēmā Windows palaidiet instalētāju vai izpakojiet visu pārnēsājamo arhīvu. Glabājiet izpildfailu, bibliotēkas un datu mapi kopā. Serveris jāinstalē atsevišķi.

| Platforma | Lejupielāde | Palaišana |
| --- | --- | --- |
| Windows x64 (instalētājs) | `Repultion-windows-x64-setup.exe` | Sākuma izvēlne vai darbvirsmas saīsne |
| Windows x64 (pārnēsājamā versija) | `Repultion-windows-x64.zip` | `repultion.exe` |
| Linux x64 (Ubuntu 24.04 vai saderīga sistēma) | `Repultion-linux-x64.tar.gz` | `./repultion` |

- **Windows** — Git darbībām instalējiet [Git for Windows](https://git-scm.com/downloads/win). Ja trūkst MSVC izpildvides, instalējiet [Visual C++ Redistributable x64](https://aka.ms/vs/17/release/vc_redist.x64.exe).
- **Ubuntu 24.04** — izpildiet `sudo apt install libgtk-3-0t64 libgles2 libxi6 git`. [Nix pakotnē](flake.nix) Git pievieno ar `extraWrapProgramArgs`, bet OpenGL bibliotēku `libglvnd` ar `runtimeDependencies`.
  - Atsevišķām iespējām vajadzīgas papildu programmas.
    - **Nix pakotnē** ir `xdg-utils` (saišu un failu atvēršanai ar `xdg-open`), `wl-clipboard` (Wayland) un `xclip` (X11) attēlu un failu ielīmēšanai ar `Ctrl+V`, `gnutar` un `bzip2` runas modeļu un `sherpa-onnx` izpakošanai, kā arī `libpulseaudio` un `alsa-lib` mikrofona ierakstam.
    - **Sistēmas rezerves rīki** ārpus `flake.nix` ir `pw-record` (`pipewire-bin`), `parec` / `pactl` (`pulseaudio-utils`) un `arecord` (`alsa-utils`).

Katrā laidienā ir `SHA256SUMS`. Pārbaudiet lejupielādēto failu ar `Get-FileHash` vidē PowerShell vai `sha256sum --check --ignore-missing SHA256SUMS` sistēmā Linux.

### Gentoo

Instalējiet `dev-util/repultion-bin` no [Portage pārklājuma](tool/gentoo/README.lv.md). Pamācībā aprakstīta gan lokālā kopija, gan sinhronizācija ar jauno laidienu ZIP arhīvu.

### Nix un NixOS

Sistēmā `x86_64-linux` iespējojiet Nix iespējas `nix-command` un `flakes`. Lai palaistu Repultion tieši no GitHub, neklonējot repozitoriju, izpildiet šo komandu.

```sh
nix run github:Gazyava-Technologies-LTD/Repultion
```

Komanda izmanto zaru `main`. Konkrētam laidienam pievienojiet tā birku, piemēram, `nix run github:Gazyava-Technologies-LTD/Repultion/v0.1.9`. [Flake](flake.nix) būvē Flutter lietotni un Rust bibliotēku no pirmkoda, tāpēc pirmā palaišana var aizņemt laiku.

**Instalējiet savam lietotājam**, lai čaulā būtu pieejama komanda `repultion`.

```sh
nix profile install github:Gazyava-Technologies-LTD/Repultion
repultion
```

Lai atjauninātu, izpildiet `nix profile upgrade --refresh Repultion`. Ja instalētas vairākas kopijas, pārbaudiet nosaukumu ar `nix profile list`.

<details>
<summary>Instalēšana ar NixOS sistēmas flake</summary>

Pievienojiet Repultion sistēmas faila `flake.nix` ievadēm.

```nix
inputs.repultion.url = "github:Gazyava-Technologies-LTD/Repultion";
```

Iekļaujiet `repultion` funkcijas `outputs` argumentos (piem., `{ nixpkgs, repultion, ... }:`). Pievienojiet šo moduli datora konfigurācijas sarakstam `modules`.

```nix
{ environment.systemPackages = [ repultion.packages.x86_64-linux.default ]; }
```

Sistēmas flake mapē aizstājiet `my-host` ar konfigurācijas nosaukumu un izpildiet `sudo nixos-rebuild switch --flake .#my-host`. Vēlāk izpildiet `nix flake update repultion` un pārbūvējiet sistēmu.

</details>

**No lokālas kopijas** var arī uzbūvēt pakotni vai atvērt izstrādes čaulu.

```sh
nix run .           # Uzbūvēt un palaist Repultion
nix build .         # Izveidot ./result/bin/repultion
nix develop         # Atvērt Flutter un Rust izstrādes čaulu
```

Sistēmā NixOS atsevišķi instalētam Antigravity `language_server` var būt vajadzīgs [nix-ld](https://wiki.nixos.org/wiki/Nix-ld). Saderīgu izpildfailu var atlasīt sadaļā **Iestatījumi → Lietotne → Valodas serveris**.

### Būvēšana sistēmā Windows

Instalējiet [Git](https://git-scm.com/downloads), [Flutter](https://docs.flutter.dev/platform-integration/windows/setup), [Rust](https://rustup.rs/) un Visual Studio ar komponentu kopu **Desktop development with C++**. [Laidienu darbplūsma](.github/workflows/release.yml) izmanto Flutter 3.50.3.

Izpildiet šīs komandas PowerShell logā ar piekļuvi repozitorijam.

```powershell
git clone https://github.com/Gazyava-Technologies-LTD/Repultion.git
cd Repultion
rustup toolchain install stable-x86_64-pc-windows-msvc
cargo +stable-x86_64-pc-windows-msvc build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter build windows --release --no-pub
.\build\windows\x64\runner\Release\repultion.exe
```

Vispirms uzbūvējiet Rust bibliotēku, lai [CMake](windows/CMakeLists.txt) varētu nokopēt `agy_core.dll` blakus izpildfailam. Pārvietojot lietotni, saglabājiet visu `Release` mapi.

<details>
<summary>Linux izstrādes būves (macOS netiek atbalstīta)</summary>

**macOS netiek atbalstīta.** CI būvē un testē tikai Windows un Linux versijas. Eksperimentālā macOS palaišanas daļa netiek uzturēta. `.app` nesatur `libagy_core.dylib`, trūkst arī App Sandbox un mikrofona atļauju konfigurācijas.

Instalējiet [Linux](https://docs.flutter.dev/platform-integration/linux/setup) darbvirsmas Flutter rīkus un stabilo Rust. Debian un Ubuntu vajadzīgas arī GTK 3, X11 un Xi izstrādes pakotnes (`libgtk-3-dev`, `libx11-dev`, `libxi-dev`).

Repozitorija saknē izpildiet šīs komandas.

```sh
cargo build --release --locked --manifest-path rust/Cargo.toml
flutter pub get --enforce-lockfile
flutter run -d linux --no-pub
```

Palaižot no repozitorija saknes, [FFI ielādētājs](lib/core/agy_ffi.dart) meklē `libagy_core.so` mapē `rust/target/release`.

</details>

## Pirmā sesija

Lai pārslēgtu saskarni latviešu vai krievu valodā, izvēlieties **Settings → General → Display language → Latviešu** (vai **Русский**). Sākotnēji lietotne ir angļu valodā. Runas atpazīšanas valodu izvēlas atsevišķi.

1. Atveriet **Iestatījumi → Lietotne → Valodas serveris**. Ja serveris jau darbojas, pārejiet pie 3. soļa.
2. Ja serveris ir konfigurēts, nospiediet **Palaist**. Citādi vispirms izvēlieties serveri.
   - **Esošs serveris.** Sadaļā **Izpildfaila ceļš → Atlasīt izpildfailu** norādiet izpildfailu.
   - **Jauns serveris.** Sistēmā Windows vispirms instalējiet 7-Zip ar `winget install 7zip.7zip`. Nospiediet **Pārbaudīt atjauninājumus**, izvēlieties versiju un **Instalēt v…**. Ja redzama poga **Ielādēt pakotnes**, nospiediet to vispirms. Instalētai versijai izvēlieties **Pārslēgties uz v…**. Palaidiet serveri.
3. Iestatījumos atveriet konta kartīti un nospiediet **Pierakstīties**. Sadaļā **Vispārīgi → Atļaujas** norādiet, kurām darbībām vajag jūsu apstiprinājumu.
4. Blakus sadaļai **Projekti** izvēlieties **Izveidot jaunu projektu**, atlasiet mapi un sāciet sarunu.

**Pārbaudīt atjauninājumus** pārvalda Antigravity serveri. Pašai lietotnei atveriet **Iestatījumi → Lietotne → Versija un atjauninājumi** un izvēlieties **Meklēt atjauninājumus**, tad **Atjaunināt** (Windows un pārnēsājamā Linux versija). Nix un citām pārvaldītām vai tikai lasāmām instalācijām izmantojiet [pakotņu pārvaldnieku](#nix-un-nixos) vai [jaunāko laidienu](https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest).

Izmēģiniet pieprasījumu, ko var pārbaudīt pirmkodā.

> Atrodi, kur lietotne apstrādā meklēšanas rezultātus. Paskaidro, kas notiek, ja divi pieprasījumi pabeidzas pretējā secībā, un uzraksti regresijas testu.

Atveriet **Pārskatīšana**, lai pārbaudītu labojumu. Ar <kbd>Ctrl</kbd> + <kbd>J</kbd> atveriet termināli. Ja nav sesijas, nospiediet **Jauns** un palaidiet testu.

## Iespējas

| Uzdevums | Kā rīkoties |
| --- | --- |
| Norādīt kontekstu | Ierakstiet `@`, lai pievienotu failus, mapes vai simbolus. `@git` pievieno repozitorija kontekstu, `@terminal` — termināļa izvadi. |
| Plānot izmaiņas | Izvēlieties **Plānošana** vai **Ātrais**, vai sāciet ziņojumu ar `/plan`. Sekojiet soļiem un pašreizējam uzdevumam, izvērsiet rīku izsaukumus un komandu izvadi. |
| Diktēt uzvedni | Nospiediet mikrofonu pie sūtīšanas pogas galvenajā vai dalītajā skatā. `Esc` atceļ ierakstu. Sadaļā **Iestatījumi → Vispārīgi → Balss ievade** konfigurējiet bezsaistes `sherpa-onnx` vai ar OpenAI saderīgu API. |
| Pārslēgt kontus | Kreisajā apakšējā stūrī atveriet kontu pārslēdzēju. Katram Google profilam ir atsevišķa pierakstīšanās un, ja pieejams, redzams plāns. |
| Sadalīt darbu starp kontiem | Atveriet **Kontu klasteris**. Izvēlieties **Automātiski sadalīt**, **Pielāgots** manuālai sadalei vai **Apraide** vienai uzvednei visos kontos. |
| Pārvaldīt piekļuvi failiem | Izvēlieties **Tikai lasīšanai**, izolējiet izmaiņas Git darba kokos vai lietojiet kopīgu darbvietu. Pārskatiet katra konta atļaujas un rezultātus. |
| Veidot projektus | Izvēlieties **Šis dators** vietējām mapēm vai **Attāli** mākoņa projektam. |
| Izvēlēties jauno sarunu vidi | Sadaļā **Iestatījumi → Vide → Jauno sarunu izpildes vieta** izvēlieties **Šis dators** vai **Mākonis**. |
| Uzdot papildjautājumu | `/btw` atver otru sarunu ar atsevišķu ievades lauku un modeļa izvēli. |
| Pārvaldīt garu sarunu | Meklējiet sarunā, apkopojiet iepriekšējo darbu ar `/compact` vai eksportējiet Markdown formātā. |
| Pārskatīt labojumus | Salīdziniet tekstu vai attēlus, komentējiet rindas, pieņemiet vai atsauciet izmaiņas visā failā vai fragmentā. |
| Strādāt ar failiem | Sadaļā **Faili** izvērsiet mapes, meklējiet pēc nosaukuma vai satura, pārejiet uz definīcijām un rediģējiet kodu blakus sarunai. Turpat var priekšskatīt Markdown un piezīmju grāmatas. |
| Lietot Git | Sagatavojiet izmaiņas, pārslēdziet zarus, pārvaldiet atliktās izmaiņas un darba kokus, apskatiet jaunākos fiksējumus. |
| Paplašināt darbvietu | Konfigurējiet MCP serverus, prasmes un darbplūsmas. |
| Pārbaudīt Android lietotnes | Ierīču centram pievienojiet `adb` no Android SDK Platform-Tools mainīgajam `PATH`. Compose priekšskatījumam instalējiet `android-cli` un pārbaudiet `android preview render`. |

Sadaļā **Iestatījumi → Vispārīgi → Ievades lauks** izvēlieties **Rindā** vai **Sūtīt uzreiz**. Rindā esošos ziņojumus var labot vai atcelt. Rinda un nesaglabātie labojumi ir tikai atmiņā. Pirms aizvēršanas saglabājiet failus un sagaidiet ziņojumu nosūtīšanu.

## Ekrānuzņēmumi

**Faili** · Izvērsiet mapes un pārbaudiet mainīto kodu blakus sarunai.

![Projekta Atlas failu koks un redaktorā atvērts search.dart tumšajā režīmā](docs/images/files-dark.png)

**Iestatījumi** · Izvēlieties izkārtojumu un pārvaldiet piekļuvi failiem, komandām un tīklam.

![Vispārīgie iestatījumi ar izkārtojumu, termināļa smilškasti un atļaujām](docs/images/settings-dark.png)

<sub>Flutter saskarne ar paraugprojektu un simulētām aģenta atbildēm.</sub>

## Īsinājumtaustiņi

| Taustiņi | Darbība |
| --- | --- |
| `Ctrl+K` | Atvērt komandu paleti |
| `Ctrl+N` | Sākt sarunu |
| `Ctrl+Shift+N` | Atvērt darbvietu jaunā logā |
| `Ctrl+F` | Meklēt sarunā vai aktīvajā redaktorā |
| `Ctrl+S` | Saglabāt failu |
| `Ctrl+B` | Pārslēgt sānjoslu, ja logs ir pietiekami plats |
| <kbd>Ctrl</kbd> + <kbd>&#92;</kbd> | Pārslēgt inspektoru |
| `Ctrl+Shift+O` | Pārslēgt darbvietas pārskatu |
| `Ctrl+J` | Pārslēgt termināli |
| `Ctrl+,` | Pārslēgt iestatījumus |
| `Esc` | Aizvērt iestatījumus |
| `Enter` / `Shift+Enter` | Nosūtīt ziņojumu / sākt jaunu rindu ar noklusējuma iestatījumiem |

Ja sadaļā **Iestatījumi → Vispārīgi → Ievades lauks → Sūtīt ziņojumu** izvēlēts **Ctrl+Enter**, sūtiet ar `Ctrl+Enter` un sāciet jaunu rindu ar `Enter`.

Darbvietu var atvērt arī no laidiena mapes.

```powershell
.\repultion.exe --workspace "file:///C:/Projects/atlas"
```

Ar `--new-window` atveriet otru logu. Katrs konta profils vienlaikus var būt aktīvs tikai vienā logā. Citā logā jau atvērtam kontam parādās `Account is open in another Repultion window`.

Sistēmā Windows pēc loga aizvēršanas sesijas turpinās paziņojumu apgabalā. Noklikšķiniet uz ikonas, lai atjaunotu logu, vai ar labo pogu izvēlieties **Aizvērt Repultion**, lai saglabātu stāvokli un izietu.

## Arhitektūra

```text
Flutter darbvirsmas saskarne
        │  dart:ffi
        ▼
agy_core · Rust / Tokio
        │  ConnectRPC ar HTTP / HTTPS (automātiska noteikšana)
        ▼
Antigravity language_server · localhost
```

[Flutter](lib/ui) attēlo sarunas, kodu, diagrammas un atšķirības. [Dart kontrolleris](lib/core/agy_controller.dart) uztur sarunu un redaktora stāvokli. [Rust kodols](rust/src) palaiž un uzrauga serveri, nogādā RPC atbildes un plūsmas notikumus Flutter saskarnei.

Savienojums ar serveri ir lokāls. Lai pierakstītos un izmantotu attālos modeļus, nepieciešams tīkls.

## Izstrāde

[Laidienu darbplūsma](.github/workflows/release.yml) pārbauda izmaiņu pieprasījumus un būvē Windows, Linux un Nix pakotnes. Pēc sekmīgas jaunākā `main` fiksējuma būves publicē abus arhīvus, Inno Setup instalētāju, Gentoo pārklājumu (`repultion-gentoo.zip`) un SHA-256 kontrolsummas. Sērija sākas ar `v0.3`. Turpmāk palielina pēdējo `v0.3.x` numuru par vienu. Nepalaidiet atkārtoti vecās `main` darbplūsmas. Tās nemaina publicētos laidienus un izlaiž publicēšanu, ja `main` ir pavirzījies uz priekšu vai fiksējumu jau ietver jaunāka birka.

Pēc `pubspec.lock` maiņas atjaunojiet Nix atkarību momentuzņēmumu ar [yq v4](https://github.com/mikefarah/yq).

```sh
yq -o=json '.' pubspec.lock > nix/pubspec.lock.json
```

Pēc atkarību instalēšanas palaidiet pārbaudes repozitorija saknē.

```sh
cargo test --locked --manifest-path rust/Cargo.toml
cargo clippy --locked --manifest-path rust/Cargo.toml --all-targets -- -D warnings
flutter analyze --no-pub
flutter test --no-pub
```

## Dokumentācija

| Pamācība | Saturs |
| --- | --- |
| [Izstrāde](docs/DEVELOPMENT.lv.md) | Rīki, būvēšana un atkļūdošana |
| [Arhitektūra](docs/ARCHITECTURE.lv.md) | FFI, servera dzīves cikls, plūsmas un kontu profili |
| [Līdzdalība](CONTRIBUTING.lv.md) | Projekta principi un izmaiņu pieprasījuma pārbaudes |

<div align="center">
<sub>Repultion licence ir <a href="LICENSE">GPL-3.0</a>. Veidots ar <a href="https://flutter.dev/">Flutter</a> un <a href="https://www.rust-lang.org/">Rust</a>.</sub>
</div>
