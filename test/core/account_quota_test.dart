import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';

AccountProfile _profile(String id) => AccountProfile(
  id: id,
  appDataDir: 'antigravity',
  email: '$id@example.com',
  isolated: id != 'default',
);

class _QuotaBackend extends FakeNativeBackend {
  _QuotaBackend(List<AccountProfile> profiles)
    : emails = {for (final profile in profiles) profile.id: profile.email},
      super(
        nativeLoaded: false,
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
  String? failingQuotaProfile;
  String? holdNextQuotaFor;
  CoreEvent? heldQuota;
  Completer<void>? holdNextPoll;
  bool signedIn = true;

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
    _events.add(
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
    expect(method, 'RetrieveUserQuotaSummary');
    _quotaReply(requestId, profileId, body, pool: true);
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
    return const ServerStatus(state: 'running', pid: 9001, port: 9000);
  }

  void emitWorkerStatus(String id, String state) => _events.add(
    CoreEvent.fromJson({
      'type': 'poolWorkerStatus',
      'profileId': id,
      'status': {
        'state': state,
        if (state == 'running') ...{'pid': 9001, 'port': 9000},
      },
    }),
  );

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
      _events.add(reply);
    }
  }

  void deliverHeldQuota() {
    _events.add(heldQuota!);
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
    final ctrl = AgyController(backend: backend, quotaNow: quotaNow);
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
}
