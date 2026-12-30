import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/core/updates/backend.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/layout_fixtures.dart';

class _PerfStreamHandle {
  _PerfStreamHandle({
    required this.profileId,
    required this.cascadeId,
    required this.onMessage,
  });

  final String profileId;
  final String cascadeId;
  final void Function(Map<String, dynamic> payload) onMessage;

  void emitStatus(
    String status, {
    List<int>? indices,
    List<Map<String, dynamic>>? steps,
  }) {
    final mainUpdate = <String, dynamic>{'status': status};
    if (indices != null && steps != null) {
      mainUpdate['stepsUpdate'] = {'indices': indices, 'steps': steps};
    }
    onMessage({
      'update': {
        'conversationId': cascadeId,
        'mainTrajectoryUpdate': mainUpdate,
      },
    });
  }
}

class _PerfClusterHost implements ClusterHost {
  _PerfClusterHost({required this.accounts, this.onSendMessage});

  @override
  final List<AccountProfile> accounts;

  final void Function(
    String profileId,
    String cascadeId,
    _PerfStreamHandle stream,
  )?
  onSendMessage;

  final Map<String, _PerfStreamHandle> streamsByCascade = {};
  final List<({String profileId, String method, Map<String, dynamic> body})>
  rpcLog = [];
  List<Map<String, dynamic>> Function(String cascadeId)? pollStepsFactory;
  String? pollStatus;
  final Completer<void> _noop = Completer<void>()..complete();
  int _cascadeSeq = 0;

  @override
  AccountProfile get activeAccount => accounts.first;

  @override
  List<FileDiffItem> get activeDiffs => const [];

  @override
  List<WorkspaceEntry> get dirEntries => const [];

  @override
  String get effectivePermissionPreset =>
      'AGENT_PERMISSION_PRESET_REQUEST_REVIEW';

  @override
  bool isQuotaProbeWorker(String profileId) => false;

  @override
  void logDiag(String level, String tag, String message) {}

  @override
  String? get logFilePath => null;

  @override
  String? get openedFileUri => null;

  @override
  String get plannerMode => 'default';

  @override
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    rpcLog.add((profileId: profileId, method: method, body: body));
    switch (method) {
      case 'GetAuthStatus':
        return {
          'authStatus': {'hasValidAuth': true},
        };
      case 'RetrieveUserQuotaSummary':
        return {
          'groups': [
            {
              'displayName': 'Gemini',
              'buckets': [
                {'window': '5h', 'remainingFraction': 0.9},
              ],
            },
          ],
        };
      case 'StartCascade':
        final cid = 'cid_${profileId}_${++_cascadeSeq}';
        return {'cascadeId': cid, 'trajectoryId': 'traj_$cid'};
      case 'SendUserCascadeMessage':
        final cid = body['cascadeId']?.toString() ?? '';
        final stream = streamsByCascade[cid];
        if (stream != null && onSendMessage != null) {
          scheduleMicrotask(() => onSendMessage!(profileId, cid, stream));
        }
        return const {};
      case 'GetCascadeTrajectorySteps':
        final cid = body['cascadeId']?.toString() ?? '';
        final result = <String, dynamic>{
          'steps': pollStepsFactory?.call(cid) ?? const [],
        };
        if (pollStatus != null) result['status'] = pollStatus;
        return result;
      case 'GetAllCascadeTrajectories':
        return const {'trajectorySummaries': <String, dynamic>{}};
      case 'CancelCascadeInvocation':
        return const {};
      default:
        return const {};
    }
  }

  @override
  void Function() pinPoolRoute(String profileId) => () {};

  @override
  ServerStatus poolWorkerStatusFor(String profileId) =>
      const ServerStatus(state: 'running', port: 9100, pid: 1234);

  @override
  Map<String, ServerStatus> get poolWorkerStatuses => {
    for (final acc in accounts) acc.id: poolWorkerStatusFor(acc.id),
  };

  @override
  Future<Map<String, dynamic>> readPreflightQuota(String id) =>
      poolRpc(id, 'RetrieveUserQuotaSummary');

  @override
  Future<void> refreshActiveDiffs() => _noop.future;

  @override
  List<ModelOption> get models => const [];

  @override
  ModelOption? get selectedModelOption => null;

  @override
  ClientSettings get settings =>
      ClientSettings(activeAccountId: accounts.first.id, accounts: accounts);

  @override
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  }) {
    final cid = body['conversationId']?.toString() ?? '';
    streamsByCascade[cid] = _PerfStreamHandle(
      profileId: profileId,
      cascadeId: cid,
      onMessage: onMessage,
    );
  }

  @override
  ServerStatus startPoolWorker(String profileId) =>
      poolWorkerStatusFor(profileId);

  @override
  void stopAllPoolWorkers() {}

  @override
  void stopPoolStream(String streamId) {}

  @override
  void stopPoolWorker(String profileId) {}

  @override
  VcsState get vcsState => const VcsState();
}

const _oneAccount = [
  AccountProfile(id: 'a', appDataDir: 'a', label: 'Node A', email: 'a@test'),
];

class _ChunkedArchiveClient implements HttpClient {
  _ChunkedArchiveClient(this.bytes, {required this.chunks});

  final List<int> bytes;
  final int chunks;

  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _ChunkedArchiveRequest(bytes, chunks: chunks);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ChunkedArchiveRequest implements HttpClientRequest {
  _ChunkedArchiveRequest(this.bytes, {required this.chunks});

  final List<int> bytes;
  final int chunks;

  @override
  final HttpHeaders headers = _NoopHeaders();

  @override
  Future<HttpClientResponse> close() async =>
      _ChunkedArchiveResponse(bytes, chunks: chunks);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ChunkedArchiveResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _ChunkedArchiveResponse(this.bytes, {required this.chunks});

  final List<int> bytes;
  final int chunks;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => bytes.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final controller = StreamController<List<int>>();
    scheduleMicrotask(() async {
      final chunkSize = (bytes.length / chunks).ceil();
      var sent = 0;
      while (sent < bytes.length) {
        final end = (sent + chunkSize).clamp(0, bytes.length);
        controller.add(bytes.sublist(sent, end));
        sent = end;
        await Future<void>.delayed(const Duration(microseconds: 500));
      }
      await controller.close();
    });
    return controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailingHttpClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    throw const SocketException('simulated offline');
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('cluster notifications are throttled to 150 ms', (tester) async {
    late _PerfStreamHandle activeStream;
    final started = Completer<void>();
    final host = _PerfClusterHost(
      accounts: _oneAccount,
      onSendMessage: (profileId, cid, stream) {
        activeStream = stream;
        stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
        if (!started.isCompleted) started.complete();
      },
    );
    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    final runFuture = harness.startRun('throttle burst');
    await tester.pump();
    expect(started.isCompleted, isTrue);

    var notifications = 0;
    harness.addListener(() => notifications++);

    for (var i = 1; i <= 100; i++) {
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_RUNNING',
            'plannerResponse': {'response': 'chunk $i'},
          },
        ],
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
    // Wait for trailing flush window.
    await tester.pump(const Duration(milliseconds: 200));

    expect(
      notifications,
      lessThanOrEqualTo(8),
      reason: 'Expected <= 8 notifications for 100 updates in 1s, got $notifications',
    );
    expect(harness.slices.single.outputText, 'chunk 100');

    // Terminal update must flush immediately without waiting for throttle window.
    notifications = 0;
    activeStream.emitStatus(
      'CASCADE_RUN_STATUS_RUNNING',
      indices: [0],
      steps: [
        {
          'status': 'CORTEX_STEP_STATUS_RUNNING',
          'plannerResponse': {'response': 'prefinal'},
        },
      ],
    );
    activeStream.emitStatus(
      'CASCADE_RUN_STATUS_IDLE',
      indices: [0],
      steps: [
        {
          'status': 'CORTEX_STEP_STATUS_DONE',
          'plannerResponse': {'response': 'final answer'},
        },
      ],
    );
    await tester.pump();
    await runFuture;

    expect(harness.slices.single.status, HarnessNodeRunStatus.completed);
    expect(harness.slices.single.outputText, 'final answer');
    expect(notifications, greaterThan(0));
  });

  testWidgets('poll without changes does not replace slices', (tester) async {
    late _PerfStreamHandle activeStream;
    final started = Completer<void>();
    final host = _PerfClusterHost(
      accounts: _oneAccount,
      onSendMessage: (profileId, cid, stream) {
        activeStream = stream;
        stream.emitStatus(
          'CASCADE_RUN_STATUS_RUNNING',
          indices: [0],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_RUNNING',
              'plannerResponse': {'response': 'stable text'},
            },
          ],
        );
        if (!started.isCompleted) started.complete();
      },
    );
    host.pollStatus = 'CASCADE_RUN_STATUS_RUNNING';
    host.pollStepsFactory = (_) => [
      {
        'status': 'CORTEX_STEP_STATUS_RUNNING',
        'plannerResponse': {'response': 'stable text'},
      },
    ];

    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    final runFuture = harness.startRun('steady poll');
    await tester.pump();
    expect(started.isCompleted, isTrue);

    // Let any initial trailing throttle timer finish.
    await tester.pump(const Duration(milliseconds: 200));

    final sliceBefore = harness.slices.single;
    var notifications = 0;
    harness.addListener(() => notifications++);

    // Trigger 3 poll ticks (3s, 6s, 9s) with identical JSON payload.
    await tester.pump(const Duration(seconds: 9));
    final pollCalls = host.rpcLog
        .where((e) => e.method == 'GetCascadeTrajectorySteps')
        .length;
    expect(pollCalls, greaterThanOrEqualTo(2));
    expect(identical(harness.slices.single, sliceBefore), isTrue);
    expect(notifications, 0);

    // Unchanged stream step update also keeps slice object and sends no notification.
    activeStream.emitStatus(
      'CASCADE_RUN_STATUS_RUNNING',
      indices: [0],
      steps: [
        {
          'status': 'CORTEX_STEP_STATUS_RUNNING',
          'plannerResponse': {'response': 'stable text'},
        },
      ],
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(identical(harness.slices.single, sliceBefore), isTrue);
    expect(notifications, 0);

    // Verify GetAllCascadeTrajectories poll includes excludeSubtrajectories.
    host.pollStatus = null;
    await tester.pump(const Duration(seconds: 3));
    final allTrajCalls = host.rpcLog
        .where((e) => e.method == 'GetAllCascadeTrajectories')
        .toList();
    expect(allTrajCalls, isNotEmpty);
    expect(allTrajCalls.last.body['excludeSubtrajectories'], isTrue);

    activeStream.emitStatus(
      'CASCADE_RUN_STATUS_IDLE',
      indices: [0],
      steps: [
        {
          'status': 'CORTEX_STEP_STATUS_DONE',
          'plannerResponse': {'response': 'done'},
        },
      ],
    );
    await runFuture;
    expect(harness.slices.single.status, HarnessNodeRunStatus.completed);
  });

  test(
    'backend download progress notifies at most every 100 ms',
    () async {
      final tmp = Directory.systemTemp.createTempSync('agy_perf_dl_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final root = Directory(p.join(tmp.path, 'backends'));
      final binFile = File(
        p.join(tmp.path, 'package', 'resources', 'bin', 'language_server'),
      )..createSync(recursive: true);
      File('/bin/true').copySync(binFile.path);
      final archive = File(p.join(tmp.path, 'package.tar.gz'));
      final tarRes = await Process.run('tar', [
        '-czf',
        archive.path,
        '-C',
        tmp.path,
        'package',
      ]);
      expect(tarRes.exitCode, 0, reason: tarRes.stderr.toString());
      final bytes = archive.readAsBytesSync();

      const release = HubReleaseInfo(
        version: '2.9.0',
        executionId: 'exec-perf',
      );
      final chunkProgressEvents = <double?>[];
      var elapsedReads = 0;
      Duration fakeElapsed() {
        // Call 0 initializes lastProgressAt at 0 ms; each chunk advances 2 ms so
        // 100 chunks span 200 ms and emit only at ~100 ms plus completion (1.0).
        final ms = elapsedReads == 0 ? 0 : elapsedReads * 2;
        elapsedReads++;
        return Duration(milliseconds: ms);
      }

      final installed = await HttpOverrides.runZoned(
        () => installLanguageServerVersion(
          release,
          managedRootOverride: root,
          elapsedOverride: fakeElapsed,
          onProgress: (stage, progress) {
            if (stage.startsWith('Downloading v')) {
              chunkProgressEvents.add(progress);
            }
          },
        ),
        createHttpClient: (_) => _ChunkedArchiveClient(bytes, chunks: 100),
      );
      expect(File(installed).existsSync(), isTrue);
      expect(elapsedReads, greaterThan(50));
      expect(
        chunkProgressEvents.length,
        lessThanOrEqualTo(3),
        reason:
            'Expected <= 3 throttled download chunk progress events, got ${chunkProgressEvents.length}',
      );
      expect(chunkProgressEvents.last, 1.0);
    },
    skip: !Platform.isLinux ? 'Requires Linux tar and /bin/true' : false,
    tags: const ['system'],
  );

  test(
    'backend check error path scans off the ui isolate',
    () async {
      final tmp = Directory.systemTemp.createTempSync('agy_perf_scan_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final root = Directory(p.join(tmp.path, 'backends'))..createSync();
      final verDir = Directory(p.join(root.path, '1.2.3'))..createSync();
      final bin = File(p.join(verDir.path, languageServerBinaryName()))
        ..writeAsStringSync('stub');
      File(p.join(verDir.path, 'version.txt')).writeAsStringSync('1.2.3');
      File(p.join(verDir.path, '.install-size'))
          .writeAsStringSync('${bin.lengthSync()}');

      final session = ServerSession()
        ..settings = ClientSettings(managedBackendsDir: root.path);
      final updates = BackendUpdates(
        session: session,
        notify: (_, {bool shellVisible = false}) {},
        readManagedBackendsOverrideDir: () => root,
        readActiveBackendBinaryPath: () => bin.path,
        backend: FakeNativeBackend(),
        setInAppNotice: (_) {},
        updateClientSettings: (_) {},
        saveClientSettings: (_, {bool notify = true}) async => true,
        startServer: ({String? binaryPath}) {},
        callInstallAndSwitchBackendVersion: (_) async {},
        launchExternalUrl: (_) async {},
      );

      var syncedIoOnUiIsolate = false;
      await IOOverrides.runZoned(
        () => HttpOverrides.runZoned(() async {
          final future = updates.checkBackendUpdates(silent: false);
          expect(updates.backendUpdateStatus.installedBackends, isEmpty);
          await future;
        }, createHttpClient: (_) => _FailingHttpClient()),
        statSync: (path) {
          if (path.startsWith(root.path)) {
            syncedIoOnUiIsolate = true;
          }
          return FileStat.statSync(path);
        },
        createDirectory: (path) {
          if (path.startsWith(root.path)) {
            syncedIoOnUiIsolate = true;
          }
          return Directory(path);
        },
      );

      expect(
        syncedIoOnUiIsolate,
        isFalse,
        reason: 'catch path must scan installed backends via Isolate.run',
      );
      expect(updates.backendUpdateStatus.hasError, isTrue);
      expect(updates.backendUpdateStatus.currentVersion, '1.2.3');
      expect(
        updates.backendUpdateStatus.installedBackends.map((b) => b.version),
        contains('1.2.3'),
      );
    },
  );

  testWidgets(
    'large slice list uses lazy CustomScrollView + SliverList.builder and preserves expanded state',
    (tester) async {
      final controller = LayoutSweepController();
      addTearDown(controller.dispose);
      final slices = [
        for (var i = 0; i < 30; i++)
          HarnessSlice(
            profileId: 'acc_$i',
            accountLabel: 'Worker $i',
            title: 'Slice title $i',
            prompt: 'Task $i',
            status: HarnessNodeRunStatus.completed,
            outputText: 'Output text for slice $i',
          ),
      ];
      controller.harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'many-slices',
          timestamp: DateTime(2026, 1, 1),
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'Many slices',
          phase: HarnessPhase.completed,
          slices: slices,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 440,
              height: 820,
              child: AccountHarnessPanel(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollViewFinder = find.byType(CustomScrollView);
      expect(scrollViewFinder, findsOneWidget);
      expect(find.byType(ListView), findsNothing);
      final scrollableFinder = find
          .descendant(
            of: scrollViewFinder,
            matching: find.byType(Scrollable),
          )
          .first;
      expect(find.text('Slice title 29'), findsNothing);

      await tester.scrollUntilVisible(
        find.text('Slice title 0'),
        300,
        scrollable: scrollableFinder,
      );
      await tester.pumpAndSettle();
      expect(find.text('Slice title 0'), findsOneWidget);

      await tester.ensureVisible(find.text('Slice title 0'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Slice title 0'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Output text for slice 0'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('Slice title 29'),
        400,
        scrollable: scrollableFinder,
      );
      await tester.pumpAndSettle();
      expect(find.text('Slice title 29'), findsOneWidget);
      expect(find.text('Slice title 0'), findsNothing);

      await tester.scrollUntilVisible(
        find.text('Slice title 0'),
        -400,
        scrollable: scrollableFinder,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Output text for slice 0'), findsOneWidget);
    },
  );

  for (final viewportHeight in [400.0, 600.0]) {
    testWidgets(
      'large slice list stays lazy without overflow at height ${viewportHeight.toInt()}px and 2x text scale',
      (tester) async {
        tester.view.physicalSize = Size(440, viewportHeight);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final controller = LayoutSweepController();
        addTearDown(controller.dispose);
        final slices = [
          for (var i = 0; i < 30; i++)
            HarnessSlice(
              profileId: 'acc_$i',
              accountLabel: 'Worker $i',
              title: 'Slice title $i',
              prompt: 'Task $i',
              status: HarnessNodeRunStatus.completed,
              outputText: 'Output text for slice $i',
            ),
        ];
        controller.harness.loadHistoryRun(
          HarnessRunRecord(
            id: 'many-slices-small-${viewportHeight.toInt()}',
            timestamp: DateTime(2026, 1, 1),
            mode: HarnessMode.broadcast,
            workspaceMode: HarnessWorkspaceMode.readOnly,
            prompt: 'Many slices small viewport',
            phase: HarnessPhase.completed,
            slices: slices,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2.0),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: SizedBox(
                width: 440,
                height: viewportHeight,
                child: AccountHarnessPanel(controller: controller),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final scrollViewFinder = find.byType(CustomScrollView);
        expect(scrollViewFinder, findsOneWidget);
        expect(find.byType(ListView), findsNothing);
        expect(find.text('Slice title 29'), findsNothing);

        final scrollableFinder = find
            .descendant(
              of: scrollViewFinder,
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('Slice title 29'),
          400,
          scrollable: scrollableFinder,
          maxScrolls: 120,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Slice title 29'), findsOneWidget);
        expect(find.text('Slice title 0'), findsNothing);
      },
    );
  }

  testWidgets(
    'waiting AskQuestionCard keeps answer draft when scrolled past cacheExtent',
    (tester) async {
      final accounts = [
        for (var i = 0; i < 20; i++)
          AccountProfile(
            id: 'acc_$i',
            appDataDir: 'acc_$i',
            label: 'Worker $i',
          ),
      ];
      final streams = <String, _PerfStreamHandle>{};
      final startedAll = Completer<void>();
      var startedCount = 0;
      final host = _PerfClusterHost(
        accounts: accounts,
        onSendMessage: (profileId, cid, stream) {
          streams[profileId] = stream;
          if (profileId == 'acc_0') {
            stream.emitStatus(
              'CASCADE_RUN_STATUS_RUNNING',
              indices: [0],
              steps: [
                {
                  'index': 0,
                  'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
                  'status': 'CORTEX_STEP_STATUS_WAITING',
                  'requestedInteraction': {
                    'askQuestion': {
                      'questions': [
                        {
                          'question': 'Deploy target?',
                          'options': [
                            {'id': 'staging', 'text': 'Staging'},
                            {'id': 'prod', 'text': 'Production'},
                          ],
                        },
                      ],
                    },
                  },
                },
              ],
            );
          } else {
            stream.emitStatus(
              'CASCADE_RUN_STATUS_IDLE',
              indices: [0],
              steps: [
                {
                  'status': 'CORTEX_STEP_STATUS_DONE',
                  'plannerResponse': {'response': 'Done $profileId'},
                },
              ],
            );
          }
          startedCount++;
          if (startedCount == accounts.length && !startedAll.isCompleted) {
            startedAll.complete();
          }
        },
      );
      final harness = AccountHarnessOrchestrator(host);
      addTearDown(harness.dispose);
      final controller = _OverrideHarnessController(harness);
      addTearDown(controller.dispose);
      harness.setMode(HarnessMode.broadcast);
      harness.setAutoSleepMinutes(0);
      harness.selectAllProfiles();

      final runFuture = harness.startRun('ask keep-alive');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(startedAll.isCompleted, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 440,
              height: 600,
              child: AccountHarnessPanel(controller: controller),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final scrollableFinder = find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('Deploy target?'),
        300,
        scrollable: scrollableFinder,
        maxScrolls: 120,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.ensureVisible(find.text('Staging'));
      await tester.pump();
      await tester.tap(find.text('Staging'));
      await tester.pump();

      // Pass 1: scroll far past cacheExtent and confirm radio selection survived.
      final lastSliceFinder = find.byKey(const ValueKey('cluster_slice_acc_19'));
      await tester.scrollUntilVisible(
        lastSliceFinder,
        400,
        scrollable: scrollableFinder,
        maxScrolls: 120,
      );
      await tester.pump();
      expect(lastSliceFinder, findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('Deploy target?'),
        -400,
        scrollable: scrollableFinder,
        maxScrolls: 120,
      );
      await tester.pump();
      final selectedOptionSemantics = tester.widget<Semantics>(
        find
            .ancestor(
              of: find.text('Staging'),
              matching: find.byWidgetPredicate(
                (w) => w is Semantics && w.properties.inMutuallyExclusiveGroup == true,
              ),
            )
            .first,
      );
      expect(selectedOptionSemantics.properties.selected, isTrue);
      expect(find.byIcon(Symbols.radio_button_checked_rounded), findsOneWidget);

      // Pass 2: typing into "Other" clears single-select radio (UR-22) and draft survives scroll.
      final writeInFinder = find.widgetWithText(TextField, 'Other (optional)…');
      await tester.ensureVisible(writeInFinder);
      await tester.pump();
      await tester.enterText(writeInFinder, 'canary draft');
      await tester.pump();

      await tester.scrollUntilVisible(
        lastSliceFinder,
        400,
        scrollable: scrollableFinder,
        maxScrolls: 120,
      );
      await tester.pump();
      expect(lastSliceFinder, findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('Deploy target?'),
        -400,
        scrollable: scrollableFinder,
        maxScrolls: 120,
      );
      await tester.pump();
      final field = tester.widget<TextField>(
        find.widgetWithText(TextField, 'canary draft'),
      );
      expect(field.controller?.text, 'canary draft');
      final clearedOptionSemantics = tester.widget<Semantics>(
        find
            .ancestor(
              of: find.text('Staging'),
              matching: find.byWidgetPredicate(
                (w) => w is Semantics && w.properties.inMutuallyExclusiveGroup == true,
              ),
            )
            .first,
      );
      expect(clearedOptionSemantics.properties.selected, isFalse);

      await harness.cancelRun();
      await tester.pump(const Duration(milliseconds: 200));
      await runFuture;
    },
  );
}

class _OverrideHarnessController extends LayoutSweepController {
  _OverrideHarnessController(this._overrideHarness);
  final AccountHarnessOrchestrator _overrideHarness;

  @override
  AccountHarnessOrchestrator get harness => _overrideHarness;
}
