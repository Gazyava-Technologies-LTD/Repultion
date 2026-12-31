import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/main.dart';
import 'package:agy_client/ui/pages/settings/application.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/code/highlighting.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _OptTestController extends HermeticTestController {
  _OptTestController({
    required super.backend,
    super.managedBackendsDir,
    this.rpcHandler,
  });

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;

  void setLocalBackends(
    String version,
    List<InstalledBackendVersion> installed,
  ) => backendUpdates.applyLocalBackends(version, installed);

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (rpcHandler != null) return rpcHandler!(method, body);
    return const {};
  }
}

Directory _createManagedVersion(
  Directory root,
  String version, {
  int payloadBytes = 4096,
}) {
  final dir = Directory(p.join(root.path, version))..createSync(recursive: true);
  final bin = File(p.join(dir.path, languageServerBinaryName()))
    ..writeAsBytesSync(List<int>.filled(payloadBytes, 0x42));
  File(p.join(dir.path, 'version.txt')).writeAsStringSync(version);
  File(p.join(dir.path, '.install-size')).writeAsStringSync('${bin.lengthSync()}');
  return dir;
}

void main() {
  group('parallel refreshConversations', () {
    test('dispatches search, local and cloud projects concurrently and tolerates cloud failure', () async {
      final searchGate = Completer<Map<String, dynamic>>();
      final started = <String>[];
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _OptTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetAllCascadeTrajectories') {
            started.add('summaries');
            return {
              'trajectorySummaries': {
                'c-1': {'summary': 'Active Chat'},
              },
            };
          }
          if (method == 'SearchConversations') {
            started.add('search');
            return searchGate.future;
          }
          if (method == 'ListProjects') {
            if (body['backend'] == 'BACKEND_TYPE_REMOTE_AICODE') {
              started.add('cloudProjects');
              throw StateError('cloud timeout');
            }
            started.add('localProjects');
            return {'projectIds': ['p-1']};
          }
          if (method == 'ReadProjects') {
            return {
              'projects': [
                {'id': 'p-1', 'name': 'LocalProj'},
              ],
            };
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      started.clear();

      final refreshing = ctrl.refreshConversations();
      await pumpUntil(() => started.contains('search'));
      // While SearchConversations is still pending, both ListProjects calls
      // have already been dispatched in parallel!
      expect(
        started,
        containsAll(['summaries', 'search', 'localProjects', 'cloudProjects']),
      );

      searchGate.complete({
        'results': [
          {
            'cascadeId': 'c-search',
            'title': 'From Search',
            'workspaceName': 'ws',
          },
        ],
      });
      await refreshing;

      expect(
        ctrl.conversations.map((c) => c.cascadeId),
        containsAll(['c-1', 'c-search']),
      );
      expect(ctrl.projects.map((proj) => proj.id), contains('p-1'));
    });
  });

  group('bounded render cache retention on conversation switch', () {
    testWidgets('preserves base64, markdown and syntax caches on chat switch but evicts on memory pressure', (
      tester,
    ) async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _OptTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps') {
            return {
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                  'status': 'CORTEX_STEP_STATUS_DONE',
                  'plannerResponse': {'response': 'Hello'},
                },
              ],
            };
          }
          return const {};
        },
      );
      await ctrl.initialize();
      var evictions = 0;
      ctrl.cacheEvictionSignal.addListener(() => evictions++);
      await tester.pumpWidget(AgyClientApp(controller: ctrl));
      await tester.pump();

      clearBase64DecodeCache();
      clearMarkdownBlockCache();
      clearSyntaxLineCache();

      decodeBase64Cached('YWJj');
      parseBlocksForTest('Cached markdown block');
      highlightCodeLineCached(
        'final answer = 42;',
        brightness: Brightness.dark,
        baseStyle: const TextStyle(fontSize: 13),
      );
      expect(base64DecodeCacheEntryCount, 1);
      expect(markdownBlockCacheEntryCount, 1);
      expect(syntaxLineCacheEntryCount, 1);

      // Switching conversations notifies cacheEvictionSignal (for inspector)
      // while keeping bounded global decode/render caches warm.
      await ctrl.selectConversation('chat-1');
      await ctrl.selectConversation('chat-2');
      expect(evictions, 2);
      expect(base64DecodeCacheEntryCount, 1);
      expect(markdownBlockCacheEntryCount, 1);
      expect(syntaxLineCacheEntryCount, 1);

      // Memory pressure clears everything.
      tester.binding.handleMemoryPressure();
      expect(evictions, 3);
      expect(base64DecodeCacheEntryCount, 0);
      expect(markdownBlockCacheEntryCount, 0);
      expect(syntaxLineCacheEntryCount, 0);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('managed backend deletion', () {
    test('deleteManagedBackendDir enforces path/version safety and frees disk space', () {
      final root = Directory.systemTemp.createTempSync('agy-del-backend-');
      addTearDown(() => root.deleteSync(recursive: true));

      final v1Dir = _createManagedVersion(root, '2.40.0', payloadBytes: 2048);
      final v2Dir = _createManagedVersion(root, '2.41.0', payloadBytes: 4096);

      final scanned = scanInstalledBackends(managedRootOverride: root);
      expect(scanned.map((b) => b.version), ['2.41.0', '2.40.0']);
      expect(scanned.first.sizeBytes, greaterThanOrEqualTo(4096));

      // Rejects invalid version strings / path traversal.
      expect(() => deleteManagedBackendDir(root, '../escape'), throwsArgumentError);
      expect(() => deleteManagedBackendDir(root, '2.40.0/sub'), throwsArgumentError);
      expect(() => deleteManagedBackendDir(root, ''), throwsArgumentError);

      final freed = deleteManagedBackendDir(root, '2.40.0');
      expect(freed, greaterThanOrEqualTo(2048));
      expect(v1Dir.existsSync(), isFalse);
      expect(v2Dir.existsSync(), isTrue);
    });

    test('controller deletes inactive managed versions and protects active/system binaries', () async {
      final root = Directory.systemTemp.createTempSync('agy-ctrl-del-backend-');
      final sysDir = Directory.systemTemp.createTempSync('agy-sys-backend-');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
        if (sysDir.existsSync()) sysDir.deleteSync(recursive: true);
      });

      final vOld1 = _createManagedVersion(root, '2.40.0', payloadBytes: 3000);
      final vOld2 = _createManagedVersion(root, '2.41.0', payloadBytes: 5000);
      final vActive = _createManagedVersion(root, '2.42.0', payloadBytes: 6000);
      final activeBin = p.join(vActive.path, languageServerBinaryName());
      final sysBin = File(p.join(sysDir.path, languageServerBinaryName()))
        ..writeAsBytesSync(List<int>.filled(1024, 0x11));

      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'stopped',
        initialSettings: ClientSettings(
          autoStartServer: false,
          languageServerPath: activeBin,
          managedBackendsDir: root.path,
        ),
      );
      final ctrl = _OptTestController(
        backend: backend,
        managedBackendsDir: root.path,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.setLocalBackends(
        '2.42.0',
        scanInstalledBackends(
          activeBinaryPath: activeBin,
          discoveredBinaryPath: sysBin.path,
          managedRootOverride: root,
        ),
      );

      final installed = ctrl.backendUpdateStatus.installedBackends;
      final activeItem = installed.firstWhere((b) => b.version == '2.42.0');
      final old1Item = installed.firstWhere((b) => b.version == '2.40.0');
      final sysItem = installed.firstWhere((b) => b.source == 'system');

      expect(ctrl.canDeleteBackendVersion(activeItem), isFalse);
      expect(ctrl.canDeleteBackendVersion(sysItem), isFalse);
      expect(ctrl.canDeleteBackendVersion(old1Item), isTrue);
      expect(
        ctrl.deletableManagedBackends.map((b) => b.version).toList(),
        ['2.41.0', '2.40.0'],
      );

      // Deleting the active version is refused.
      expect(await ctrl.deleteManagedBackendVersion('2.42.0'), isFalse);
      expect(vActive.existsSync(), isTrue);

      // Deleting one old managed version removes it from disk and updates state.
      expect(await ctrl.deleteManagedBackendVersion('2.40.0'), isTrue);
      expect(vOld1.existsSync(), isFalse);
      expect(vOld2.existsSync(), isTrue);
      expect(ctrl.inAppNotice, contains('v2.40.0'));
      expect(
        ctrl.deletableManagedBackends.map((b) => b.version).toList(),
        ['2.41.0'],
      );

      // Bulk cleanup removes remaining unused managed version while keeping active.
      final removed = await ctrl.deleteUnusedManagedBackends();
      expect(removed, 1);
      expect(vOld2.existsSync(), isFalse);
      expect(vActive.existsSync(), isTrue);
      expect(ctrl.deletableManagedBackends, isEmpty);
    });

    testWidgets('ApplicationSettings UI confirms and deletes old backend versions', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('agy-ui-del-backend-');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      final vOld1 = _createManagedVersion(root, '2.40.0', payloadBytes: 8192);
      final vOld2 = _createManagedVersion(root, '2.41.0', payloadBytes: 8192);
      final vActive = _createManagedVersion(root, '2.42.0', payloadBytes: 8192);
      final activeBin = p.join(vActive.path, languageServerBinaryName());

      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'stopped',
        initialSettings: ClientSettings(
          autoStartServer: false,
          languageServerPath: activeBin,
          managedBackendsDir: root.path,
        ),
      );
      final ctrl = _OptTestController(
        backend: backend,
        managedBackendsDir: root.path,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.setLocalBackends(
        '2.42.0',
        scanInstalledBackends(
          activeBinaryPath: activeBin,
          managedRootOverride: root,
        ),
      );

      final draft = ApplicationDraft();
      addTearDown(draft.deviceName.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 720,
              height: 900,
              child: ApplicationSettings(ctrl, draft),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Scroll down to the Language Server cleanup row.
      final cleanupBtn = find.byKey(const ValueKey('btn_cleanup_old_backends'));
      await tester.scrollUntilVisible(
        cleanupBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('row_cleanup_old_backends')), findsOneWidget);
      // Active version is selected by default -> single delete icon is NOT shown.
      expect(find.byKey(const ValueKey('btn_delete_backend_version')), findsNothing);

      // Select an old version in the dropdown -> single delete icon appears.
      final dropdown = find.byType(DropdownButton<String>);
      await tester.ensureVisible(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('v2.40.0').last);
      await tester.pumpAndSettle();
      final deleteOneBtn = find.byKey(const ValueKey('btn_delete_backend_version'));
      expect(deleteOneBtn, findsOneWidget);

      await tester.ensureVisible(deleteOneBtn);
      await tester.pumpAndSettle();
      await tester.tap(deleteOneBtn);
      await tester.pumpAndSettle();
      expect(find.text('Delete language_server v2.40.0?'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('btn_confirm_delete_backend')));
      await tester.pumpAndSettle();
      await pumpWidgetUntil(
        tester,
        () => !ctrl.isDeletingBackend && ctrl.deletableManagedBackends.length == 1,
      );
      await tester.pumpAndSettle();
      expect(vOld1.existsSync(), isFalse);
      expect(vOld2.existsSync(), isTrue);

      // Tap Clean up -> confirmation dialog appears -> confirm bulk deletion.
      await tester.ensureVisible(cleanupBtn);
      await tester.pumpAndSettle();
      await tester.tap(cleanupBtn);
      await tester.pumpAndSettle();
      expect(find.text('Delete old backend versions'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn_confirm_cleanup_backends')));
      await tester.pumpAndSettle();
      await pumpWidgetUntil(
        tester,
        () => !ctrl.isDeletingBackend && ctrl.deletableManagedBackends.isEmpty,
      );
      await tester.pumpAndSettle();

      expect(vOld2.existsSync(), isFalse);
      expect(vActive.existsSync(), isTrue);
      expect(find.byKey(const ValueKey('row_cleanup_old_backends')), findsNothing);
    });
  });
}
