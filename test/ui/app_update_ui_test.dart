import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/app_update_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TestHeaders implements HttpHeaders {
  final Map<String, String> values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestResponse extends Stream<List<int>> implements HttpClientResponse {
  _TestResponse({
    required this.statusCode,
    required this._stream,
    this.contentLength = -1,
    Map<String, String> responseHeaders = const {},
  }) : headers = _TestHeaders()..values.addAll(responseHeaders);

  @override
  final int statusCode;

  @override
  final int contentLength;

  @override
  final _TestHeaders headers;

  final Stream<List<int>> _stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestRequest implements HttpClientRequest {
  _TestRequest(this._onClose);

  @override
  final HttpHeaders headers = _TestHeaders();

  @override
  bool followRedirects = true;

  final Future<HttpClientResponse> Function() _onClose;

  @override
  Future<HttpClientResponse> close() => _onClose();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestHttpClient implements HttpClient {
  _TestHttpClient(this._handler, {this.onClose});

  final Future<HttpClientResponse> Function(Uri uri) _handler;
  final void Function()? onClose;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _TestRequest(() => _handler(url));

  @override
  void close({bool force = false}) => onClose?.call();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _releasePayload({
  String tag = 'v0.2.2',
  String body = '## What changed\n- Faster updates\n- New Windows installer',
  String? createdAt,
  String? targetCommitish,
}) => {
  'tag_name': tag,
  'name': 'Repultion $tag',
  'draft': false,
  'prerelease': false,
  'body': body,
  'html_url': 'https://github.com/$kRepultionReleasesRepo/releases/tag/$tag',
  'published_at': '2026-12-20T12:00:00Z',
  'created_at': ?createdAt,
  'target_commitish': ?targetCommitish,
  'assets': [
    {
      'name': 'Repultion-windows-x64-setup.exe',
      'browser_download_url':
          'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/Repultion-windows-x64-setup.exe',
      'size': 2 * 1024 * 1024,
    },
    {
      'name': 'Repultion-linux-x64.tar.gz',
      'browser_download_url':
          'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/Repultion-linux-x64.tar.gz',
      'size': 3 * 1024 * 1024,
    },
    {
      'name': 'SHA256SUMS',
      'browser_download_url':
          'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/SHA256SUMS',
      'size': 128,
    },
  ],
};

Widget _wrapApp(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.light,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: MediaQuery(
    data: const MediaQueryData(
      size: Size(1280, 900),
      disableAnimations: true,
    ),
    child: Scaffold(body: child),
  ),
);

Future<void> _openApplicationSettingsPage(
  WidgetTester tester,
  AgyController ctrl,
) async {
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  await tester.pumpWidget(
    _wrapApp(SettingsPage(controller: ctrl, onBackToChat: () {})),
  );
  await tester.pumpAndSettle();

  await tester.tap(find.text('Application'));
  await tester.pumpAndSettle();
}

Future<void> _flushUntil(
  WidgetTester tester,
  bool Function() done, {
  int maxTurns = 120,
}) async {
  for (var i = 0; i < maxTurns; i++) {
    await tester.pump();
    if (done()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pump();
}

void main() {
  testWidgets(
    'Settings -> Application shows version, Check for updates button, Up to date, Error, and Update card',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('repultion_ui_upd_1_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      var mode = 'upToDate'; // upToDate | error | available
      final updater = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        httpClientFactory: () => _TestHttpClient((uri) async {
          if (mode == 'error') {
            return _TestResponse(
              statusCode: 403,
              responseHeaders: const {'x-ratelimit-remaining': '0'},
              stream: const Stream<List<int>>.empty(),
            );
          }
          final tag = mode == 'available' ? 'v0.2.2' : 'v0.2.0';
          final bytes = utf8.encode(jsonEncode([_releasePayload(tag: tag)]));
          return _TestResponse(
            statusCode: 200,
            contentLength: bytes.length,
            stream: Stream.value(bytes),
          );
        }),
      );
      addTearDown(updater.dispose);

      final ctrl = createHermeticController(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        appUpdater: updater,
      );
      addTearDown(ctrl.dispose);

      await _openApplicationSettingsPage(tester, ctrl);

      // Search finds Application by "check for updates".
      final search = find.widgetWithText(TextField, 'Search settings');
      await tester.enterText(search, 'check for updates');
      await tester.pumpAndSettle();
      expect(find.text('Application').hitTestable(), findsWidgets);
      await tester.enterText(search, '');
      await tester.pumpAndSettle();

      final checkButton = find.byKey(
        const ValueKey('settings_check_app_updates_button'),
      );
      await tester.scrollUntilVisible(
        checkButton,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      expect(find.text('Repultion v0.2.0'), findsOneWidget);
      expect(find.text('Check for updates'), findsOneWidget);

      // 1. Up to date
      await tester.tap(checkButton);
      await _flushUntil(
        tester,
        () => updater.state.phase == AppUpdatePhase.upToDate,
      );
      await tester.pumpAndSettle();
      expect(find.text('Up to date'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings_app_update_card')),
        findsNothing,
      );

      // 2. Error
      mode = 'error';
      await tester.tap(checkButton);
      await _flushUntil(
        tester,
        () => updater.state.phase == AppUpdatePhase.error,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('rate limit'), findsOneWidget);

      // 3. Update available
      mode = 'available';
      await tester.tap(checkButton);
      await _flushUntil(
        tester,
        () => updater.state.phase == AppUpdatePhase.available,
      );
      await tester.pumpAndSettle();
      expect(find.text('Update v0.2.2 available'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings_app_update_card')),
        findsOneWidget,
      );
      expect(find.text('Repultion v0.2.0 → v0.2.2'), findsOneWidget);
      expect(find.text('Windows Installer · 2.0 MB'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings_open_app_update_button')),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'AppUpdateDialog shows release notes, supports download progress + Cancel, and Skip this version',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('repultion_ui_upd_2_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final downloadStream = StreamController<List<int>>();
      final downloadStarted = Completer<void>();

      final updater = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        httpClientFactory: () {
          var isAssetDownload = false;
          return _TestHttpClient(
            (uri) async {
              if (uri.host == 'api.github.com') {
                final bytes = utf8.encode(
                  jsonEncode([_releasePayload(tag: 'v0.2.2')]),
                );
                return _TestResponse(
                  statusCode: 200,
                  contentLength: bytes.length,
                  stream: Stream.value(bytes),
                );
              }
              isAssetDownload = true;
              downloadStream.add(List<int>.filled(512 * 1024, 1));
              if (!downloadStarted.isCompleted) downloadStarted.complete();
              return _TestResponse(
                statusCode: 200,
                contentLength: 2 * 1024 * 1024,
                stream: downloadStream.stream,
              );
            },
            onClose: () {
              if (isAssetDownload && !downloadStream.isClosed) {
                downloadStream.addError(
                  const SocketException('Download cancelled'),
                );
                unawaited(downloadStream.close());
              }
            },
          );
        },
      );
      addTearDown(() {
        if (!downloadStream.isClosed) unawaited(downloadStream.close());
        updater.dispose();
      });

      final ctrl = createHermeticController(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        appUpdater: updater,
      );
      addTearDown(ctrl.dispose);

      await tester.runAsync(() => updater.checkForUpdates(force: true));
      await _openApplicationSettingsPage(tester, ctrl);

      final openButton = find.byKey(
        const ValueKey('settings_open_app_update_button'),
      );
      await tester.scrollUntilVisible(
        openButton,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      await tester.tap(openButton);
      await tester.pumpAndSettle();

      expect(find.byType(AppUpdateDialog), findsOneWidget);
      expect(find.text('v0.2.0 → v0.2.2'), findsOneWidget);
      expect(find.textContaining('Faster updates'), findsOneWidget);
      expect(find.text('Skip this version'), findsOneWidget);
      expect(find.text('Later'), findsOneWidget);

      // Start download inside dialog -> morphs Update button to Cancel.
      final dialogUpdateButton = find.descendant(
        of: find.byType(AppUpdateDialog),
        matching: find.widgetWithText(FilledButton, 'Update'),
      );
      await tester.tap(dialogUpdateButton);
      await _flushUntil(
        tester,
        () => downloadStarted.isCompleted && updater.state.isDownloading,
      );
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      final cancelBtn = find.descendant(
        of: find.byType(AppUpdateDialog),
        matching: find.widgetWithText(FilledButton, 'Cancel'),
      );
      expect(cancelBtn, findsOneWidget);

      // Cancel download -> restores Update button cleanly.
      await tester.tap(cancelBtn);
      await _flushUntil(
        tester,
        () => updater.state.phase == AppUpdatePhase.available,
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppUpdateDialog),
          matching: find.widgetWithText(FilledButton, 'Update'),
        ),
        findsOneWidget,
      );

      // Skip this version -> closes dialog and suppresses banner.
      await tester.tap(find.text('Skip this version'));
      await _flushUntil(
        tester,
        () =>
            updater.state.isSkipped &&
            find.byType(AppUpdateDialog).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();
      expect(find.byType(AppUpdateDialog), findsNothing);
      expect(updater.state.isSkipped, isTrue);
      expect(updater.shouldShowBanner, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'Read-only / Nix installs show Open release page and invoke browser opener',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('repultion_ui_upd_nix_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      Uri? openedUri;
      final updater = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: '/nix/store/abc-repultion/bin/repultion',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        openUrl: (uri) async {
          openedUri = uri;
          return true;
        },
        httpClientFactory: () => _TestHttpClient((uri) async {
          final bytes = utf8.encode(
            jsonEncode([_releasePayload(tag: 'v0.2.2')]),
          );
          return _TestResponse(
            statusCode: 200,
            contentLength: bytes.length,
            stream: Stream.value(bytes),
          );
        }),
      );
      addTearDown(updater.dispose);

      await tester.runAsync(() => updater.checkForUpdates(force: true));

      await tester.pumpWidget(_wrapApp(AppUpdateDialog(updater: updater)));
      await tester.pumpAndSettle();

      expect(find.text('Nix'), findsOneWidget);
      expect(find.text('Open release page'), findsOneWidget);

      await tester.tap(find.text('Open release page'));
      await tester.pumpAndSettle();
      expect(
        openedUri?.toString(),
        'https://github.com/$kRepultionReleasesRepo/releases/tag/v0.2.2',
      );
    },
  );

  testWidgets(
    'Shell banner shows when update is available, opens dialog, hides on dismiss, and does not rebuild root shell',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('repultion_ui_upd_shell_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      tester.view.physicalSize = const Size(1340, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final updater = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _TestHttpClient((uri) async {
          final bytes = utf8.encode(
            jsonEncode([_releasePayload(tag: 'v0.2.2')]),
          );
          return _TestResponse(
            statusCode: 200,
            contentLength: bytes.length,
            stream: Stream.value(bytes),
          );
        }),
      );
      addTearDown(updater.dispose);

      final ctrl = createHermeticController(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        appUpdater: updater,
      );
      addTearDown(ctrl.dispose);

      var rootShellBuilds = 0;
      await tester.pumpWidget(
        _wrapApp(
          AgyAppShell(
            controller: ctrl,
            onRootShellBuild: () => rootShellBuilds++,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final buildsBeforeUpdate = rootShellBuilds;

      expect(
        find.byKey(const ValueKey('shell_app_update_banner')),
        findsNothing,
      );

      await tester.runAsync(() => updater.checkForUpdates(force: true));
      await tester.pumpAndSettle();

      expect(rootShellBuilds, buildsBeforeUpdate);
      expect(
        find.byKey(const ValueKey('shell_app_update_banner')),
        findsOneWidget,
      );
      expect(find.text('Repultion v0.2.2 is available'), findsOneWidget);

      // Tapping Update opens AppUpdateDialog.
      await tester.tap(find.byKey(const ValueKey('shell_app_update_button')));
      await tester.pumpAndSettle();
      expect(find.byType(AppUpdateDialog), findsOneWidget);

      // Close via Later (which also dismisses the banner).
      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      expect(find.byType(AppUpdateDialog), findsNothing);
      expect(
        find.byKey(const ValueKey('shell_app_update_banner')),
        findsNothing,
      );

      // Re-checking with force: true re-shows banner; Dismiss icon hides it.
      await tester.runAsync(() => updater.checkForUpdates(force: true));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('shell_app_update_banner')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('shell_app_update_dismiss_button')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('shell_app_update_banner')),
        findsNothing,
      );
      expect(rootShellBuilds, buildsBeforeUpdate);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  Future<void> deleteTempDir(Directory dir) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      if (!dir.existsSync()) return;
      try {
        await dir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
  }

  testWidgets(
    'Nix flake build resolves version from commit SHA in Settings',
    (tester) async {
      const revLatest = 'd7a559e578132425729dadc14bd72e17c48e3028';
      const revOld = '672ad626abe0b25318f82b31fcdfdac257f9449e';

      final tmpLatest = Directory.systemTemp.createTempSync('repultion_ui_nix_1_');
      final tmpOld = Directory.systemTemp.createTempSync('repultion_ui_nix_2_');
      addTearDown(() => deleteTempDir(tmpLatest));
      addTearDown(() => deleteTempDir(tmpOld));

      final releasesJson = jsonEncode([
        _releasePayload(
          tag: 'v0.2.4',
          createdAt: '2026-12-21T19:35:12Z',
          targetCommitish: revLatest,
        ),
        _releasePayload(
          tag: 'v0.2.2',
          createdAt: '2026-12-20T17:55:11Z',
          targetCommitish: revOld,
        ),
      ]);

      HttpClient makeClient() => _TestHttpClient((uri) async {
        final bytes = utf8.encode(releasesJson);
        return _TestResponse(
          statusCode: 200,
          contentLength: bytes.length,
          stream: Stream.value(bytes),
        );
      });

      // 1. Up-to-date Nix build matching v0.2.4 commit SHA.
      final latestUpdater = AppUpdateController(
        currentVersion: '0.2.0+d7a559e',
        currentGitRev: revLatest,
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmpLatest,
        httpClientFactory: makeClient,
      );
      addTearDown(latestUpdater.dispose);

      final latestCtrl = createHermeticController(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        appUpdater: latestUpdater,
      );
      addTearDown(latestCtrl.dispose);

      await _openApplicationSettingsPage(tester, latestCtrl);
      final checkButton = find.byKey(
        const ValueKey('settings_check_app_updates_button'),
      );
      await tester.scrollUntilVisible(
        checkButton,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      expect(find.text('Repultion v0.2.0+d7a559e'), findsOneWidget);

      await tester.tap(checkButton);
      await _flushUntil(
        tester,
        () =>
            latestUpdater.state.phase == AppUpdatePhase.upToDate &&
            File('${tmpLatest.path}/app_update_state.json').existsSync(),
      );
      await tester.pumpAndSettle();

      expect(find.text('Repultion v0.2.4'), findsOneWidget);
      expect(find.text('Up to date'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings_app_update_card')),
        findsNothing,
      );
      expect(latestUpdater.shouldShowBanner, isFalse);

      // 2. Older Nix build pinned to v0.2.2 commit SHA shows update to v0.2.4.
      final oldUpdater = AppUpdateController(
        currentVersion: '0.2.0+672ad62',
        currentGitRev: revOld,
        operatingSystem: 'linux',
        executablePath: '/nix/store/672ad62-repultion/bin/repultion',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmpOld,
        httpClientFactory: makeClient,
      );
      addTearDown(oldUpdater.dispose);

      final oldCtrl = createHermeticController(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        appUpdater: oldUpdater,
      );
      addTearDown(oldCtrl.dispose);

      // Unmount first SettingsPage before mounting the older Nix build scenario.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      await _openApplicationSettingsPage(tester, oldCtrl);
      final oldCheckButton = find.byKey(
        const ValueKey('settings_check_app_updates_button'),
      );
      await tester.scrollUntilVisible(
        oldCheckButton,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      await tester.tap(oldCheckButton);
      await _flushUntil(
        tester,
        () =>
            oldUpdater.state.phase == AppUpdatePhase.available &&
            File('${tmpOld.path}/app_update_state.json').existsSync(),
      );
      await tester.pumpAndSettle();

      expect(find.text('Repultion v0.2.2'), findsOneWidget);
      expect(find.text('Repultion v0.2.2 → v0.2.4'), findsOneWidget);
      final updateCard = find.byKey(const ValueKey('settings_app_update_card'));
      expect(
        find.descendant(of: updateCard, matching: find.textContaining('Nix')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: updateCard,
          matching: find.textContaining('Read-Only'),
        ),
        findsNothing,
      );
      expect(find.text('Open release'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'Shell banner surfaces previous update failure error with Settings and Dismiss',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('repultion_ui_upd_err_');
      addTearDown(() => deleteTempDir(tmp));

      File('${tmp.path}/last_update_result.json').writeAsStringSync(
        jsonEncode({
          'ok': false,
          'code': 2,
          'message': 'disk full',
          'version': '0.2.9',
        }),
      );

      tester.view.physicalSize = const Size(1340, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final updater = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
      );
      addTearDown(updater.dispose);

      final ctrl = createHermeticController(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        appUpdater: updater,
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(_wrapApp(AgyAppShell(controller: ctrl)));
      await tester.pumpAndSettle();

      await tester.runAsync(() => updater.readLastUpdateResult());
      await tester.pumpAndSettle();

      final banner = find.byKey(const ValueKey('shell_app_update_error_banner'));
      expect(banner, findsOneWidget);
      expect(
        find.descendant(
          of: banner,
          matching: find.textContaining('Previous update failed (v0.2.9): disk full'),
        ),
        findsOneWidget,
      );

      final settingsButton = find.byKey(
        const ValueKey('shell_app_update_error_settings_button'),
      );
      expect(settingsButton, findsOneWidget);
      await tester.tap(settingsButton);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);

      await tester.tap(find.byTooltip('Close settings (Esc)'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsNothing);

      await tester.tap(
        find.descendant(of: banner, matching: find.text('Dismiss')),
      );
      await tester.pumpAndSettle();
      expect(banner, findsNothing);

      // A subsequent failed update result re-surfaces the error banner.
      File('${tmp.path}/last_update_result.json').writeAsStringSync(
        jsonEncode({
          'ok': false,
          'code': 5,
          'message': 'permission denied',
          'version': '0.2.10',
        }),
      );
      await tester.runAsync(() => updater.readLastUpdateResult());
      await tester.pumpAndSettle();
      expect(banner, findsOneWidget);
      expect(
        find.descendant(
          of: banner,
          matching: find.textContaining('permission denied'),
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
