[English](ARCHITECTURE.en.md) · [Русский](ARCHITECTURE.md) · **Latviešu**

# Repultion arhitektūra

## Pārskats

Flutter saskarne un Rust kodols sazinās ar C ABI starpniecību. Kodols pārvalda patstāvīgo valodas serveri.

```text
Flutter UI (Dart, Material Design 3 Expressive)
    │  dart:ffi (agy_core) · notikumu rinda · asinhroni RPC
    ▼
Rust (rust/src/lib.rs, service/mod.rs, connect.rs, server.rs)
    │  HTTP / HTTPS ConnectRPC v1 + x-codeium-csrf-token
    ▼
language_server
```

## 1. Rust kodols (`rust/src/`)

### Servera dzīves cikls

`server.rs` atrod instalētu vai pārvaldītu `language_server`. `build_ls_args_with_sidecars` sagatavo palaišanas argumentus. Profils nosaka `<app_data_dir>`, pēc noklusējuma tas ir `antigravity`.

```text
--standalone --override_ide_name antigravity --subclient_type hub
--override_ide_version 2.39.0 --override_user_agent_name antigravity
--https_server_port 0 --app_data_dir <app_data_dir>
--api_server_url https://generativelanguage.googleapis.com
```

Ar `disableSidecars` izlaiž `--enable_sidecars`, piemēram, `poolStartProbeWorkerAsync` pārbaudēm. Izolētiem profiliem `--gemini_dir <~/.gemini>` ļauj koplietot sarunas, projektus, `brain` un MCP. `parse_listening_endpoint` no palaišanas žurnāla nolasa portu un protokolu. Sākot ar 2.42.0, serveris izmanto HTTP, agrākās versijas izmanto HTTPS.

`build_server_env_overrides` un `profile_env_overrides_with` iestata `ANTIGRAVITY_SERVER_CSRF_TOKEN` un `AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP=1`. Izolētiem kontiem `resolve_profile_isolation` atgriež `force_file_token_storage = true` un `profiles/<folder>/home`. Ar `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` pilnvaru glabā failā `jetski-standalone-oauth-token` profila mājas mapē, vienlaikus saglabājot resursdatora akreditācijas un rīkkopu ceļus aģenta un termināļa procesiem:

- Windows — izolē `USERPROFILE`, saglabā mantotos `APPDATA` un `LOCALAPPDATA`, piesaista neiestatītos `CARGO_HOME`/`RUSTUP_HOME` un izveido `profiles/<folder>/home/.gitconfig`, kas iekļauj resursdatora Git konfigurācijas pareizajā prioritātes secībā.
- Unix — izolē `HOME`, piesaista neiestatītos `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, `XDG_CACHE_HOME`, `CARGO_HOME`, `RUSTUP_HOME`, `PUB_CACHE` īstajai mājas mapei un izveido `profiles/<folder>/home/.gitconfig` ar norādi uz `~/.gitconfig`, saglabājot gan XDG, gan globālo Git konfigurāciju.

**Zināms ierobežojums (RC-15).** Citi tā paša lietotāja procesi varētu nolasīt CSRF pilnvaru no vides, un to var mantot bērnprocesi. Cits nodošanas veids nav pārbaudīts, jo testa vidē nebija darbināma servera izpildfaila.

| Platforma | Procesu pārvaldība un apturēšana |
| --- | --- |
| Windows | Pēc noklusējuma `killOnExitJob` ir ieslēgts. Kodols izmanto `CREATE_SUSPENDED`, piesaista procesu Win32 Job Object ar `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` un izsauc `ResumeThread`. Piesaistes kļūdas ieraksta žurnālā. Ja piesaiste neizdodas vai opcija ir izslēgta, visa procesu koka apturēšana nav garantēta. |
| Linux | `linux_supervisor` izmanto `PR_SET_CHILD_SUBREAPER`. Kad klienta kanālā saņem EOF, aktīvs uzraugs sūta `SIGKILL` servera grupai un pārņemtajiem pēctečiem. Parastā apturēšanā pēc `SIGTERM` dod trīs sekundes darba pabeigšanai. |
| macOS | Parasti tiek apturēta servera procesu grupa. Pēc klienta avārijas vai `SIGKILL` serveris un pēcteči var turpināt darbu. |

### Transports un servisi

`connect.rs` nodrošina `ConnectClient::new_with_scheme` lokālai ConnectRPC v1 saziņai ar HTTP vai HTTPS. Vienreizēji izsaukumi izmanto `application/json`. Servera plūsmas izmanto `application/connect+json` ar piecu baitu galveni `[flags:1][len:4 BE]`.

`service/mod.rs` izveido `AgyService` un Tokio izpildvidi. Servisa moduļi koplieto slēdzenes un skaitītājus. `lib.rs` nodrošina C ABI ieejas punktus un virkņu atmiņas pārvaldību. Testi ir mapē `service/tests/`.

- `events.rs` pārvalda rindu, ierobežo notikumu apjomu katram abonementam un pamodina Dart, kad pienāk dati.
- `rpc.rs` reģistrē pieprasījumus, rezervē vietu rezultātiem un atceļ darbu, kad mainās īpašnieks.
- `lifecycle.rs` palaiž, uzrauga un aptur procesus. Jauna servera paaudze anulē iepriekšējās atbildes un abonementus.
- `streams.rs` gaida brīvu vietu rindā un pirms nosūtīšanas pārbauda abonementa paaudzi.
- `workers.rs` izvēlas serveri katram profilam un pārvalda Repultion Cluster izpildītājus.

### Vietējie moduļi

- `config.rs` saglabā `ClientSettings`, tostarp `uiLanguage`, `plannerMode` (plānošana vai ātrais režīms) un `killOnExitJob`. Tas pārvalda profilu ceļus (`profile_gemini_dir`, `remove_profile_dir`), starpprocesu slēdzeni `.lease` ar `acquire_profile_lease` un argumentus ar `build_ls_args` un `build_ls_args_with_sidecars`. `server.rs` izolē vidi. Dart sinhronizē `userSettings` ar `~/.gemini/config/config.json`.
- `region_fix.rs` nosaka eksperimentālā reģiona labojuma stāvokli Windows (PE64) un Linux (ELF64 x86-64) binārajos failos un pārvalda labojumu uz vietas ar `sync_alpha_override_on_disk`. Pirms rakstīšanas obligāta ir datu mape, un `alpha_gate_backup.json` glabā rezerves kopiju ierakstus pa ceļiem (savietojami ar iepriekšējo viena ieraksta formātu), lai versijas maiņa nepārrakstītu iepriekšējā faila rezerves kopiju.
- `error.rs` definē `CoreError` un `CoreResult` dzīves cikla, transporta, RPC, ievades, datņu ievades un izvades un JSON kļūdām. `diag_log.rs` rotē žurnālus pie 2 MiB. Vietējais `agy-watchdog` ziņo par `[UI_FREEZE]` un `[SLOW_FFI]`.
- `clipboard.rs` sistēmā Windows nolasa `CF_HDROP`, `PNG` un `CF_DIB`. Linux lieto `wl-paste` vidē Wayland vai `xclip` vidē X11 formātiem `x-special/gnome-copied-files`, `text/uri-list` un PNG, JPEG, WebP vai GIF attēliem. macOS starpliktuves multivide nav ieviesta.

### Balss ievade (`voice/`)

`audio.rs` ieraksta 16 kHz mono PCM ar Windows `winmm`, Linux PulseAudio, ALSA vai komandrindas rīkiem vai macOS `AudioToolbox`. `models.rs` pārbauda precīzu lielumu un SHA-256 gan `sherpa-onnx`, gan visiem kataloga modeļiem, tīra pamestās `.staging-*` mapes, atjauno `old-dest` un nodrošina atceļamu izpakošanu ar `tokio::process`.

`stt.rs` atbalsta bezsaistes atpazīšanu un ar OpenAI saderīgu API ar ieraksta ilgumam pielāgotu noildzi. Tas vienreiz iztīra vecās `agy-voice-*` mapes un dzēš pagaidu WAV mapi pēc bērnprocesa apturēšanas un tā beigām. Failā `mod.rs` definētais `VoiceController` paliek stāvoklī `cancelling` līdz fona uzdevuma beigām, saglabā pēdējo buferi pēc atpazīšanas kļūdas un nosūta globālos notikumus `voiceState` un `voiceTranscript`.

## 2. Stāvoklis un modeļi (`lib/core/`)

`agy_controller.dart` izveido komponentus un koordinē palaišanu, profilu maiņu un darba beigas. Sākumā ir konstruktors, `initialize` un `dispose`, beigās — komponentu savienojumi. Atgriezeniskie izsaukumi izmanto publiskās metodes, lai ievērotu apakšklasēs pārdefinēto darbību. Mapes `api/` piemaisījumi deleģē izsaukumus kontrolleriem un servisiem. Piemēram, `api/chat.dart` nodod `setDraftText` modulim `chat/drafts.dart`.

### Notikumu plūsma

1. `agy_ffi.dart` nosūta komandas kodolam. `services/rpc.dart` piesaista pieprasījumu profilam, servera kontekstam, taimerim un gaidāmajam rezultātam.
2. `services/events.dart` pielāgo aptaujas intervālu un pēc katras paketes nolasa servera kontekstu. Mainoties serverim, saglabā RPC atbildes, izpildītāju notikumus un globālos balss notikumus.
3. `services/stream.dart` pārbauda abonementu paaudzes, atmet novecojušus ziņojumus un atjauno abonementus pēc savienojuma atjaunošanas.
4. `session.dart` glabā savienojuma stāvokli un `ChangeSlice` grupas. Pēc katras paketes `notifications.dart` informē attiecīgos klausītājus. Galvenajai sarunai, papildu sarunai un terminālim ir atsevišķi abonementi. `ChangeSlice.voice` neizraisa čaulas vai saknes pārbūvi. Kamēr logs ir minimizēts paziņojumu apgabalā, aptaujas izmaiņas uzkrājas līdz atjaunošanai, bet tiešie `_notify` izsaukumi turpina darboties.

### Moduļu pārskats

| Joma | Pienākumi |
| --- | --- |
| Modeļi | `models.dart` eksportē `models/`. `chat.dart` parsē soļus, `attachment.dart` kešo pielikumus, `plugin.dart` apstrādā spraudņu datus, `voice.dart` glabā balss ievades stāvokli. |
| Balss | `api/voice.dart` un `controllers/voice.dart` pārvalda ierakstu, lokālo instalēšanu, mikrofona izvēli, atcelšanu ar `Esc` un teksta ievietošanu kursora vietā vai saglabātajā melnrakstā. |
| Serveris un profili | `controllers/server.dart` pārvalda palaišanu, apturēšanu, stāvokli un datu pārlādi pēc savienojuma. `controllers/account.dart` pārvalda pierakstīšanos, profilus un modeļus. `services/quota.dart` nodala pieprasījumus pēc profila un e-pasta. |
| Sarunas | `controllers/chat.dart` koordinē izvēli un darbības. Mapē `chat/` modulis `state.dart` kešo abas laika skalas, `drafts.dart` glabā melnrakstus, `queue.dart` seko piegādei un apstiprinājumiem, `history.dart` ielādē vēsturi, `trajectory.dart` apstrādā plūsmas izmaiņas, `split.dart` pārvalda otru sarunu. |
| Faili un Git | `controllers/workspace.dart` glabā atvērtos failus, nesaglabātos labojumus un navigācijas vēsturi. `services/git.dart` izpilda Git komandas. `services/review.dart` pārbauda sākotnējo saturu un piemēro labojumus. |
| Darbvirsma | `controllers/terminal.dart` savieno sesijas ar izvades plūsmām. `services/desktop.dart` apstrādā paziņojumus, saites, starpliktuvi un WSL. `services/tray.dart` ziņo kodolam par aktivitāti. `TrayLifecycle.attach` darbojas tikai Windows, tāpēc ar `inTray` nosacījumu saistītie Linux `notify-send` paziņojumi pašlaik netiek nosūtīti. |
| Iestatījumi un spraudņi | `controllers/settings.dart` secīgi veic ierakstus, sinhronizē `userSettings` ar `Isolate.run` un uzrauga ārējas izmaiņas. `controllers/preferences.dart` pārvalda sarunu režīmus, atļaujas un mākoņvides. `controllers/plugin.dart` pārvalda spraudņus. Mapē `plugins/` modulis `marketplace.dart` nodrošina meklēšanu un instalēšanu, `access.dart` — autorizāciju, `mcp.dart` — MCP serverus un lietotnes. |
| Atjauninājumi | `app_updater.dart` un `update_checker.dart` eksportē `updates/`. `application.dart` atlasa laidienus, `transfer.dart` tos lejupielādē, `verification.dart` pārbauda parakstus un jaucējvērtības, `handoff.dart` sāk instalēšanu. Servera izpildfailiem izmanto arī `discovery.dart`, `installer.dart` un `backend.dart`. `version.dart` salīdzina versijas. |
| Repultion Cluster | `account_harness.dart` eksportē `cluster/`. `orchestration.dart` lieto `ClusterHost` no `host.dart`. `planning.dart` un `history.dart` apstrādā plānus un vēsturi. `nodes.dart` pārbauda izpildītājus no `workers.dart`, `turns.dart` pārvalda plūsmas un atcelšanu, `run_worktrees.dart` uzskaita darba kokus, kurus `worktrees.dart` izveido, apvieno un noņem. |
| Diagnostika | `diag_reporter.dart` ieraksta pārtvertās kļūdas failā `agy_client.log` un piecas sekundes izlaiž atkārtojumus. |

### Pārvaldīta servera atjaunošana

Pārslēdzot versiju, sākotnējo `language_server` pārbauda pēc platformas prasībām. Windows vajag derīgu Google LLC Authenticode parakstu. Ja pārbaude neizdodas vai fails mainīts bez rezerves kopijas, parādās **Pārinstalēt v…**.

Instalētājs lejupielādē oficiālo pakotni, zem instalācijas slēdzenes pārbauda pagaidu mapē izpakoto izpildfailu un salīdzina SHA-256 ar sagatavošanā aprēķināto vērtību. Aizstāšanas laikā vecie faili paliek pieejami atritei. Citas versijas, lietotāja faili, izvēlētā versija un aktīvais process nemainās. Nepieejama pakotne, neapstiprināts ceļš vai neveiksmīga aizstāšana izraisa kļūdu.

### Klienta atjauninājumi un minisign

`AppUpdateController` izsauc `verifyMinisign` failā `updates/verification.dart` ar Dart bibliotēku `package:cryptography`. `kRepultionUpdatePublicKey` (`--dart-define=APP_UPDATE_PUBLIC_KEY=...`) pieņem divrindu `.pub` failu vai tā base64 rindu. Atkodētie 42 baiti ietver `Ed`, 8 baitu atslēgas ID un 32 baitu Ed25519 publisko atslēgu.

`AppUpdateRelease.fromJson` atrod `SHA256SUMS.minisig`, `SHA256SUMS.txt.minisig` vai `<sumsAsset.name>.minisig` neatkarīgi no failu secības. Parsētājs pieņem četras netukšas rindas, LF vai CRLF un vienu neobligātu rindas beigu zīmi faila beigās. Rindās ir `untrusted comment: `, 74 baitu paraksta ieraksts ar atbilstošu atslēgas ID, `trusted comment: ` un 64 baitu globālais paraksts.

Pirms UTF-8 dekodēšanas pārbaude izmanto precīzus `AppUpdateTransfer.getBytes` baitus algoritmam `Ed` vai to BLAKE2b-512 jaucējvērtību algoritmam `ED`. Otra Ed25519 pārbaude aptver `sigBytes || utf8(trustedCommentBody)`. Nederīgs formāts, algoritms, atslēgas ID vai paraksts izraisa `AppUpdatePhase.error` un pagaidu mapes dzēšanu.

`kRepultionUpdateSignatureCutoverVersion` noklusējums ir `0.2.10`, maināms ar `--dart-define=APP_UPDATE_SIGNATURE_CUTOVER_VERSION=...`. Ja atslēga konfigurēta, no šīs versijas trūkstošs paraksts vai paraksta adrese bez HTTPS aptur darbu pirms lielā faila lejupielādes. Iekļautam parakstam jābūt derīgam arī vecākās versijās. Vecākiem neparakstītiem laidieniem reģistrē `APP_UPDATER_SIGNATURE_MISSING` un izmanto SHA-256. Bez publiskās atslēgas reģistrē `APP_UPDATER_NO_PUBLIC_KEY` un pārbauda tikai SHA-256.

## 3. Lietotāja saskarne (`lib/ui/`)

`ClientSettings.uiLanguage` glabā saskarnes valodu (`en` pēc noklusējuma, `lv` vai `ru`) neatkarīgi no `voiceLanguage`. `lib/main.dart` iestata `MaterialApp` lokalizāciju. Lietotnes tekstam izmantojiet `context.tr` un pievienojiet tulkojumus failos `lib/l10n/lv.dart` un `lib/l10n/ru.dart`. Nosaukumus un ceļus nododiet kā argumentus. Nemainiet lietotāja tekstu, modeļa atbildes vai protokola identifikatorus.

- `app_shell.dart` veido trīs slejas no `shell/` komponentiem. `sidebar/` nodrošina projektu un sarunu meklēšanu. `layout.dart` pārvalda pārejas un velkamu `ValueNotifier` dalītāju, `workspace.dart` sasaista darbvietas, `banners.dart` rāda paziņojumus. Iestatījumi atveras modālā logā. `SplitChatPane` apstrādā `/btw`.
- `pages/settings/` ietver navigāciju, diagnostiku, SSH un balss ievadi failā `general.dart`. `pages/extensions/` ietver katalogu, instalētos spraudņus, MCP, automatizāciju, autorizāciju, atļaujas un konfigurāciju.
- `ChatComposer` failā `chat/input.dart` pārvalda fokusu, ievadi un melnrakstu sinhronizāciju. `voice_controls.dart` nodrošina ierakstu abās sarunās. `candidates.dart` atrod komandas un atsauces. `message_actions.dart` nodrošina labošanas un atsaukšanas dialogus. `timeline_index.dart` grupē soļus ar `buildChatTimelineEntries` un kešo meklēšanas datus.
- `chat_page.dart` rāda virtualizētu laika skalu apgrieztā secībā. `WorkStepsGroupCard` grupē `update_focus` posmus un katru sekundi atjaunina taimeri. `update_steps` kartītes apvieno iepriekšējās grupas un ievēro samazinātas kustības iestatījumu. Katrā solī var izvērst mainītos failus. `Ctrl+F` meklē sarunā, klikšķis uz attēla atver priekšskatījumu.

### Inspektors

`pages/inspector_panel.dart` saglabā ciļņu stāvokli. Mapē `pages/inspector/` modulis `diff_store.dart` ierobežo kešatmiņu un vienlaicīgos salīdzinājumus, `git_actions.dart` pirms rezultātu lietošanas pārbauda darbvietas identitāti, bet `previews.dart` rāda attēlus, bināros failus, Markdown un piezīmju grāmatas. `widgets/code_syntax.dart` eksportē izcelšanu no `widgets/code/` un salīdzināšanu no `widgets/diff/`.

- **Pārskats** rāda konteksta patēriņu, saīsnes, papildjautājumus, fona uzdevumus, mērķus un artefaktus.
- **Pārskatīšana** izmanto `VirtualizedReviewDiffList` ar `CustomScrollView` un `SliverList.builder` katram failam. `computeUnifiedDiffAsync` darbojas `Isolate.run` ar Patience enkuriem un plakanu `Int32List` LCS tabulu. Pieejama vārdu izcelšana, `SelectionArea`, horizontāla ritināšana bez ligzdotiem ritināšanas skatiem, faila vai fragmenta pieņemšana un atsaukšana, kā arī `VisualImageDiffCard`.
- **Faili** izmanto `CodeEditingController` sintakses izcelšanai, atkāpēm, iekavām, meklēšanai un aizstāšanai, pilnteksta `grep`, simbolu meklēšanai un dalītajam skatam.
- **Terminālis** ar `AnsiTerminalView` nolasa SGR krāsas un pārsūta taustiņus uz PTY.
- **Palīgprocesi** izmanto `NativeSidecarsPanel` Android ierīču centram (`adb` un `emulator`) un Compose `@Preview` ar `android preview render`.
