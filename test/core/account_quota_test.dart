import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

AccountProfile _profile(String id) => AccountProfile(
  id: id,
  appDataDir: 'antigravity',
  email: '$id@example.com',
  isolated: id != 'default',
);

class _QuotaBackend extends FakeNativeBackend {
  _QuotaBackend(
    List<AccountProfile> profiles, {
    super.nativeLoaded = false,
    super.supportsEventWakeup = false,
  }) : emails = {for (final profile in profiles) profile.id: profile.email},
       super(
         serverState: 'running',
         initialSettings: ClientSettings(
           autoStartServer: false,
           accounts: profiles,
         ),
       );

  final Map<String, String> emails;
  final titles = <String, String>{};
  final quotaGroupOverrides = <String, List<Map<String, dynamic>>>{};
  final nestedQuotaProfiles = <String>{};
  final quotaCalls = <({String id, bool pool, bool forceRefresh})>[];
  final _events = <CoreEvent>[];
  final workerStatuses = <String, ServerStatus>{};
  int poolStartCalls = 0;
  int probeStartCalls = 0;
  bool asyncProbeStartup = false;
  final activeProbeWorkers = <String>{};
  int maxConcurrentProbes = 0;
  final startedProbeIds = <String>[];
  final stoppedWorkers = <String>[];
  final unauthenticatedProfiles = <String>{};
  final userEmailOverrides = <String, String>{};
  int _nextPid = 9001;
  String? failingQuotaProfile;
  String? holdNextQuotaFor;
  CoreEvent? heldQuota;
  Completer<void>? holdNextPoll;
  bool signedIn = true;

  void _pushEvent(CoreEvent event) {
    final wasEmpty = _events.isEmpty;
    _events.add(event);
    if (supportsEventWakeup && wasEmpty) {
      eventWakeup?.call();
    }
  }

  @override
  bool hasPendingEvents() => !supportsEventWakeup || _events.isNotEmpty;

  @override
  void setEventWakeup(void Function()? onWakeup) {
    eventWakeup = onWakeup;
    if (_events.isNotEmpty) onWakeup?.call();
  }

  @override
  ServerStatus getServerStatus() {
    final status = super.getServerStatus();
    if (!status.isRunning) return status;
    return ServerStatus(
      state: status.state,
      port: status.port,
      pid: status.pid! + startServerCalls,
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final id = getClientSettings().activeAccountId;
    if (method == 'RetrieveUserQuotaSummary') {
      _quotaReply(requestId, id, body, pool: false);
      return;
    }
    if (method == 'AuthLogout') signedIn = false;
    _pushEvent(
      _reply(requestId, switch (method) {
        'GetAuthStatus' => {
          'authResult': {'hasValidAuth': signedIn},
        },
        'GetUserStatus' => {
          'userStatus': {if (signedIn) 'email': emails[id]},
        },
        _ => {},
      }),
    );
  }

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'RetrieveUserQuotaSummary') {
      _quotaReply(requestId, profileId, body, pool: true);
      return;
    }
    final isAuth = !unauthenticatedProfiles.contains(profileId);
    final email = userEmailOverrides[profileId] ?? emails[profileId];
    _pushEvent(
      _reply(requestId, switch (method) {
        'GetAuthStatus' => {
          'authResult': {'hasValidAuth': isAuth},
        },
        'GetUserStatus' => {
          'userStatus': {if (isAuth && email != null) 'email': email},
        },
        _ => throw StateError('Unexpected pool RPC: $method'),
      }),
    );
  }

  @override
  Map<String, ServerStatus> poolStatuses() => workerStatuses;

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    poolStartCalls++;
    final existing = workerStatuses[profileId];
    if (existing != null && (existing.isRunning || existing.isStarting)) {
      return existing;
    }
    final status = ServerStatus(state: 'running', pid: _nextPid++, port: 9000);
    workerStatuses[profileId] = status;
    return status;
  }

  @override
  ServerStatus poolStartProbeWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    probeStartCalls++;
    startedProbeIds.add(profileId);
    activeProbeWorkers.add(profileId);
    if (activeProbeWorkers.length > maxConcurrentProbes) {
      maxConcurrentProbes = activeProbeWorkers.length;
    }
    final status = asyncProbeStartup
        ? const ServerStatus(state: 'starting')
        : ServerStatus(state: 'running', pid: _nextPid++, port: 9000);
    workerStatuses[profileId] = status;
    return status;
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    stoppedWorkers.add(profileId);
    activeProbeWorkers.remove(profileId);
    workerStatuses.remove(profileId);
    return const ServerStatus(state: 'stopped');
  }

  @override
  void poolStopAll() {
    stoppedWorkers.addAll(workerStatuses.keys);
    activeProbeWorkers.clear();
    workerStatuses.clear();
  }

  void emitWorkerStatus(String id, String state) {
    final existing = workerStatuses[id];
    final pid = existing?.pid ?? 9001;
    final status = state == 'running'
        ? ServerStatus(state: state, pid: pid, port: 9000)
        : ServerStatus(state: state);
    if (state == 'stopped') {
      workerStatuses.remove(id);
    } else {
      workerStatuses[id] = status;
    }
    _pushEvent(
      CoreEvent.fromJson({
        'type': 'poolWorkerStatus',
        'profileId': id,
        'status': {
          'state': state,
          if (state == 'running') ...{'pid': pid, 'port': 9000},
        },
      }),
    );
  }

  void _quotaReply(
    String requestId,
    String id,
    Map<String, dynamic> body, {
    required bool pool,
  }) {
    quotaCalls.add((
      id: id,
      pool: pool,
      forceRefresh: body['forceRefresh'] == true,
    ));
    final data = {
      'groups':
          quotaGroupOverrides[id] ??
          [
            {
              'displayName': titles[id] ?? id,
              'buckets': [
                {'window': '5h', 'remainingFraction': 0.75},
              ],
            },
          ],
    };
    final reply = _reply(
      requestId,
      nestedQuotaProfiles.contains(id) ? {'response': data} : data,
      ok: id != failingQuotaProfile,
    );
    if (holdNextQuotaFor == id) {
      holdNextQuotaFor = null;
      heldQuota = reply;
    } else {
      _pushEvent(reply);
    }
  }

  void deliverHeldQuota() {
    _pushEvent(heldQuota!);
    heldQuota = null;
  }

  CoreEvent _reply(String id, Map<String, dynamic> data, {bool ok = true}) =>
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': id,
        'ok': ok,
        if (ok) 'data': data else 'error': 'Quota unavailable',
      });

  @override
  List<CoreEvent> pollEvents() {
    final events = _events.toList();
    _events.clear();
    return events;
  }

  @override
  Future<List<CoreEvent>> pollEventsAsync() async {
    final events = pollEvents();
    final release = holdNextPoll;
    if (release != null && events.isNotEmpty) {
      holdNextPoll = null;
      await release.future;
    }
    return events;
  }
}

class _TestQuotaController extends HermeticTestController {
  _TestQuotaController({
    required super.backend,
    super.quotaCacheFile,
    super.quotaNow,
    super.quotaRefreshInterval,
  }) {
    debugSettingsWatcher = (_) => const Stream.empty();
  }

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}

  void markQuotaDirty(AccountProfile account) =>
      quotaService.markAccountQuotaDirty(account);
}

List<String>? _quotaTitles(AgyController ctrl, AccountProfile account) => ctrl
    .quotaForAccount(account)
    ?.groups
    .map((group) => group.displayName)
    .toList();

Future<void> _poll(WidgetTester tester, [Future<void>? pending]) async {
  await tester.pump(const Duration(milliseconds: 450));
  await pending;
}

void main() {
  final primary = _profile('default');
  final secondary = _profile('secondary');

  Future<AgyController> initialize(
    WidgetTester tester,
    _QuotaBackend backend, {
    DateTime Function()? quotaNow,
  }) async {
    final ctrl = createHermeticController(backend: backend, quotaNow: quotaNow);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await _poll(tester);
    return ctrl;
  }

  test('only explicit balances, including zero, are shown as quota', () {
    final snapshot = AccountQuotaSnapshot.fromJson({
      'groups': [
        {
          'buckets': [
            {'window': 'weekly'},
            {'window': '5h', 'remainingFraction': 'unknown'},
            {'window': '5h', 'remainingFraction': double.nan},
            {'window': '5h', 'remainingFraction': 0},
          ],
        },
      ],
    });
    final bucket = snapshot.groups.single.buckets.single;
    expect(bucket.window, '5h');
    expect(bucket.remainingFraction, 0);
  });

  testWidgets('automatic and explicit refresh preserve each account quota', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary, secondary]);
    final ctrl = await initialize(tester, backend);
    expect(_quotaTitles(ctrl, primary), ['default']);
    expect(ctrl.quotaForAccount(secondary), isNull);

    backend.titles[primary.id] = 'Updated quota';
    await _poll(tester, ctrl.refreshQuota());
    expect(backend.quotaCalls.last, (
      id: primary.id,
      pool: false,
      forceRefresh: true,
    ));
    expect(_quotaTitles(ctrl, primary), ['Updated quota']);
    expect(ctrl.quotaGroups.single.displayName, 'Updated quota');
    final fetchedAt = ctrl.quotaForAccount(primary)!.fetchedAt;

    await ctrl.switchAccount(secondary.id);
    await _poll(tester);
    expect(_quotaTitles(ctrl, primary), ['Updated quota']);
    expect(ctrl.quotaForAccount(primary)!.fetchedAt, fetchedAt);
    expect(_quotaTitles(ctrl, secondary), ['secondary']);
    expect(ctrl.quotaGroups.single.displayName, 'secondary');
  });

  testWidgets('menu refresh queries running servers and retries failures', (
    tester,
  ) async {
    final nested = _profile('nested');
    final starting = _profile('starting');
    final stopped = _profile('stopped');
    final backend = _QuotaBackend([
      primary,
      secondary,
      nested,
      starting,
      stopped,
    ])..failingQuotaProfile = primary.id;
    final ctrl = await initialize(tester, backend);
    expect(ctrl.quotaForAccount(primary), isNull);
    backend.nestedQuotaProfiles.add(nested.id);
    backend.failingQuotaProfile = nested.id;
    backend.emitWorkerStatus(secondary.id, 'running');
    backend.emitWorkerStatus(nested.id, 'running');
    backend.emitWorkerStatus(starting.id, 'starting');
    await _poll(tester);
    backend.quotaCalls.clear();

    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(
      backend.quotaCalls.map((call) => (call.id, call.pool)),
      unorderedEquals([
        (primary.id, false),
        (secondary.id, true),
        (nested.id, true),
      ]),
    );
    expect(_quotaTitles(ctrl, primary), ['default']);
    expect(_quotaTitles(ctrl, secondary), ['secondary']);
    expect(ctrl.quotaForAccount(nested), isNull);

    backend.failingQuotaProfile = null;
    backend.quotaCalls.clear();
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(backend.quotaCalls.single.id, nested.id);
    expect(_quotaTitles(ctrl, nested), ['nested']);
    expect(
      ctrl
          .quotaForAccount(nested)!
          .groups
          .single
          .buckets
          .single
          .remainingFraction,
      0.75,
    );
    expect(ctrl.quotaForAccount(starting), isNull);
    expect(ctrl.quotaForAccount(stopped), isNull);
    expect(ctrl.quotaGroups.single.displayName, 'default');
    expect(backend.startServerCalls, 0);
    expect(backend.poolStartCalls, 0);
  });

  testWidgets(
    'preflight caches quota across a status update for the same worker',
    (tester) async {
      final backend = _QuotaBackend([primary, secondary]);
      final ctrl = await initialize(tester, backend);
      backend.emitWorkerStatus(secondary.id, 'running');
      await _poll(tester);
      backend.holdNextQuotaFor = secondary.id;
      final preflight = ctrl.readPreflightQuota(secondary.id);
      expect(backend.heldQuota, isNotNull);

      backend.emitWorkerStatus(secondary.id, 'running');
      await _poll(tester);
      backend.deliverHeldQuota();
      await _poll(tester);
      expect((await preflight)['groups'], isNotEmpty);
      expect(_quotaTitles(ctrl, secondary), [secondary.id]);
    },
  );

  for (final switchAccount in [true, false]) {
    final action = switchAccount
        ? 'switching accounts'
        : 'stopping the active server';
    testWidgets('background quota survives $action', (tester) async {
      final next = _profile('next');
      final backend = _QuotaBackend([primary, secondary, next]);
      final ctrl = await initialize(tester, backend);
      backend.emitWorkerStatus(secondary.id, 'running');
      await _poll(tester);
      backend.holdNextQuotaFor = secondary.id;
      final refresh = ctrl.refreshAccountQuotas();
      expect(backend.heldQuota, isNotNull);

      if (switchAccount) {
        final releasePoll = backend.holdNextPoll = Completer<void>();
        backend.deliverHeldQuota();
        await _poll(tester);
        expect(backend.holdNextPoll, isNull);
        await ctrl.switchAccount(next.id);
        expect(ctrl.quotaGroups, isEmpty);
        releasePoll.complete();
      } else {
        ctrl.stopServer();
        expect(ctrl.serverStatus.isRunning, isFalse);
        backend.deliverHeldQuota();
      }
      await _poll(tester);
      expect(_quotaTitles(ctrl, secondary), [secondary.id]);
      if (switchAccount) {
        expect(ctrl.quotaGroups.single.displayName, next.id);
      }
      await refresh;
    });
  }

  testWidgets(
    'the menu recovers a worker that finished starting during a switch',
    (tester) async {
      final next = _profile('next');
      final backend = _QuotaBackend([primary, secondary, next]);
      final ctrl = await initialize(tester, backend);
      backend.emitWorkerStatus(secondary.id, 'starting');
      await _poll(tester);

      final releasePoll = backend.holdNextPoll = Completer<void>();
      backend.emitWorkerStatus(secondary.id, 'running');
      backend.workerStatuses[secondary.id] = const ServerStatus(
        state: 'running',
        pid: 9001,
        port: 9000,
      );
      await _poll(tester);
      expect(backend.holdNextPoll, isNull);
      await ctrl.switchAccount(next.id);
      releasePoll.complete();
      await _poll(tester);
      await _poll(tester, ctrl.refreshAccountQuotas());

      expect(_quotaTitles(ctrl, secondary), [secondary.id]);
      expect(ctrl.quotaGroups.single.displayName, next.id);
      expect(backend.poolStartCalls, 0);
    },
  );

  testWidgets('menu retries empty responses and preserves valid quota', (
    tester,
  ) async {
    var now = DateTime.utc(2026, 6, 1);
    final backend = _QuotaBackend([primary, secondary]);
    final ctrl = await initialize(tester, backend, quotaNow: () => now);
    final previous = ctrl.quotaForAccount(primary)!;
    backend.emitWorkerStatus(secondary.id, 'running');
    await _poll(tester);

    now = now.add(const Duration(minutes: 1));
    backend.quotaGroupOverrides[primary.id] = [];
    backend.quotaGroupOverrides[secondary.id] = [
      {'displayName': 'Group without balances'},
    ];
    backend.quotaCalls.clear();
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(
      backend.quotaCalls.map((call) => call.id),
      unorderedEquals([primary.id, secondary.id]),
    );
    expect(_quotaTitles(ctrl, primary), [primary.id]);
    expect(ctrl.quotaForAccount(primary)!.fetchedAt, previous.fetchedAt);
    expect(ctrl.quotaGroups.single.displayName, primary.id);
    expect(ctrl.quotaForAccount(secondary), isNull);

    backend.quotaGroupOverrides.clear();
    backend.quotaCalls.clear();
    backend.titles[primary.id] = 'Recovered quota';
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(
      backend.quotaCalls.map((call) => call.id),
      unorderedEquals([primary.id, secondary.id]),
    );
    expect(_quotaTitles(ctrl, primary), ['Recovered quota']);
    expect(_quotaTitles(ctrl, secondary), [secondary.id]);
  });

  testWidgets('menu refreshes after a quota reset within the cooldown', (
    tester,
  ) async {
    var now = DateTime.utc(2026, 6, 1);
    final resetTime = now.add(const Duration(seconds: 20));
    final backend = _QuotaBackend([primary]);
    backend.quotaGroupOverrides[primary.id] = [
      {
        'displayName': 'Before reset',
        'buckets': [
          {
            'window': '5h',
            'remainingFraction': 0.1,
            'resetTime': resetTime.toIso8601String(),
          },
        ],
      },
    ];
    final ctrl = await initialize(tester, backend, quotaNow: () => now);
    final beforeReset = ctrl.quotaForAccount(primary)!;
    expect(beforeReset.fetchedAt, now);
    expect(beforeReset.groups.single.buckets.single.resetTime, resetTime);
    backend.quotaGroupOverrides.clear();
    backend.titles[primary.id] = 'After reset';
    backend.quotaCalls.clear();

    now = resetTime.subtract(const Duration(seconds: 1));
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(backend.quotaCalls, isEmpty);
    expect(_quotaTitles(ctrl, primary), ['Before reset']);

    now = resetTime.add(const Duration(seconds: 1));
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(backend.quotaCalls.single.id, primary.id);
    expect(_quotaTitles(ctrl, primary), ['After reset']);
  });

  testWidgets('menu retries an empty manual refresh within the cooldown', (
    tester,
  ) async {
    var now = DateTime.utc(2026, 6, 1);
    final backend = _QuotaBackend([primary]);
    final ctrl = await initialize(tester, backend, quotaNow: () => now);
    final fetchedAt = ctrl.quotaForAccount(primary)!.fetchedAt;
    now = now.add(const Duration(seconds: 5));

    backend.quotaGroupOverrides[primary.id] = [];
    await _poll(tester, ctrl.refreshQuota());
    expect(_quotaTitles(ctrl, primary), [primary.id]);
    expect(ctrl.quotaForAccount(primary)!.fetchedAt, fetchedAt);
    expect(ctrl.quotaGroups.single.displayName, primary.id);

    backend.quotaGroupOverrides.clear();
    backend.quotaCalls.clear();
    backend.titles[primary.id] = 'Recovered quota';
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(backend.quotaCalls.single.id, primary.id);
    expect(_quotaTitles(ctrl, primary), ['Recovered quota']);
  });

  testWidgets('switching shows cached quota while the new server loads', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary, secondary]);
    final ctrl = await initialize(tester, backend);
    backend.emitWorkerStatus(secondary.id, 'running');
    await _poll(tester);
    backend.titles[secondary.id] = 'Cached quota';
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(_quotaTitles(ctrl, secondary), ['Cached quota']);

    backend.holdNextQuotaFor = secondary.id;
    backend.titles[secondary.id] = 'New quota';
    await ctrl.switchAccount(secondary.id);
    expect(ctrl.quotaGroups.map((group) => group.displayName), [
      'Cached quota',
    ]);
    await _poll(tester);
    expect(backend.heldQuota, isNotNull);
    expect(ctrl.quotaGroups.map((group) => group.displayName), [
      'Cached quota',
    ]);

    backend.deliverHeldQuota();
    await _poll(tester);
    expect(ctrl.quotaGroups.single.displayName, 'New quota');
  });

  for (final stopAll in [true, false]) {
    final action = stopAll ? 'stopping all workers' : 'stopping one worker';
    testWidgets('a restarted worker refreshes quota after $action', (
      tester,
    ) async {
      final backend = _QuotaBackend([primary, secondary]);
      final ctrl = await initialize(tester, backend);
      ctrl.startPoolWorker(secondary.id);
      backend.holdNextQuotaFor = secondary.id;
      final oldRefresh = ctrl.refreshAccountQuotas();
      expect(backend.heldQuota, isNotNull);

      if (stopAll) {
        ctrl.stopAllPoolWorkers();
      } else {
        ctrl.stopPoolWorker(secondary.id);
      }
      expect(ctrl.poolWorkerStatusFor(secondary.id).isRunning, isFalse);
      ctrl.startPoolWorker(secondary.id);
      backend.titles[secondary.id] = 'Restarted worker quota';
      await _poll(tester, ctrl.refreshAccountQuotas());
      expect(_quotaTitles(ctrl, secondary), ['Restarted worker quota']);

      backend.deliverHeldQuota();
      await _poll(tester, oldRefresh);
      expect(_quotaTitles(ctrl, secondary), ['Restarted worker quota']);
    });
  }

  testWidgets('a worker cannot supply quota for a different sign-in', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary, secondary]);
    final ctrl = await initialize(tester, backend);
    backend.emitWorkerStatus(secondary.id, 'running');
    await _poll(tester);
    final replacement = secondary.copyWith(email: 'new@example.com');
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(accounts: [primary, replacement]),
    );
    backend.emitWorkerStatus(secondary.id, 'running');
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(ctrl.quotaForAccount(replacement), isNull);

    backend.emitWorkerStatus(secondary.id, 'stopped');
    backend.emitWorkerStatus(secondary.id, 'running');
    await _poll(tester);
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(_quotaTitles(ctrl, replacement), [secondary.id]);
    expect(ctrl.quotaForAccount(secondary), isNull);
  });

  testWidgets('logout clears quota and menu refresh skips the active server', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary]);
    final ctrl = await initialize(tester, backend);
    expect(ctrl.quotaForAccount(primary), isNotNull);

    await _poll(tester, ctrl.logout());
    expect(ctrl.quotaForAccount(primary), isNull);
    expect(ctrl.quotaGroups, isEmpty);

    backend.quotaCalls.clear();
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(backend.quotaCalls, isEmpty);
  });

  testWidgets('a forced refresh wins over a late cached response', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary]);
    final ctrl = await initialize(tester, backend);
    backend.holdNextQuotaFor = primary.id;
    final cached = ctrl.refreshQuota(forceRefresh: false);
    backend.titles[primary.id] = 'Fresh';
    await _poll(tester, ctrl.refreshQuota());
    expect(_quotaTitles(ctrl, primary), ['Fresh']);
    backend.deliverHeldQuota();
    await _poll(tester, cached);
    expect(_quotaTitles(ctrl, primary), ['Fresh']);
    expect(ctrl.refreshingQuota, isFalse);
  });

  testWidgets('a changed email invalidates cached and in-flight quota', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary]);
    final ctrl = await initialize(tester, backend);
    expect(ctrl.quotaForAccount(primary), isNotNull);
    backend.holdNextQuotaFor = primary.id;
    final oldRefresh = ctrl.refreshQuota();
    expect(backend.heldQuota, isNotNull);

    backend.emails[primary.id] = 'new@example.com';
    backend.failingQuotaProfile = primary.id;
    await _poll(tester, ctrl.refreshAuthAndProfile());
    expect(ctrl.activeAccount.email, 'new@example.com');
    expect(ctrl.quotaForAccount(primary), isNull);
    expect(ctrl.quotaForAccount(ctrl.activeAccount), isNull);
    expect(ctrl.quotaGroups, isEmpty);

    backend.deliverHeldQuota();
    await _poll(tester, oldRefresh);
    expect(ctrl.quotaForAccount(ctrl.activeAccount), isNull);
    expect(ctrl.quotaGroups, isEmpty);
  });

  testWidgets('changing the active email in settings clears displayed quota', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary]);
    final ctrl = await initialize(tester, backend);
    expect(ctrl.quotaGroups.single.displayName, primary.id);

    final replacement = primary.copyWith(email: 'new@example.com');
    ctrl.updateClientSettings(ctrl.settings.copyWith(accounts: [replacement]));
    expect(ctrl.activeAccount.email, replacement.email);
    expect(ctrl.quotaForAccount(primary), isNull);
    expect(ctrl.quotaForAccount(replacement), isNull);
    expect(ctrl.quotaGroups, isEmpty);
  });

  testWidgets('late quota from the previous account is ignored', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary, secondary]);
    final ctrl = await initialize(tester, backend);
    backend.holdNextQuotaFor = primary.id;
    backend.titles[primary.id] = 'Stale quota';
    final oldRefresh = ctrl.refreshQuota();
    expect(backend.heldQuota, isNotNull);

    await ctrl.switchAccount(secondary.id);
    backend.deliverHeldQuota();
    await _poll(tester, oldRefresh);
    expect(_quotaTitles(ctrl, primary), ['default']);
    expect(_quotaTitles(ctrl, secondary), ['secondary']);
    expect(ctrl.quotaGroups.single.displayName, 'secondary');
  });

  testWidgets('forced refresh bypasses the 1-minute cooldown', (tester) async {
    var now = DateTime.utc(2026, 6, 1);
    final backend = _QuotaBackend([primary]);
    final ctrl = await initialize(tester, backend, quotaNow: () => now);
    backend.titles[primary.id] = 'Manual fresh';
    backend.quotaCalls.clear();

    now = now.add(const Duration(seconds: 5));
    await _poll(tester, ctrl.refreshAccountQuotas());
    expect(backend.quotaCalls, isEmpty);
    expect(_quotaTitles(ctrl, primary), [primary.id]);

    await _poll(tester, ctrl.refreshAccountQuotas(force: true));
    expect(backend.quotaCalls.single, (
      id: primary.id,
      pool: false,
      forceRefresh: true,
    ));
    expect(_quotaTitles(ctrl, primary), ['Manual fresh']);
  });

  testWidgets(
    'probeSleeping probes sleeping accounts with bounded concurrency 2 and stops ephemeral workers',
    (tester) async {
      final acc1 = _profile('acc1');
      final acc2 = _profile('acc2');
      final acc3 = _profile('acc3');
      final backend = _QuotaBackend(
        [primary, acc1, acc2, acc3],
        nativeLoaded: true,
        supportsEventWakeup: true,
      )..asyncProbeStartup = true;
      final ctrl = _TestQuotaController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(_quotaTitles(ctrl, primary), [primary.id]);
      expect(ctrl.quotaForAccount(acc1), isNull);
      expect(ctrl.quotaForAccount(acc2), isNull);
      expect(ctrl.quotaForAccount(acc3), isNull);

      backend.quotaCalls.clear();
      final refresh = ctrl.refreshAccountQuotas(
        force: true,
        probeSleeping: true,
      );
      expect(ctrl.refreshingAccountQuotas, isTrue);
      // Bounded concurrency = 2: only the first 2 sleeping workers start initially.
      expect(backend.startedProbeIds, [acc1.id, acc2.id]);
      expect(backend.maxConcurrentProbes, 2);

      // Deliver running status for the first 2 probes; they verify auth/email,
      // fetch quota, stop themselves, and free slots for acc3.
      backend.emitWorkerStatus(acc1.id, 'running');
      backend.emitWorkerStatus(acc2.id, 'running');
      for (var i = 0; i < 6; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }

      expect(_quotaTitles(ctrl, acc1), [acc1.id]);
      expect(_quotaTitles(ctrl, acc2), [acc2.id]);
      expect(backend.stoppedWorkers, containsAll([acc1.id, acc2.id]));
      expect(backend.startedProbeIds, [acc1.id, acc2.id, acc3.id]);
      expect(backend.maxConcurrentProbes, 2);

      backend.emitWorkerStatus(acc3.id, 'running');
      for (var i = 0; i < 6; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await refresh;

      expect(ctrl.refreshingAccountQuotas, isFalse);
      expect(_quotaTitles(ctrl, acc3), [acc3.id]);
      expect(backend.probeStartCalls, 3);
      expect(backend.poolStartCalls, 0);
      expect(backend.stoppedWorkers, unorderedEquals([acc1.id, acc2.id, acc3.id]));
      expect(ctrl.poolWorkerStatuses, isEmpty);
    },
  );

  testWidgets(
    'startPoolWorker replaces a mid-probe sidecar-less worker with a full worker that probe cleanup does not stop',
    (tester) async {
      final backend = _QuotaBackend(
        [primary, secondary],
        nativeLoaded: true,
        supportsEventWakeup: true,
      );
      final ctrl = _TestQuotaController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();
      await tester.pump(Duration.zero);

      backend.holdNextQuotaFor = secondary.id;
      final refresh = ctrl.refreshAccountQuotas(
        force: true,
        probeSleeping: true,
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      expect(backend.heldQuota, isNotNull);
      expect(ctrl.isQuotaProbeWorker(secondary.id), isTrue);
      final probePid = ctrl.poolWorkerStatusFor(secondary.id).pid;

      // Account Cluster claims the worker mid-probe: replaces sidecar-less probe
      // with a full sidecar-enabled worker.
      final fullWorker = ctrl.startPoolWorker(secondary.id);
      expect(fullWorker.isRunning, isTrue);
      expect(fullWorker.pid, isNot(probePid));
      expect(ctrl.isQuotaProbeWorker(secondary.id), isFalse);
      expect(backend.poolStartCalls, 1);
      expect(backend.stoppedWorkers, [secondary.id]);

      backend.deliverHeldQuota();
      for (var i = 0; i < 5; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await refresh;

      // Probe's finally block must not stop the newly started full worker.
      expect(backend.stoppedWorkers, [secondary.id]);
      expect(ctrl.poolWorkerStatusFor(secondary.id).isRunning, isTrue);
      expect(ctrl.poolWorkerStatusFor(secondary.id).pid, fullWorker.pid);
    },
  );

  testWidgets(
    'probeSleeping stops ephemeral worker cleanly when profile previously had error status',
    (tester) async {
      final backend = _QuotaBackend(
        [primary, secondary],
        nativeLoaded: true,
        supportsEventWakeup: true,
      );
      final ctrl = _TestQuotaController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();
      await tester.pump(Duration.zero);

      // Seed a stale error entry for secondary before probing.
      backend.emitWorkerStatus(secondary.id, 'error');
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(ctrl.poolWorkerStatusFor(secondary.id).isError, isTrue);
      backend.stoppedWorkers.clear();

      final refresh = ctrl.refreshAccountQuotas(
        force: true,
        probeSleeping: true,
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await refresh;

      expect(_quotaTitles(ctrl, secondary), [secondary.id]);
      expect(ctrl.isQuotaProbeWorker(secondary.id), isFalse);
      expect(backend.stoppedWorkers, [secondary.id]);
      expect(ctrl.poolWorkerStatuses, isEmpty);
    },
  );

  testWidgets(
    'setInTray(false) skips immediate quota catch-up when a refresh is already in progress',
    (tester) async {
      var now = DateTime.utc(2026, 6, 1, 12, 0);
      final backend = _QuotaBackend(
        [primary],
        nativeLoaded: true,
        supportsEventWakeup: true,
      );
      final ctrl = _TestQuotaController(backend: backend, quotaNow: () => now);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump(const Duration(seconds: 4));
      for (var i = 0; i < 6; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }

      backend.quotaCalls.clear();
      backend.holdNextQuotaFor = primary.id;
      final inFlight = ctrl.refreshAccountQuotas(force: true);
      await tester.pump();
      expect(backend.quotaCalls, hasLength(1));

      ctrl.setInTray(true);
      now = now.add(const Duration(minutes: 6));
      await tester.pump(const Duration(minutes: 6));

      // Restoring while a refresh is still active must not fire a duplicate catch-up.
      ctrl.setInTray(false);
      await tester.pump();
      expect(backend.quotaCalls, hasLength(1));

      backend.deliverHeldQuota();
      for (var i = 0; i < 4; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await inFlight;
    },
  );

  testWidgets(
    'probeSleeping rejects unauthenticated or mismatched-email profiles and still stops probe workers',
    (tester) async {
      final unauth = _profile('unauth');
      final wrongEmail = _profile('wrong');
      final backend = _QuotaBackend(
        [primary, unauth, wrongEmail],
        nativeLoaded: true,
        supportsEventWakeup: true,
      )
        ..unauthenticatedProfiles.add(unauth.id)
        ..userEmailOverrides[wrongEmail.id] = 'someone-else@example.com';
      final ctrl = _TestQuotaController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();
      await tester.pump(Duration.zero);

      backend.quotaCalls.clear();
      final refresh = ctrl.refreshAccountQuotas(
        force: true,
        probeSleeping: true,
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await refresh;

      expect(ctrl.quotaForAccount(unauth), isNull);
      expect(ctrl.quotaForAccount(wrongEmail), isNull);
      expect(
        backend.quotaCalls.where((c) => c.id == unauth.id || c.id == wrongEmail.id),
        isEmpty,
      );
      expect(backend.stoppedWorkers, unorderedEquals([unauth.id, wrongEmail.id]));
      expect(ctrl.poolWorkerStatuses, isEmpty);
    },
  );

  testWidgets('probeSleeping skips spawning when native backend is not loaded', (
    tester,
  ) async {
    final backend = _QuotaBackend([primary, secondary], nativeLoaded: false);
    final ctrl = await initialize(tester, backend);
    backend.quotaCalls.clear();

    await _poll(
      tester,
      ctrl.refreshAccountQuotas(force: true, probeSleeping: true),
    );
    expect(backend.probeStartCalls, 0);
    expect(backend.poolStartCalls, 0);
    expect(backend.quotaCalls.single.id, primary.id);
    expect(ctrl.quotaForAccount(secondary), isNull);
  });

  testWidgets(
    '5-minute auto-refresh fires periodically, resets after manual refresh, pauses in tray, and stops cleanly offline',
    (tester) async {
      var now = DateTime.utc(2026, 6, 1, 12, 0);
      final backend = _QuotaBackend(
        [primary, secondary],
        nativeLoaded: true,
        supportsEventWakeup: true,
      );
      final ctrl = _TestQuotaController(backend: backend, quotaNow: () => now);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      for (var i = 0; i < 6; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      // Clear initial bootstrap + 3s follow-up refresh.
      await tester.pump(const Duration(seconds: 4));
      for (var i = 0; i < 6; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      backend.quotaCalls.clear();
      backend.probeStartCalls = 0;
      backend.titles[primary.id] = 'Auto 5m primary';
      backend.titles[secondary.id] = 'Auto 5m secondary';

      // Just before 5 minutes (4s already elapsed since init): no auto-refresh yet.
      await tester.pump(const Duration(minutes: 4, seconds: 55));
      expect(backend.quotaCalls, isEmpty);

      // At 5 minutes: auto-refresh triggers for both active and sleeping accounts.
      now = now.add(AgyController.quotaAutoRefreshInterval);
      await tester.pump(const Duration(seconds: 1));
      for (var i = 0; i < 8; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      expect(
        backend.quotaCalls.map((c) => c.id),
        unorderedEquals([primary.id, secondary.id]),
      );
      expect(_quotaTitles(ctrl, primary), ['Auto 5m primary']);
      expect(_quotaTitles(ctrl, secondary), ['Auto 5m secondary']);
      expect(backend.probeStartCalls, 1);

      // Manual refresh at +4m resets the 5-minute countdown.
      backend.quotaCalls.clear();
      await tester.pump(const Duration(minutes: 4));
      now = now.add(const Duration(minutes: 4));
      final manual = ctrl.refreshAccountQuotas(force: true, probeSleeping: true);
      for (var i = 0; i < 8; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await manual;
      expect(backend.quotaCalls.map((c) => c.id), unorderedEquals([primary.id, secondary.id]));

      // 2 minutes after manual (6m since previous auto): still no timer tick.
      backend.quotaCalls.clear();
      await tester.pump(const Duration(minutes: 2));
      expect(backend.quotaCalls, isEmpty);

      // Pause in tray for 6 minutes: no background refreshes while hidden.
      ctrl.setInTray(true);
      await tester.pump(const Duration(minutes: 6));
      now = now.add(const Duration(minutes: 8));
      expect(backend.quotaCalls, isEmpty);

      // Restoring from tray after >= 5 minutes triggers an immediate refresh.
      ctrl.setInTray(false);
      for (var i = 0; i < 8; i++) {
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      expect(
        backend.quotaCalls.map((c) => c.id),
        unorderedEquals([primary.id, secondary.id]),
      );

      // Stopping the server cancels the auto-refresh timer cleanly.
      backend.quotaCalls.clear();
      ctrl.stopServer();
      await tester.pump(const Duration(minutes: 6));
      expect(backend.quotaCalls, isEmpty);
    },
  );

  testWidgets('custom quotaRefreshInterval controls periodic schedule', (
    tester,
  ) async {
    final backend = _QuotaBackend(
      [primary],
      nativeLoaded: true,
      supportsEventWakeup: true,
    );
    final ctrl = _TestQuotaController(
      backend: backend,
      quotaRefreshInterval: const Duration(seconds: 30),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await tester.pump(const Duration(seconds: 4));
    for (var i = 0; i < 6; i++) {
      await tester.pump();
      await tester.pump(Duration.zero);
    }
    backend.quotaCalls.clear();

    await tester.pump(const Duration(seconds: 25));
    expect(backend.quotaCalls, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(Duration.zero);
    }
    expect(backend.quotaCalls.single.id, primary.id);
  });

  testWidgets(
    'persists account quotas across restarts and restores them immediately on startup',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('agy_quota_cache_');
      final cacheFile = File('${tempDir.path}/account_quotas_cache.json');
      final now = DateTime.utc(2026, 6, 1, 12, 0);
      final resetFuture = now.add(const Duration(hours: 3));
      try {
        final backend1 = _QuotaBackend(
          [primary, secondary],
          nativeLoaded: true,
          supportsEventWakeup: true,
        );
        backend1.quotaGroupOverrides[primary.id] = [
          {
            'displayName': 'Persisted primary',
            'buckets': [
              {
                'bucketId': 'p-5h',
                'window': '5h',
                'remainingFraction': 0.85,
                'resetTime': resetFuture.toIso8601String(),
              },
            ],
          },
        ];
        backend1.quotaGroupOverrides[secondary.id] = [
          {
            'displayName': 'Persisted secondary',
            'buckets': [
              {
                'bucketId': 's-5h',
                'window': '5h',
                'remainingFraction': 0.60,
                'resetTime': resetFuture.toIso8601String(),
              },
            ],
          },
        ];

        final ctrl1 = _TestQuotaController(
          backend: backend1,
          quotaCacheFile: cacheFile,
          quotaNow: () => now,
        );
        try {
          await ctrl1.initialize();
          for (var i = 0; i < 6; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          final refresh = ctrl1.refreshAccountQuotas(
            force: true,
            probeSleeping: true,
          );
          for (var i = 0; i < 8; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          await refresh;
          expect(_quotaTitles(ctrl1, primary), ['Persisted primary']);
          expect(_quotaTitles(ctrl1, secondary), ['Persisted secondary']);
        } finally {
          ctrl1.dispose();
        }
        expect(cacheFile.existsSync(), isTrue);

        // Simulate a cold restart with stopped server: cached limits load immediately.
        final backend2 = _QuotaBackend(
          [primary, secondary],
          nativeLoaded: true,
          supportsEventWakeup: true,
        )..serverState = 'stopped';
        final ctrl2 = _TestQuotaController(
          backend: backend2,
          quotaCacheFile: cacheFile,
          quotaNow: () => now.add(const Duration(minutes: 10)),
        );
        try {
          await ctrl2.initialize();
          expect(_quotaTitles(ctrl2, primary), ['Persisted primary']);
          expect(_quotaTitles(ctrl2, secondary), ['Persisted secondary']);
          expect(ctrl2.quotaGroups.single.displayName, 'Persisted primary');
          expect(
            ctrl2
                .quotaForAccount(secondary)!
                .groups
                .single
                .buckets
                .single
                .remainingFraction,
            0.60,
          );
        } finally {
          ctrl2.dispose();
        }
      } finally {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
  );

  testWidgets(
    'selective refresh probes only sleeping accounts whose limits expired, went dirty, or lack cache',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('agy_quota_sel_');
      final cacheFile = File('${tempDir.path}/account_quotas_cache.json');
      final freshFull = _profile('fresh_full');
      final freshFuture = _profile('fresh_future');
      final expiredAcc = _profile('expired_acc');
      final dirtyAcc = _profile('dirty_acc');
      final profiles = [primary, freshFull, freshFuture, expiredAcc, dirtyAcc];
      var now = DateTime.utc(2026, 6, 1, 12, 0);
      try {
        // Seed initial cache via first controller run.
        final seedBackend = _QuotaBackend(
          profiles,
          nativeLoaded: true,
          supportsEventWakeup: true,
        );
        seedBackend.quotaGroupOverrides[primary.id] = [
          {
            'displayName': 'Primary v1',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.9,
                'resetTime': now.add(const Duration(hours: 4)).toIso8601String(),
              },
            ],
          },
        ];
        seedBackend.quotaGroupOverrides[freshFull.id] = [
          {
            'displayName': 'Full v1',
            'buckets': [
              {'window': '5h', 'remainingFraction': 1.0},
            ],
          },
        ];
        seedBackend.quotaGroupOverrides[freshFuture.id] = [
          {
            'displayName': 'Future v1',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.6,
                'resetTime': now.add(const Duration(hours: 3)).toIso8601String(),
              },
            ],
          },
        ];
        seedBackend.quotaGroupOverrides[expiredAcc.id] = [
          {
            'displayName': 'Expired v1',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.2,
                'resetTime': now
                    .add(const Duration(minutes: 20))
                    .toIso8601String(),
              },
            ],
          },
        ];
        seedBackend.quotaGroupOverrides[dirtyAcc.id] = [
          {
            'displayName': 'Dirty v1',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.8,
                'resetTime': now.add(const Duration(hours: 4)).toIso8601String(),
              },
            ],
          },
        ];

        final seedCtrl = _TestQuotaController(
          backend: seedBackend,
          quotaCacheFile: cacheFile,
          quotaNow: () => now,
        );
        try {
          await seedCtrl.initialize();
          for (var i = 0; i < 6; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          final seedRefresh = seedCtrl.refreshAccountQuotas(
            force: true,
            probeSleeping: true,
          );
          for (var i = 0; i < 12; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          await seedRefresh;
          // Mark dirtyAcc as having consumed quota right before shutdown.
          seedCtrl.markQuotaDirty(dirtyAcc);
        } finally {
          seedCtrl.dispose();
        }

        // Restart 30 minutes later: expiredAcc's 20m reset has passed; dirtyAcc
        // was marked dirty; freshFull (100%) and freshFuture (reset in 2.5h) are untouched.
        now = now.add(const Duration(minutes: 30));
        final restartBackend = _QuotaBackend(
          profiles,
          nativeLoaded: true,
          supportsEventWakeup: true,
        );
        restartBackend.quotaGroupOverrides[primary.id] = [
          {
            'displayName': 'Primary v2',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.9,
                'resetTime': now.add(const Duration(hours: 4)).toIso8601String(),
              },
            ],
          },
        ];
        restartBackend.quotaGroupOverrides[expiredAcc.id] = [
          {
            'displayName': 'Expired v2',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 1.0,
                'resetTime': now.add(const Duration(hours: 5)).toIso8601String(),
              },
            ],
          },
        ];
        restartBackend.quotaGroupOverrides[dirtyAcc.id] = [
          {
            'displayName': 'Dirty v2',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.55,
                'resetTime': now.add(const Duration(hours: 3)).toIso8601String(),
              },
            ],
          },
        ];

        final ctrl = _TestQuotaController(
          backend: restartBackend,
          quotaCacheFile: cacheFile,
          quotaNow: () => now,
        );
        try {
          await ctrl.initialize();
          await tester.pump(const Duration(seconds: 4));
          for (var i = 0; i < 6; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          restartBackend.startedProbeIds.clear();
          restartBackend.quotaCalls.clear();

          // Opening the account switcher calls refreshAccountQuotas() with default flags.
          final menuRefresh = ctrl.refreshAccountQuotas();
          for (var i = 0; i < 12; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          await menuRefresh;

          expect(
            restartBackend.startedProbeIds,
            unorderedEquals([expiredAcc.id, dirtyAcc.id]),
          );
          expect(_quotaTitles(ctrl, freshFull), ['Full v1']);
          expect(_quotaTitles(ctrl, freshFuture), ['Future v1']);
          expect(_quotaTitles(ctrl, expiredAcc), ['Expired v2']);
          expect(_quotaTitles(ctrl, dirtyAcc), ['Dirty v2']);

          // Subsequent 5-minute auto-refresh skips all 4 sleeping accounts since
          // none are dirty or expired.
          restartBackend.startedProbeIds.clear();
          restartBackend.quotaCalls.clear();
          now = now.add(AgyController.quotaAutoRefreshInterval);
          await tester.pump(AgyController.quotaAutoRefreshInterval);
          for (var i = 0; i < 8; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          expect(restartBackend.startedProbeIds, isEmpty);
          expect(restartBackend.quotaCalls.map((c) => c.id), [primary.id]);
        } finally {
          ctrl.dispose();
        }
      } finally {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
  );

  testWidgets(
    'sending a chat message marks the active account dirty and bypasses the 1-minute cooldown on menu open',
    (tester) async {
      var now = DateTime.utc(2026, 6, 1, 12, 0);
      final backend = _QuotaBackend([primary]);
      final ctrl = createHermeticController(backend: backend, quotaNow: () => now);
      try {
        await ctrl.initialize();
        await _poll(tester);
        backend.titles[primary.id] = 'After chat turn';
        backend.quotaCalls.clear();

        now = now.add(const Duration(seconds: 10));
        await _poll(tester, ctrl.rpc('SendUserCascadeMessage', const {}));

        await _poll(tester, ctrl.refreshAccountQuotas());
        expect(backend.quotaCalls.single.id, primary.id);
        expect(_quotaTitles(ctrl, primary), ['After chat turn']);
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'failed auto-probe backs off for 5 minutes until an explicit Refresh is requested',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('agy_quota_backoff_');
      final cacheFile = File('${tempDir.path}/account_quotas_cache.json');
      final unauth = _profile('unauth');
      var now = DateTime.utc(2026, 6, 1, 12, 0);
      try {
        final backend = _QuotaBackend(
          [primary, unauth],
          nativeLoaded: true,
          supportsEventWakeup: true,
        )..unauthenticatedProfiles.add(unauth.id);
        final ctrl = _TestQuotaController(
          backend: backend,
          quotaCacheFile: cacheFile,
          quotaNow: () => now,
        );
        try {
          await ctrl.initialize();
          await tester.pump(const Duration(seconds: 4));
          for (var i = 0; i < 6; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          backend.startedProbeIds.clear();

          // First menu open attempts to probe unauth once and records backoff.
          final first = ctrl.refreshAccountQuotas();
          for (var i = 0; i < 8; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          await first;
          expect(backend.startedProbeIds, [unauth.id]);

          // Second menu open 10 seconds later must not respawn the failing probe.
          backend.startedProbeIds.clear();
          now = now.add(const Duration(seconds: 10));
          final second = ctrl.refreshAccountQuotas();
          for (var i = 0; i < 6; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          await second;
          expect(backend.startedProbeIds, isEmpty);

          // Explicit manual Refresh clears backoff and retries.
          final manual = ctrl.refreshAccountQuotas(
            force: true,
            probeSleeping: true,
          );
          for (var i = 0; i < 8; i++) {
            await tester.pump();
            await tester.pump(Duration.zero);
          }
          await manual;
          expect(backend.startedProbeIds, [unauth.id]);
        } finally {
          ctrl.dispose();
        }
      } finally {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
  );
}
