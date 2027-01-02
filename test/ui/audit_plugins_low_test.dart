import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/android_sidecar.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/extensions/automations.dart';
import 'package:agy_client/ui/pages/extensions/permissions.dart';
import 'package:agy_client/ui/pages/extensions/sidecars.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/sidecar_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _LowPluginsBackend extends FakeNativeBackend {
  _LowPluginsBackend({
    this.models = const [],
    this.conversations = const {},
    this.trackedWorkspaces = const [],
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         supportsEventWakeup: true,
         initialSettings: const ClientSettings(autoStartServer: false),
       );

  final List<Map<String, dynamic>> models;
  final Map<String, Map<String, dynamic>> conversations;
  final List<Map<String, dynamic>> trackedWorkspaces;
  final List<({String method, Map<String, dynamic> body})> calls = [];
  bool failSlash = false;
  List<Map<String, dynamic>> slashCommands = const [
    {'name': '/ws-a-cmd', 'description': 'Workspace A command'},
  ];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    calls.add((method: method, body: Map<String, dynamic>.from(body)));
    var ok = true;
    Map<String, dynamic> data = const {};
    switch (method) {
      case 'GetCascadeModelConfigData':
        data = {'clientModelConfigs': models};
      case 'GetAllCascadeTrajectories':
        data = {'trajectorySummaries': conversations};
      case 'GetWorkspaceInfos':
        data = {'workspaceInfos': trackedWorkspaces};
      case 'GetSlashCommands':
        if (failSlash) {
          ok = false;
          data = {'error': 'GetSlashCommands failed'};
        } else {
          data = {'commands': slashCommands};
        }
      case 'GetAllSkills':
        data = {'skills': const []};
      case 'GetAllRules':
        data = {'memories': const []};
      case 'GetAllWorkflows':
        data = {'workflows': const []};
      case 'GetTokenBase':
        data = const {};
      case 'ListTriggers':
        data = {'triggers': const []};
      case 'GetSidecars':
        data = {'sidecars': const []};
      case 'GetMcpServerStates':
        data = {'states': const []};
      case 'GetAllPlugins':
        data = {'plugins': const []};
      case 'AddTrackedWorkspace':
        data = const {};
      case 'ReadDir':
        data = {'entries': const []};
      case 'GetCascadeTrajectory':
        data = {
          'trajectory': {'steps': const []},
        };
      default:
        data = const {};
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': ok,
          if (ok) 'data': data else 'error': data['error'],
        },
      ),
    );
  }
}

class _RpcController extends HermeticTestController {
  _RpcController({
    required super.backend,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
    handlers,
  }) : handlers = handlers ?? {};

  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>
  handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }

  void pushPlugins(List<Map<String, dynamic>> plugins) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('plugins', {'plugins': plugins}, slices);
    notifyListeners();
  }

  void pushSidecars(List<Map<String, dynamic>> sidecars) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('sidecars', {'sidecars': sidecars}, slices);
    notifyListeners();
  }
}

class _FakeProcess implements Process {
  _FakeProcess({
    int exitCode = 0,
    List<int> stdoutBytes = const [],
    String stderrText = '',
    this.hang = false,
  }) : _exitCompleter = Completer<int>(),
       _stdoutController = StreamController<List<int>>(),
       _stderrController = StreamController<List<int>>() {
    if (!hang) {
      if (stdoutBytes.isNotEmpty) _stdoutController.add(stdoutBytes);
      unawaited(_stdoutController.close());
      if (stderrText.isNotEmpty) _stderrController.add(utf8.encode(stderrText));
      unawaited(_stderrController.close());
      _exitCompleter.complete(exitCode);
    }
  }

  final Completer<int> _exitCompleter;
  final StreamController<List<int>> _stdoutController;
  final StreamController<List<int>> _stderrController;
  final bool hang;
  bool killed = false;

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  Stream<List<int>> get stdout => _stdoutController.stream;

  @override
  Stream<List<int>> get stderr => _stderrController.stream;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  int get pid => 12345;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!_stdoutController.isClosed) unawaited(_stdoutController.close());
    if (!_stderrController.isClosed) unawaited(_stderrController.close());
    if (!_exitCompleter.isCompleted) _exitCompleter.complete(-9);
    return true;
  }
}

class _ControlledProcess implements Process {
  _ControlledProcess({required this.exitFuture, String stdoutText = ''})
    : stdout = Stream.value(utf8.encode(stdoutText)),
      stderr = const Stream.empty();

  final Future<int> exitFuture;

  @override
  Future<int> get exitCode => exitFuture;

  @override
  final Stream<List<int>> stdout;

  @override
  final Stream<List<int>> stderr;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  int get pid => 12346;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

class _FakeHttpResponse extends Fake implements HttpClientResponse {
  _FakeHttpResponse(this._body);

  final String _body;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => -1;

  @override
  Stream<S> transform<S>(StreamTransformer<List<int>, S> streamTransformer) =>
      Stream<List<int>>.value(utf8.encode(_body)).transform(streamTransformer);

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(utf8.encode(_body)).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

class _FakeHttpHeaders extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
}

class _FakeHttpRequest extends Fake implements HttpClientRequest {
  _FakeHttpRequest(this._body);

  final String _body;

  @override
  final HttpHeaders headers = _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _FakeHttpResponse(_body);
}

class _FakeHttpClient extends Fake implements HttpClient {
  _FakeHttpClient(this._body);

  final String _body;

  @override
  Duration? connectionTimeout;

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _FakeHttpRequest(_body);

  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> _modelJson(
  String id,
  String label, {
  bool recommended = false,
}) => {
  'modelId': id,
  'label': label,
  'modelOrAlias': {'model': 'MODEL_${id.toUpperCase().replaceAll('-', '_')}'},
  'isRecommended': recommended,
  'quotaInfo': {'remainingFraction': 0.8},
};

Map<String, dynamic> _themedPlugin(
  String id,
  String themeId, {
  bool enabled = true,
  bool forceDisabled = false,
}) => {
  'id': id,
  'name': id,
  'path': '/plugins/$id',
  'enabled': enabled,
  'forceDisabled': forceDisabled,
  'themes': [
    {'id': themeId, 'label': themeId, 'mode': 'dark'},
  ],
};

Widget _app(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.light,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  test('active plugin theme survives a temporarily missing plugin', () async {
    final ctrl = _RpcController(backend: FakeNativeBackend(serverState: 'running'));
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await pumpEventQueue();

    ctrl.pushPlugins([
      _themedPlugin('ws-plugin', 'ws-theme'),
      _themedPlugin('other', 'other-theme'),
    ]);
    await ctrl.setActivePluginTheme('ws-theme');
    expect(ctrl.activePluginTheme?.id, 'ws-theme');
    expect(ctrl.settings.activePluginThemeId, 'ws-theme');

    // Temporarily missing plugin (e.g. partial GetAllPlugins or workspace switch).
    ctrl.pushPlugins([_themedPlugin('other', 'other-theme')]);
    await pumpEventQueue();
    expect(ctrl.activePluginTheme, isNull);
    expect(ctrl.settings.activePluginThemeId, 'ws-theme');

    // When the plugin returns, the theme automatically reapplies.
    ctrl.pushPlugins([
      _themedPlugin('ws-plugin', 'ws-theme'),
      _themedPlugin('other', 'other-theme'),
    ]);
    await pumpEventQueue();
    expect(ctrl.activePluginTheme?.id, 'ws-theme');

    // Explicitly disabled owner still clears the saved setting.
    ctrl.pushPlugins([_themedPlugin('ws-plugin', 'ws-theme', enabled: false)]);
    await pumpEventQueue();
    expect(ctrl.activePluginTheme, isNull);
    expect(ctrl.settings.activePluginThemeId, isNull);
  });

  testWidgets(
    'sidecar panel resolves adb and emulator through an injectable process factory with timeouts',
    (tester) async {
      // 1. Path resolution unit checks (SDK env vars, Windows CWD/relative
      // exclusion, tool allowlist, and BatBadBut batch-script defenses).
      final winLookupCalls =
          <({String exe, List<String> args, Map<String, String>? env})>[];
      final winRunner = ProcessRunner(
        isWindows: true,
        environment: {
          'SystemRoot': r'C:\Windows',
          'ANDROID_HOME': 'relative/sdk',
          'ANDROID_SDK_ROOT': r'C:\MissingSdk',
        },
        currentDirectory: () => r'C:\Users\me',
        fileExists: (path) async => false,
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          winLookupCalls.add((exe: exe, args: args, env: environment));
          return _FakeProcess(
            stdoutBytes: utf8.encode(
              'C:\\Users\\me\\adb.exe\r\n'
              '.\\tools\\adb.exe\r\n'
              'C:\\Android\\platform-tools\\adb.bat\r\n'
              'C:\\Android\\platform-tools\\adb.cmd\r\n'
              'C:\\Users\\me\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe\r\n',
            ),
          );
        },
      );
      expect(
        await winRunner.resolveTool('adb'),
        r'C:\Users\me\AppData\Local\Android\Sdk\platform-tools\adb.exe',
      );
      expect(await winRunner.resolveTool('calc'), isNull);
      expect(winLookupCalls.single.exe, r'C:\Windows\System32\where.exe');
      expect(
        winLookupCalls.single.env?['NoDefaultCurrentDirectoryInExePath'],
        '1',
      );

      // `where.exe` returning only `.bat`/`.cmd` for adb/emulator is rejected.
      final batOnlyRunner = ProcessRunner(
        isWindows: true,
        environment: {'SystemRoot': r'C:\Windows'},
        currentDirectory: () => r'C:\repo',
        fileExists: (path) async => false,
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async => _FakeProcess(
          stdoutBytes: utf8.encode(
            'C:\\Android\\platform-tools\\adb.bat\r\n'
            'C:\\Android\\emulator\\emulator.cmd\r\n',
          ),
        ),
      );
      expect(await batOnlyRunner.resolveTool('adb'), isNull);
      expect(await batOnlyRunner.resolveTool('emulator'), isNull);

      // Batch execution refuses cmd.exe metacharacters in args or workingDirectory.
      var batSpawned = false;
      final batGuardRunner = ProcessRunner(
        isWindows: true,
        environment: const {},
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          batSpawned = true;
          return _FakeProcess();
        },
      );
      final badArgRes = await batGuardRunner.run(
        r'C:\Sdk\cmdline-tools\latest\bin\android.bat',
        const ['preview', 'render', '--file', r'C:\repo\My&Preview.kt'],
        workingDirectory: r'C:\repo',
      );
      expect(badArgRes.exitCode, -1);
      expect(badArgRes.stderr, contains('unsafe characters'));
      final badCwdRes = await batGuardRunner.run(
        r'C:\Sdk\cmdline-tools\latest\bin\android.bat',
        const ['preview', 'render', '--file', r'C:\repo\Main.kt'],
        workingDirectory: r'C:\repo & calc',
      );
      expect(badCwdRes.exitCode, -1);
      expect(badCwdRes.stderr, contains('unsafe characters'));
      final trailingDotBat = await batGuardRunner.run(
        r'C:\Sdk\cmdline-tools\latest\bin\android.bat.',
        const ['preview', 'render', '--file', r'C:\repo\My&Preview.kt'],
      );
      expect(trailingDotBat.exitCode, -1);
      expect(trailingDotBat.stderr, contains('unsafe characters'));
      final trailingDotCmd = await batGuardRunner.run(
        r'C:\Sdk\cmdline-tools\latest\bin\android.cmd. ',
        const ['preview', 'render', '--file', r'C:\repo\My&Preview.kt'],
      );
      expect(trailingDotCmd.exitCode, -1);
      expect(trailingDotCmd.stderr, contains('unsafe characters'));
      expect(
        () => batGuardRunner.start(
          r'C:\Sdk\cmdline-tools\latest\bin\android.bat',
          const ['--file', 'My&Preview.kt'],
        ),
        throwsArgumentError,
      );
      expect(batSpawned, isFalse);

      // Root-relative Windows path `\adb.exe` must be rejected at `C:\`.
      final rootRelRunner = ProcessRunner(
        isWindows: true,
        environment: const {'SystemRoot': r'C:\Windows'},
        currentDirectory: () => r'C:\',
        fileExists: (path) async => false,
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async => _FakeProcess(
          stdoutBytes: utf8.encode('\\adb.exe\r\nC:\\Sdk\\adb.exe\r\n'),
        ),
      );
      expect(await rootRelRunner.resolveTool('adb'), r'C:\Sdk\adb.exe');

      // POSIX resolution prefers `/usr/bin/which`, falls back to `which`,
      // and rejects relative paths and direct CWD matches.
      final posixWhichCalls = <String>[];
      final posixUsrWhich = ProcessRunner(
        isWindows: false,
        environment: const {},
        currentDirectory: () => '/home/user/repo',
        fileExists: (path) async => path == '/usr/bin/which',
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          posixWhichCalls.add(exe);
          return _FakeProcess(
            stdoutBytes: utf8.encode(
              './adb\n'
              '/home/user/repo/adb\n'
              '/opt/sdk/adb\n',
            ),
          );
        },
      );
      expect(await posixUsrWhich.resolveTool('adb'), '/opt/sdk/adb');
      expect(posixWhichCalls, ['/usr/bin/which']);

      final posixFallbackWhich = ProcessRunner(
        isWindows: false,
        environment: const {},
        currentDirectory: () => '/home/user/repo',
        fileExists: (path) async => false,
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          posixWhichCalls.add(exe);
          return _FakeProcess(stdoutBytes: utf8.encode('/opt/alt/adb\n'));
        },
      );
      expect(await posixFallbackWhich.resolveTool('adb'), '/opt/alt/adb');
      expect(posixWhichCalls, ['/usr/bin/which', 'which']);

      // Parser edge cases: headerless adb output and AVDs starting with log words.
      final headerless = parseAdbDevices(
        'emu-5554\tdevice\tusb:1-1 model:Pixel_9\n',
      );
      expect(headerless.map((d) => (d.serial, d.state, d.model)), [
        ('emu-5554', 'device', 'Pixel_9'),
      ]);
      expect(
        parseAvdList(
          'INFO | Storing crashdata in: /tmp/crash\n'
          'INFO: something\n'
          'WARNING | harmless\n'
          'ERROR: nope\n'
          'DEBUG: trace\n'
          'info-api35\n'
          'debug-phone\n'
          'error-repro\n',
        ),
        ['info-api35', 'debug-phone', 'error-repro'],
      );

      final sdkRunner = ProcessRunner(
        isWindows: false,
        environment: {'ANDROID_HOME': '/opt/android-sdk'},
        fileExists: (path) async => path == '/opt/android-sdk/platform-tools/adb',
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async => fail('should not run which when ANDROID_HOME resolves'),
      );
      expect(
        await sdkRunner.resolveTool('adb'),
        '/opt/android-sdk/platform-tools/adb',
      );

      // 2. Panel must not spawn adb/emulator automatically on mount,
      // filters INFO | lines, skips unauthorized auto-select, blocks duplicate
      // AVD launches, times out + kills hanging processes, and kills on dispose.
      final calls =
          <({String exe, List<String> args, ProcessStartMode mode})>[];
      final hanging = <_FakeProcess>[];
      var adbMode = 'devices'; // devices | hang

      final panelRunner = ProcessRunner(
        isWindows: false,
        environment: const {'ANDROID_HOME': '/sdk'},
        fileExists: (path) async =>
            path == '/sdk/platform-tools/adb' ||
            path == '/sdk/emulator/emulator' ||
            path == '/sdk/cmdline-tools/latest/bin/android',
        commandTimeout: const Duration(milliseconds: 60),
        renderTimeout: const Duration(milliseconds: 60),
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          calls.add((exe: exe, args: args, mode: mode));
          if (exe == '/sdk/platform-tools/adb' &&
              args.isNotEmpty &&
              args.first == 'devices') {
            if (adbMode == 'hang') {
              final proc = _FakeProcess(hang: true);
              hanging.add(proc);
              return proc;
            }
            return _FakeProcess(
              stdoutBytes: utf8.encode(
                '* daemon not running; starting now at tcp:5037\n'
                'List of devices attached\n'
                'emu-5554\tunauthorized\tusb:1-1 model:Pixel_Unauth\n'
                'emu-5556\toffline\tusb:1-2 model:Pixel_Off\n',
              ),
            );
          }
          if (exe == '/sdk/emulator/emulator' && args.contains('-list-avds')) {
            return _FakeProcess(
              stdoutBytes: utf8.encode(
                'INFO | Storing crashdata in: /tmp/crash\n'
                'WARNING | Something harmless\n'
                'Pixel_8_API_35\n',
              ),
            );
          }
          if (exe == '/sdk/emulator/emulator' && args.contains('-avd')) {
            return _FakeProcess();
          }
          if (exe == '/sdk/platform-tools/adb' && args.contains('screencap')) {
            fail('must not screencap unauthorized or offline devices');
          }
          return _FakeProcess();
        },
      );

      final ctrl = _RpcController(backend: FakeNativeBackend());
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(
        _app(NativeSidecarsPanel(controller: ctrl, processRunner: panelRunner)),
      );
      await tester.pump();
      expect(calls, isEmpty);

      // Explicit Refresh resolves full paths and filters noise.
      await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
      await tester.pumpAndSettle();

      expect(
        calls.where((c) => c.exe == '/sdk/platform-tools/adb'),
        hasLength(1),
      );
      expect(find.text('Pixel_8_API_35'), findsOneWidget);
      expect(find.textContaining('INFO |'), findsNothing);
      expect(find.textContaining('WARNING |'), findsNothing);
      expect(find.textContaining('unauthorized'), findsWidgets);
      expect(find.text('Tap Refresh to capture device screen.'), findsNothing);

      // Repeated clicks on AVD chip spawn only one detached process.
      await tester.tap(find.text('Pixel_8_API_35'));
      await tester.pump();
      await tester.tap(find.text('Pixel_8_API_35'));
      await tester.pumpAndSettle();
      expect(
        calls.where(
          (c) =>
              c.exe == '/sdk/emulator/emulator' &&
              c.args.contains('-avd') &&
              c.mode == ProcessStartMode.detached,
        ),
        hasLength(1),
      );

      // Explicit Refresh clears _launchingAvds so the AVD chip is usable again.
      await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pixel_8_API_35'));
      await tester.pumpAndSettle();
      expect(
        calls.where(
          (c) =>
              c.exe == '/sdk/emulator/emulator' &&
              c.args.contains('-avd') &&
              c.mode == ProcessStartMode.detached,
        ),
        hasLength(2),
      );

      // Timeout kills hanging adb process and re-enables Refresh.
      adbMode = 'hang';
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await tester.pump();
      });
      expect(hanging, isNotEmpty);
      expect(hanging.first.killed, isTrue);
      final refreshBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip('Refresh ADB & AVDs'),
          matching: find.byType(IconButton),
        ).first,
      );
      expect(refreshBtn.onPressed, isNotNull);

      // Unmount/dispose kills an in-flight process immediately.
      final longRunner = ProcessRunner(
        isWindows: false,
        environment: const {'ANDROID_HOME': '/sdk'},
        fileExists: (path) async => path == '/sdk/platform-tools/adb',
        commandTimeout: const Duration(seconds: 30),
        startProcess: (
          exe,
          args, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          final proc = _FakeProcess(hang: true);
          hanging.add(proc);
          return proc;
        },
      );
      await tester.pumpWidget(
        _app(NativeSidecarsPanel(controller: ctrl, processRunner: longRunner)),
      );
      await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
      await tester.pump();
      await tester.pump();
      expect(hanging.length, 2);
      expect(hanging.last.killed, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(hanging.last.killed, isTrue);
    },
  );

  testWidgets('concurrent refresh and adb error preserve launching AVDs', (
    tester,
  ) async {
    var failAdb = false;
    Completer<int>? adbGate;
    Completer<Process>? launchGate;
    var avdLaunches = 0;

    final runner = ProcessRunner(
      isWindows: false,
      environment: const {'ANDROID_HOME': '/sdk'},
      fileExists: (path) async =>
          path == '/sdk/platform-tools/adb' ||
          path == '/sdk/emulator/emulator',
      startProcess: (
        exe,
        args, {
        workingDirectory,
        environment,
        mode = ProcessStartMode.normal,
        runInShell = false,
      }) async {
        if (exe == '/sdk/platform-tools/adb' && args.first == 'devices') {
          if (adbGate != null) {
            return _ControlledProcess(
              exitFuture: adbGate.future,
              stdoutText: 'List of devices attached\n',
            );
          }
          if (failAdb) {
            return _FakeProcess(exitCode: 1, stderrText: 'adb failed');
          }
          return _FakeProcess(
            stdoutBytes: utf8.encode('List of devices attached\n'),
          );
        }
        if (exe == '/sdk/emulator/emulator' && args.contains('-list-avds')) {
          return _FakeProcess(stdoutBytes: utf8.encode('Pixel_Race\n'));
        }
        if (exe == '/sdk/emulator/emulator' && args.contains('-avd')) {
          avdLaunches++;
          if (launchGate != null) return launchGate.future;
          return _FakeProcess();
        }
        return _FakeProcess();
      },
    );

    final ctrl = _RpcController(backend: FakeNativeBackend());
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      _app(NativeSidecarsPanel(controller: ctrl, processRunner: runner)),
    );
    await tester.pump();

    ActionChip avdChip() => tester.widget<ActionChip>(
      find.ancestor(
        of: find.text('Pixel_Race'),
        matching: find.byType(ActionChip),
      ),
    );

    // Seed AVDs with an initial successful refresh.
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNotNull);

    // 1. Start a refresh and click the AVD chip while refresh is in flight.
    adbGate = Completer<int>();
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await tester.pump();
    await tester.tap(find.text('Pixel_Race'));
    await tester.pumpAndSettle();
    expect(avdLaunches, 1);
    expect(avdChip().onPressed, isNull);

    // Completing the concurrent refresh must keep the newly launched AVD disabled.
    adbGate.complete(0);
    adbGate = null;
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNull);

    // 2. An adb failure on refresh must keep _launchingAvds disabled.
    failAdb = true;
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNull);

    // 3. A subsequent successful refresh clears the finished AVD launch.
    failAdb = false;
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNotNull);

    // 4. An AVD launch already in flight when refresh starts and finishes
    // must remain disabled.
    launchGate = Completer<Process>();
    await tester.tap(find.text('Pixel_Race'));
    await tester.pump();
    expect(avdLaunches, 2);
    expect(avdChip().onPressed, isNull);

    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNull);

    launchGate.complete(_FakeProcess());
    launchGate = null;
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNull);

    // 5. After that launch finishes, a successful refresh re-enables the chip.
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await tester.pumpAndSettle();
    expect(avdChip().onPressed, isNotNull);
  });

  testWidgets('preview scan runs off the ui isolate', (tester) async {
    final root = Directory.systemTemp.createTempSync('compose_scan_');
    addTearDown(() => root.deleteSync(recursive: true));

    void writeKt(String rel, String body) {
      final f = File(p.join(root.path, rel));
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(body);
    }

    writeKt('src/Good.kt', '@Preview\nfun GoodPreview() {}');
    writeKt('node_modules/pkg/Ignored.kt', '@Preview\nfun NmPreview() {}');
    writeKt('.gradle/cache/Ignored.kt', '@Preview\nfun GradlePreview() {}');
    writeKt('.hidden/Ignored.kt', '@Preview\nfun HiddenPreview() {}');
    writeKt('build/generated/Ignored.kt', '@Preview\nfun BuildPreview() {}');

    // Proof that scanning executes outside the caller's Zone/UI isolate.
    final found = await tester.runAsync(
      () => IOOverrides.runZoned(
        () => scanComposePreviewsInIsolate(root.path),
        createDirectory: (_) => throw StateError('must run off UI isolate'),
      ),
    );
    expect(found!.map((e) => e.fnName), ['GoodPreview']);

    // File limit counts only .kt files in mixed repos and traverses
    // subdirectories in lexicographical order.
    final mixedRoot = Directory.systemTemp.createTempSync('compose_mixed_');
    addTearDown(() => mixedRoot.deleteSync(recursive: true));
    for (var i = 0; i < 8; i++) {
      File(p.join(mixedRoot.path, 'asset_$i.txt')).writeAsStringSync('txt');
    }
    Directory(p.join(mixedRoot.path, 'a_dir')).createSync();
    Directory(p.join(mixedRoot.path, 'b_dir')).createSync();
    File(p.join(mixedRoot.path, 'a_dir', 'First.kt'))
        .writeAsStringSync('@Preview\nfun FirstPreview() {}');
    File(p.join(mixedRoot.path, 'b_dir', 'Second.kt'))
        .writeAsStringSync('@Preview\nfun SecondPreview() {}');
    File(p.join(mixedRoot.path, 'b_dir', 'Third.kt'))
        .writeAsStringSync('@Preview\nfun ThirdPreview() {}');
    final mixed = await tester.runAsync(
      () => scanComposePreviewsInIsolate(mixedRoot.path, maxFiles: 2),
    );
    expect(mixed!.map((e) => e.fnName), ['FirstPreview', 'SecondPreview']);

    // File limit stops scanning even when earlier .kt files have no @Preview.
    final limitedRoot = Directory.systemTemp.createTempSync('compose_limit_');
    addTearDown(() => limitedRoot.deleteSync(recursive: true));
    for (var i = 0; i < 6; i++) {
      File(p.join(limitedRoot.path, 'A$i.kt')).writeAsStringSync('fun No() {}');
    }
    File(p.join(limitedRoot.path, 'Z.kt'))
        .writeAsStringSync('@Preview\nfun LatePreview() {}');
    final limited = await tester.runAsync(
      () => scanComposePreviewsInIsolate(limitedRoot.path, maxFiles: 4),
    );
    expect(limited, isEmpty);

    // Visited-entry limit stops traversal before reaching later .kt files.
    final visitedRoot = Directory.systemTemp.createTempSync('compose_visited_');
    addTearDown(() => visitedRoot.deleteSync(recursive: true));
    for (var i = 0; i < 4; i++) {
      File(p.join(visitedRoot.path, 'a_$i.txt')).writeAsStringSync('txt');
    }
    File(p.join(visitedRoot.path, 'z_late.kt'))
        .writeAsStringSync('@Preview\nfun TooLate() {}');
    final visitedLimited = await tester.runAsync(
      () => scanComposePreviewsInIsolate(
        visitedRoot.path,
        maxFiles: 100,
        maxVisitedEntries: 3,
      ),
    );
    expect(visitedLimited, isEmpty);

    // Lazy trigger: panel does not scan until Compose Preview tab is opened.
    var scanCalls = 0;
    final ctrl = _RpcController(backend: FakeNativeBackend());
    addTearDown(ctrl.dispose);
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeWorkspaceUri: pathToFileUri(root.path)),
    );
    await tester.pumpWidget(
      _app(
        NativeSidecarsPanel(
          controller: ctrl,
          processRunner: ProcessRunner(
            environment: const {},
            fileExists: (_) async => false,
          ),
          previewScanner: (path) async {
            scanCalls++;
            return [(filePath: p.join(path, 'src/Good.kt'), fnName: 'Good')];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(scanCalls, 0);

    await tester.tap(find.text('Compose Preview'));
    await tester.pumpAndSettle();
    expect(scanCalls, 1);
    expect(find.text('Good'), findsOneWidget);
  });

  testWidgets(
    'marketplace search debounces and http fallback keeps sort and shelf',
    (tester) async {
      final body = jsonEncode({
        'shelves': [
          {
            'id': 'tools',
            'displayName': 'Tools',
            'memberIds': ['alpha', 'beta', 'delta'],
          },
          {
            'id': 'themes',
            'displayName': 'Themes',
            'memberIds': ['gamma'],
          },
        ],
        'customizations': [
          {
            'id': 'alpha',
            'displayName': 'Mid Tool',
            'description': 'First tool',
            'installCount': 10,
            'updatedAt': '2026-11-01T00:00:00Z',
          },
          {
            'id': 'beta',
            'displayName': 'Zeta Tool',
            'description': 'Second tool',
            'installCount': 500,
            'updatedAt': '2026-06-01T00:00:00Z',
          },
          {
            'id': 'delta',
            'displayName': 'Alpha Tool',
            'description': 'Third tool',
            'installCount': 100,
            'updatedAt': '2026-01-01T00:00:00Z',
          },
          {
            'id': 'gamma',
            'displayName': 'Beta Theme',
            'description': 'Color theme',
            'installCount': 999,
            'updatedAt': '2026-12-01T00:00:00Z',
          },
        ],
      });

      final ctrl = _RpcController(backend: FakeNativeBackend(serverState: 'stopped'));
      addTearDown(ctrl.dispose);

      await HttpOverrides.runZoned(() async {
        await ctrl.loadMarketplace(
          groupId: 'tools',
          sort: 'MARKETPLACE_SORT_MOST_INSTALLED',
          force: true,
        );
        expect(ctrl.marketplaceItems.map((e) => e.id), [
          'beta',
          'delta',
          'alpha',
        ]);

        await ctrl.loadMarketplace(
          groupId: 'tools',
          sort: 'MARKETPLACE_SORT_NAME',
          force: true,
        );
        expect(ctrl.marketplaceItems.map((e) => e.id), [
          'delta',
          'alpha',
          'beta',
        ]);

        await ctrl.loadMarketplace(
          groupId: 'tools',
          sort: 'MARKETPLACE_SORT_NEWEST',
          force: true,
        );
        expect(ctrl.marketplaceItems.map((e) => e.id), [
          'alpha',
          'beta',
          'delta',
        ]);

        await ctrl.loadMarketplace(
          groupId: '',
          sort: 'MARKETPLACE_SORT_MOST_INSTALLED',
          force: true,
        );
        expect(ctrl.marketplaceItems.map((e) => e.id), [
          'gamma',
          'beta',
          'delta',
          'alpha',
        ]);
      }, createHttpClient: (_) => _FakeHttpClient(body));

      // Equal/missing timestamps sort deterministically by displayName then id.
      final tiedBody = jsonEncode({
        'customizations': [
          {'id': 'z-id', 'displayName': 'Same Name'},
          {'id': 'a-id', 'displayName': 'Same Name'},
          {'id': 'b-id', 'displayName': 'Alpha First'},
        ],
      });
      await HttpOverrides.runZoned(() async {
        await ctrl.loadMarketplace(
          sort: 'MARKETPLACE_SORT_NEWEST',
          force: true,
        );
        expect(ctrl.marketplaceItems.map((e) => e.id), [
          'b-id',
          'a-id',
          'z-id',
        ]);
      }, createHttpClient: (_) => _FakeHttpClient(tiedBody));

      // Search field ignores selection-only changes, debounces text edits,
      // and Featured cards trigger shelf selection on tap.
      final marketCtrl = _RpcController(
        backend: FakeNativeBackend(serverState: 'running'),
        handlers: {
          'SearchMarketplace': (_) async => const {
            'customizations': [],
            'shelves': [
              {
                'id': 'tools',
                'displayName': 'Tools',
                'memberIds': ['alpha'],
              },
            ],
          },
          'GetMarketplaceFeatured': (_) async => const {
            'featuredCards': [
              {
                'id': 'tools',
                'eyebrow': 'Pick',
                'displayName': 'Featured Tools',
                'description': 'Browse tool plugins',
              },
            ],
          },
        },
      );
      addTearDown(marketCtrl.dispose);
      await tester.runAsync(() async {
        await marketCtrl.initialize();
        await pumpEventQueue();
      });
      marketCtrl.calls.clear();

      await tester.pumpWidget(
        _app(
          ExtensionsPage(
            controller: marketCtrl,
            initialTab: 4,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final initialCalls = marketCtrl.calls
          .where((c) => c.$1 == 'SearchMarketplace')
          .length;
      expect(initialCalls, 1);

      final field = tester.widget<TextField>(find.byType(TextField));
      final textCtrl = field.controller!;
      textCtrl.text = 'abc';
      await tester.pump(const Duration(milliseconds: 100));
      // Not fired yet (debounce 280ms).
      expect(
        marketCtrl.calls.where((c) => c.$1 == 'SearchMarketplace'),
        hasLength(initialCalls),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        marketCtrl.calls.where((c) => c.$1 == 'SearchMarketplace'),
        hasLength(initialCalls + 1),
      );

      // Moving cursor/selection without changing text must not trigger search.
      textCtrl.selection = const TextSelection.collapsed(offset: 1);
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        marketCtrl.calls.where((c) => c.$1 == 'SearchMarketplace'),
        hasLength(initialCalls + 1),
      );

      // Clearing search shows Featured card; tapping it selects its shelf.
      textCtrl.text = '';
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      final beforeFeaturedTap = marketCtrl.calls
          .where((c) => c.$1 == 'SearchMarketplace')
          .length;
      await tester.tap(find.text('Featured Tools'));
      await tester.pumpAndSettle();
      final searchAfterFeatured = marketCtrl.calls
          .where((c) => c.$1 == 'SearchMarketplace')
          .toList();
      expect(searchAfterFeatured, hasLength(beforeFeaturedTap + 1));
      expect(searchAfterFeatured.last.$2['groupId'], 'tools');
    },
  );

  test('workspace-bound lists refresh on workspace change', () async {
    final backend = _LowPluginsBackend(
      models: [_modelJson('model-a', 'Model A', recommended: true)],
      conversations: {
        'local-c': {'summary': 'Local', 'isCloud': false},
        'cloud-c': {'summary': 'Cloud', 'isCloud': true, 'cloud': true},
      },
      trackedWorkspaces: [
        {'workspaceUri': 'file:///ws-a'},
        {'workspaceUri': 'file:///ws-b'},
      ],
    );
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await pumpUntil(
      () =>
          ctrl.models.isNotEmpty &&
          ctrl.trackedWorkspaces.length == 2 &&
          backend.calls.any((c) => c.method == 'GetSlashCommands'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    await ctrl.openWorkspace('file:///ws-a');
    await pumpUntil(
      () => ctrl.slashCommands.any((c) => c.name == '/ws-a-cmd'),
    );
    backend.calls.clear();

    // Switching to already-tracked workspace B refreshes all workspace lists
    // and clears stale slash commands when GetSlashCommands fails.
    backend.failSlash = true;
    await ctrl.openWorkspace('file:///ws-b');
    await pumpUntil(
      () =>
          backend.calls.any((c) => c.method == 'GetAllSkills') &&
          backend.calls.any((c) => c.method == 'GetAllRules') &&
          backend.calls.any((c) => c.method == 'GetAllWorkflows') &&
          backend.calls.any((c) => c.method == 'ListTriggers') &&
          backend.calls.any((c) => c.method == 'GetSidecars') &&
          backend.calls.any((c) => c.method == 'GetMcpServerStates') &&
          backend.calls.any((c) => c.method == 'GetSlashCommands'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(ctrl.slashCommands, isEmpty);

    // Recover commands on local conversation, then switch to cloud conversation.
    backend.failSlash = false;
    backend.slashCommands = const [
      {'name': '/local-cmd', 'description': 'Local'},
    ];
    await ctrl.selectConversation('local-c');
    await ctrl.refreshSlashCommands(force: true);
    expect(ctrl.slashCommands.map((c) => c.name), ['/local-cmd']);

    final beforeCloud = backend.calls
        .where((c) => c.method == 'GetSlashCommands')
        .length;
    await ctrl.selectConversation('cloud-c');
    await pumpUntil(
      () =>
          backend.calls.where((c) => c.method == 'GetSlashCommands').length ==
          beforeCloud + 1,
    );
    final cloudPlanner =
        (backend.calls
                .where((c) => c.method == 'GetSlashCommands')
                .last
                .body['cascadeConfig'] as Map)['plannerConfig']
            as Map;
    expect(cloudPlanner.containsKey('toolConfig'), isFalse);

    // Changing useAiCredits refreshes slash commands too.
    final beforeCredits = backend.calls
        .where((c) => c.method == 'GetSlashCommands')
        .length;
    await ctrl.updateGeminiUserSettings(
      ctrl.geminiUserSettings.copyWith(useAiCredits: true),
    );
    await pumpUntil(
      () =>
          backend.calls.where((c) => c.method == 'GetSlashCommands').length ==
          beforeCredits + 1,
    );
    final creditsPlanner =
        (backend.calls
                .where((c) => c.method == 'GetSlashCommands')
                .last
                .body['cascadeConfig'] as Map)['plannerConfig']
            as Map;
    expect(creditsPlanner['useAiCredits'], isTrue);
    await pumpEventQueue();
  });

  test('needsAuth heuristic ignores unrelated error text', () {
    expect(
      const McpServerItem(name: 'a', status: 'AUTHENTICATED').needsAuth,
      isFalse,
    );
    expect(
      const McpServerItem(
        name: 'b',
        status: 'MCP_SERVER_STATUS_AUTHORIZED',
      ).needsAuth,
      isFalse,
    );
    expect(
      const McpServerItem(
        name: 'c',
        status: 'MCP_SERVER_STATUS_ERROR',
        error: 'authentication failed in header',
      ).needsAuth,
      isFalse,
    );
    expect(
      const McpServerItem(
        name: 'd',
        status: 'CONNECTED',
        authUrl: 'https://example.com/oauth',
        hasAuthToken: true,
      ).needsAuth,
      isFalse,
    );
    expect(
      const McpServerItem(
        name: 'e',
        status: 'MCP_SERVER_STATUS_NEEDS_AUTH',
        disabled: true,
      ).needsAuth,
      isFalse,
    );
    expect(
      const McpServerItem(
        name: 'f',
        status: 'MCP_SERVER_STATUS_NEEDS_AUTH',
      ).needsAuth,
      isTrue,
    );
    expect(
      const McpServerItem(name: 'g', status: 'NEEDS_AUTH').needsAuth,
      isTrue,
    );
    expect(
      const McpServerItem(
        name: 'h',
        status: 'DISCONNECTED',
        authUrl: 'https://example.com/oauth',
        hasAuthToken: false,
      ).needsAuth,
      isTrue,
    );
    expect(
      const McpServerItem(
        name: 'i',
        status: 'CONNECTED',
        needsPluginSignIn: true,
      ).needsAuth,
      isTrue,
    );
  });

  testWidgets('long text inside wrap rows does not overflow', (tester) async {
    final longName = 'VeryLongUnbreakableIdentifier_${'X' * 120}';
    final ctrl = _RpcController(backend: FakeNativeBackend());
    addTearDown(ctrl.dispose);

    final grant = PluginPermissionGrantInfo(
      grant: 'net',
      actionLabel: longName,
      resourceName: 'https://example.com/$longName',
      scope: 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
    );
    final sidecar = SidecarStatusItem(
      sidecarId: 'plugin/$longName',
      displayName: longName,
      description: 'Sidecar description',
      status: 'SIDECAR_STATUS_RUNNING',
    );
    const plugin = PluginItem(id: 'plugin', name: 'plugin');

    Widget scaled(Widget child) => _app(
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(2.0),
          ),
          child: child,
        ),
      ),
    );

    await tester.pumpWidget(
      scaled(
        SizedBox(
          width: 240,
          child: SingleChildScrollView(
            child: Column(
              children: [
                Builder(
                  builder: (context) => buildPermissionsSection(
                    context,
                    ctrl,
                    [grant],
                    loadingGrants: false,
                  ),
                ),
                Builder(
                  builder: (context) => buildSidecarsSection(
                    context,
                    ctrl,
                    plugin,
                    [sidecar],
                    onOpenSidecar: null,
                    showLogs: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Also test automations.dart with the same long sidecar displayName.
    ctrl.pushSidecars([
      {
        'sidecarId': 'plugin/$longName',
        'displayName': longName,
        'status': 'SIDECAR_STATUS_RUNNING',
        'description': 'Sidecar description',
      },
    ]);
    await tester.pumpWidget(
      scaled(
        SizedBox(
          width: 240,
          height: 400,
          child: Builder(
            builder: (context) => buildAutomationList(
              context,
              ctrl,
              onBackToChat: () {},
              onOpenSidecar: null,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
