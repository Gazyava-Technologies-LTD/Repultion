import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

void main() {
  group('AgyCoreFfi library candidates', () {
    final exeDir = p.absolute('app');
    final cwd = p.absolute('checkout');
    const fileName = 'agy_core.dll';

    test('release uses only executable-relative paths', () {
      expect(
        AgyCoreFfi.libraryCandidates(
          exeDir: exeDir,
          cwd: cwd,
          fileName: fileName,
          isReleaseMode: true,
        ),
        [
          p.join(exeDir, fileName),
          p.join(exeDir, 'lib', fileName),
        ],
      );
    });

    test('debug and profile include development fallbacks in order', () {
      expect(
        AgyCoreFfi.libraryCandidates(
          exeDir: exeDir,
          cwd: cwd,
          fileName: fileName,
          isReleaseMode: false,
        ),
        [
          p.join(exeDir, fileName),
          p.join(exeDir, 'lib', fileName),
          p.join(cwd, 'rust', 'target', 'release', fileName),
          p.join(cwd, 'rust', 'target', 'debug', fileName),
          fileName,
        ],
      );
    });
  });

  group('AgyController Region fix state machine', () {
    final matrix = [
      (
        state: 'unpatched',
        canRestore: false,
        setting: false,
        expectedEffective: false,
        allowDisable: true,
      ),
      (
        state: 'unpatched',
        canRestore: false,
        setting: true,
        expectedEffective: true,
        allowDisable: true,
      ),
      (
        state: 'patched',
        canRestore: true,
        setting: true,
        expectedEffective: true,
        allowDisable: true,
      ),
      (
        state: 'patched',
        canRestore: true,
        setting: false,
        expectedEffective: false,
        allowDisable: true,
      ),
      (
        state: 'patched',
        canRestore: false,
        setting: false,
        expectedEffective: true,
        allowDisable: false,
      ),
      (
        state: 'unknown',
        canRestore: false,
        setting: false,
        expectedEffective: false,
        allowDisable: true,
      ),
    ];

    for (final row in matrix) {
      test(
        'state=${row.state} canRestore=${row.canRestore} setting=${row.setting} '
        '-> effective=${row.expectedEffective}',
        () async {
          final fake = FakeNativeBackend(
            alphaState: row.state,
            canRestore: row.canRestore,
            initialSettings: ClientSettings(
              autoStartServer: false,
              alphaChannelOverride: row.setting,
            ),
          );
          final ctrl = createHermeticController(backend: fake);
          addTearDown(ctrl.dispose);
          await ctrl.initialize();

          expect(ctrl.alphaGateState, row.state);
          expect(ctrl.alphaGateCanRestore, row.canRestore);
          expect(ctrl.effectiveAlphaOverride, row.expectedEffective);

          ctrl.setAlphaChannelOverride(false);
          if (row.allowDisable) {
            expect(ctrl.settings.alphaChannelOverride, isFalse);
            expect(ctrl.inAppNotice, isNull);
          } else {
            expect(ctrl.inAppNotice, contains('patched externally without backup'));
            expect(ctrl.effectiveAlphaOverride, isTrue);
          }
        },
      );
    }
  });

  group('AgyController managedBackendsDir and drafts', () {
    test('effectiveBackendsFolderPath reflects custom dir and clearManagedBackendsDir', () async {
      final defaultCtrl = AgyController(backend: MockAgyCoreBackend());
      addTearDown(defaultCtrl.dispose);
      expect(
        defaultCtrl.effectiveBackendsFolderPath,
        managedBackendsRootDir().path,
      );

      final fake = FakeNativeBackend(
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final backends = Directory.systemTemp.createTempSync('agy-backends-');
      addTearDown(() => backends.deleteSync(recursive: true));
      final ctrl = createHermeticController(
        backend: fake,
        managedBackendsDir: backends.path,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      expect(ctrl.managedBackendsOverrideDir, isNull);
      expect(ctrl.effectiveBackendsFolderPath, backends.path);

      ctrl.updateClientSettings(
        ctrl.settings.copyWith(managedBackendsDir: r'D:\CustomBackends'),
      );
      expect(ctrl.managedBackendsOverrideDir?.path, r'D:\CustomBackends');
      expect(ctrl.effectiveBackendsFolderPath, r'D:\CustomBackends');

      ctrl.updateClientSettings(
        ctrl.settings.copyWith(clearManagedBackendsDir: true),
      );
      expect(ctrl.managedBackendsOverrideDir, isNull);
      expect(ctrl.effectiveBackendsFolderPath, backends.path);
    });

    test('switchBackendBinary updates path and restarts running server', () async {
      final fake = FakeNativeBackend(
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await ctrl.switchBackendBinary(r'D:\Backends\2.41.1\language_server.exe');
      expect(ctrl.settings.languageServerPath, r'D:\Backends\2.41.1\language_server.exe');
      expect(fake.startServerCalls, 1);
      expect(fake.lastStartedBinaryPath, r'D:\Backends\2.41.1\language_server.exe');
    });

    test('draft texts and attachments are isolated per cascadeId', () async {
      final fake = FakeNativeBackend(
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      ctrl.setDraftText('c1', 'Draft 1');
      ctrl.setDraftText('c2', 'Draft 2');
      ctrl.setDraftText(null, 'New chat draft');

      expect(ctrl.getDraftText('c1'), 'Draft 1');
      expect(ctrl.getDraftText('c2'), 'Draft 2');
      expect(ctrl.getDraftText(null), 'New chat draft');

      ctrl.clearDraft('c1');
      expect(ctrl.getDraftText('c1'), '');
      expect(ctrl.getDraftText('c2'), 'Draft 2');
    });

    test('accounts deduplicate isolated profiles by email and preserve default first', () async {
      final fake = FakeNativeBackend(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'main@example.com',
              isolated: false,
            ),
            AccountProfile(
              id: 'dup_main',
              appDataDir: 'antigravity',
              email: 'MAIN@example.com',
              isolated: true,
            ),
            AccountProfile(
              id: 'p2',
              appDataDir: 'antigravity',
              email: 'alt@example.com',
              isolated: true,
            ),
          ],
        ),
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      expect(ctrl.accounts.map((a) => a.id).toList(), ['default', 'p2']);
    });

    test('refreshAuthAndProfile prefers userTier Ultra over legacy Pro stub and loads embedded models', () async {
      final fake = _RpcFakeBackend(
        serverState: 'running',
        initialSettings: const ClientSettings(
          autoStartServer: false,
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'ultra@example.com',
              planName: 'Pro',
              isPro: true,
            ),
          ],
        ),
        handlers: {
          'GetAuthStatus': (_) => {
                'authResult': {'hasValidAuth': true},
              },
          'GetUserStatus': (_) => {
                'userStatus': {
                  'email': 'ultra@example.com',
                  'name': 'Ultra User',
                  'planStatus': {
                    'planInfo': {
                      'planName': 'Pro',
                      'teamsTier': 'TEAMS_TIER_PRO',
                    },
                  },
                  'userTier': {
                    'id': 'g1-ultra-lite-tier',
                    'name': 'Google AI Ultra',
                  },
                  'cascadeModelConfigData': {
                    'clientModelConfigs': [
                      {
                        'label': 'Gemini 4 Neon (High)',
                        'modelOrAlias': {'model': 'MODEL_GEMINI_4_NEON_HIGH'},
                      },
                    ],
                  },
                },
              },
          'RetrieveUserQuotaSummary': (_) => {'response': {'groups': []}},
        },
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      expect(ctrl.authChecked, isFalse);
      await ctrl.refreshAuthAndProfile();

      expect(ctrl.authChecked, isTrue);
      expect(ctrl.authStatus.planName, 'Google AI Ultra');
      expect(ctrl.authStatus.planBadge, 'ULTRA');
      expect(ctrl.authStatus.isPro, isTrue);
      expect(ctrl.activeAccount.planBadge, 'ULTRA');
      expect(ctrl.models.length, 1);
      expect(ctrl.models.first.label, 'Gemini 4 Neon (High)');
    });

    test('refreshAuthAndProfile clears stale Pro badge on licenseRequired without userTier', () async {
      final fake = _RpcFakeBackend(
        serverState: 'running',
        initialSettings: const ClientSettings(
          autoStartServer: false,
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'unlicensed@example.com',
              planName: 'Pro',
              isPro: true,
            ),
          ],
        ),
        handlers: {
          'GetAuthStatus': (_) => {
                'authResult': {
                  'isGcpTos': true,
                  'licenseRequired': <String, dynamic>{},
                  'unified': true,
                },
              },
          'GetUserStatus': (_) => {
                'userStatus': {
                  'email': 'unlicensed@example.com',
                  'planStatus': {
                    'planInfo': {
                      'planName': 'Pro',
                      'teamsTier': 'TEAMS_TIER_PRO',
                    },
                  },
                },
              },
          'RetrieveUserQuotaSummary': (_) => {'response': {}},
        },
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.refreshAuthAndProfile();

      expect(ctrl.authStatus.hasValidAuth, isFalse);
      expect(ctrl.authStatus.failureSummary, isNotNull);
      expect(ctrl.authStatus.isPro, isFalse);
      expect(ctrl.authStatus.planBadge, '');
      expect(ctrl.activeAccount.planBadge, '');
    });

    test('refreshModels falls back to GetUserStatus when GetCascadeModelConfigData is empty', () async {
      final fake = _RpcFakeBackend(
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
        handlers: {
          'GetCascadeModelConfigData': (_) => <String, dynamic>{},
          'GetUserStatus': (_) => {
                'userStatus': {
                  'cascadeModelConfigData': {
                    'clientModelConfigs': [
                      {
                        'label': 'Gemini 4 Carbon (Medium)',
                        'modelOrAlias': {'model': 'MODEL_GEMINI_4_CARBON_MEDIUM'},
                      },
                    ],
                  },
                },
              },
        },
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.refreshModels();

      expect(ctrl.models.length, 1);
      expect(ctrl.models.first.label, 'Gemini 4 Carbon (Medium)');
    });

    test('startLogin calls Login without unified enterprise flag and does not double-open browser', () async {
      Map<String, dynamic>? capturedLoginBody;
      final launched = <Uri>[];
      debugExternalUriLauncher = (uri) async {
        launched.add(uri);
        return true;
      };
      addTearDown(() => debugExternalUriLauncher = null);
      final fake = _RpcFakeBackend(
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
        handlers: {
          'Login': (body) {
            capturedLoginBody = Map<String, dynamic>.from(body);
            return {'authResult': {'hasValidAuth': true}};
          },
          'GetLoginSession': (_) => {
                'active': true,
                'authUrl': 'https://accounts.google.com/o/oauth2/auth?client_id=test',
              },
          'GetAuthStatus': (_) => {'authResult': {'hasValidAuth': true}},
          'GetUserStatus': (_) => {'userStatus': {'email': 'user@example.com'}},
          'GetCascadeModelConfigData': (_) => {'clientModelConfigs': []},
          'RetrieveUserQuotaSummary': (_) => {'response': {'groups': []}},
        },
      );
      final ctrl = createHermeticController(backend: fake);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.startLogin(loginHintEmail: 'user@example.com');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(capturedLoginBody, isNotNull);
      expect(capturedLoginBody!.containsKey('unified'), isFalse);
      expect(capturedLoginBody, isEmpty);
      expect(launched, isEmpty);
    });

    test('setPlannerMode persists fast/planning mode across controller restarts', () async {
      final fake = FakeNativeBackend(
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = createHermeticController(backend: fake);
      await ctrl.initialize();
      expect(ctrl.plannerMode, 'planning');

      ctrl.setPlannerMode('fast');
      expect(ctrl.plannerMode, 'fast');
      expect(ctrl.settings.plannerMode, 'fast');
      expect(ClientSettings.fromJson(ctrl.settings.toJson()).plannerMode, 'fast');
      ctrl.dispose();

      final restarted = createHermeticController(backend: fake);
      addTearDown(restarted.dispose);
      await restarted.initialize();
      expect(restarted.plannerMode, 'fast');
    });
  });
}

class _RpcFakeBackend extends FakeNativeBackend {
  _RpcFakeBackend({
    required this.handlers,
    super.serverState,
    super.initialSettings,
  });

  final Map<String, Map<String, dynamic> Function(Map<String, dynamic>)> handlers;
  final List<CoreEvent> _events = [];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final handler = handlers[method];
    _events.add(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': handler != null ? handler(body) : <String, dynamic>{},
      }),
    );
  }

  @override
  List<CoreEvent> pollEvents() {
    if (_events.isEmpty) return const [];
    final copy = List<CoreEvent>.from(_events);
    _events.clear();
    return copy;
  }
}
