import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _firstWorkspace = 'file:///git-scope-first';
const _secondWorkspace = 'file:///git-scope-second';

class _GitController extends HermeticTestController {
  _GitController() : super(backend: FakeNativeBackend()) {
    updateClientSettings(
      const ClientSettings(activeWorkspaceUri: _firstWorkspace),
    );
  }

  bool running = true;
  String? error;
  final commitResults = <Completer<bool>>[];
  final commitMessages = <String>[];
  final generatedResult = Completer<String?>();
  final stageResult = Completer<bool>();
  final unstageResult = Completer<bool>();
  final fetchResults = <Completer<({bool ok, String output})>>[];
  int branchRequests = 0;
  int logRequests = 0;
  int generateCalls = 0;
  int stageCalls = 0;
  int unstageCalls = 0;

  @override
  String? get lastError => error;

  @override
  ServerStatus get serverStatus => running
      ? const ServerStatus(state: 'running', port: 7671)
      : const ServerStatus(state: 'stopped', port: 0);

  @override
  VcsState get vcsState => const VcsState(
    currentRef: 'main',
    workingChanges: [VcsChangeItem(path: 'working.txt', status: 'M')],
    stagedChanges: [VcsChangeItem(path: 'staged.txt', status: 'M')],
  );

  @override
  Future<bool> gitCommit(String message) {
    commitMessages.add(message);
    final result = Completer<bool>();
    commitResults.add(result);
    return result.future;
  }

  @override
  Future<String?> generateCommitMessage() {
    generateCalls++;
    return generatedResult.future;
  }

  @override
  Future<bool> gitStage(String path, {VcsState? snapshot}) {
    stageCalls++;
    return stageResult.future;
  }

  @override
  Future<bool> gitUnstage(String path, {VcsState? snapshot}) {
    unstageCalls++;
    return unstageResult.future;
  }

  @override
  Future<({bool ok, String output})> gitFetch() {
    final result = Completer<({bool ok, String output})>();
    fetchResults.add(result);
    return result.future;
  }

  @override
  Future<List<({String name, bool isCurrent})>> gitListBranches() async {
    branchRequests++;
    return [];
  }

  @override
  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async {
    logRequests++;
    return [];
  }
}

Future<void> _pumpGit(WidgetTester tester, AgyController controller) =>
    tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: InspectorPanel(
            controller: controller,
            activeTab: InspectorTab.git,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      ),
    );

final _commit = find.widgetWithText(FilledButton, 'Commit');
final _message = find.widgetWithText(TextField, 'Commit message…');

Finder _action(String tooltip) => find.byWidgetPredicate(
  (widget) => widget is IconButton && widget.tooltip == tooltip,
);

bool _enabled(WidgetTester tester, String tooltip) =>
    tester.widget<IconButton>(_action(tooltip)).onPressed != null;

void main() {
  testWidgets('Fetch refreshes only the current workspace after a switch', (
    tester,
  ) async {
    final ctrl = _GitController();
    addTearDown(ctrl.dispose);
    await _pumpGit(tester, ctrl);
    final fetch = find.widgetWithText(ActionChip, 'Fetch');
    await tester.tap(fetch);
    await tester.pump();
    expect(tester.widget<ActionChip>(fetch).onPressed, isNull);

    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeWorkspaceUri: _secondWorkspace),
    );
    await tester.pump();
    expect(tester.widget<ActionChip>(fetch).onPressed, isNotNull);
    await tester.tap(fetch);
    await tester.pump();
    expect(ctrl.fetchResults, hasLength(2));

    ctrl.fetchResults.first.complete((ok: false, output: 'Old failure'));
    await tester.pump();
    expect(tester.widget<ActionChip>(fetch).onPressed, isNull);
    expect(find.byType(SnackBar), findsNothing);
    expect(ctrl.branchRequests, 0);
    expect(ctrl.logRequests, 0);

    ctrl.fetchResults.last.complete((ok: true, output: ''));
    await tester.pumpAndSettle();
    expect(tester.widget<ActionChip>(fetch).onPressed, isNotNull);
    expect(ctrl.branchRequests, 1);
    expect(ctrl.logRequests, 1);
    expect(find.text('Fetch succeeded'), findsOneWidget);
  });

  testWidgets(
    'A late commit cannot release Git actions in the next workspace',
    (tester) async {
      final ctrl = _GitController();
      addTearDown(ctrl.dispose);
      await _pumpGit(tester, ctrl);

      await tester.enterText(_message, 'First workspace draft');
      await tester.pump();
      await tester.tap(_commit);
      await tester.pump();
      expect(ctrl.commitMessages, ['First workspace draft']);
      expect(_enabled(tester, 'Generate commit message'), isFalse);

      // A settings update can change the workspace without a generation change.
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeWorkspaceUri: _secondWorkspace),
      );
      await tester.pump();
      expect(tester.widget<TextField>(_message).controller!.text, isEmpty);
      expect(_enabled(tester, 'Generate commit message'), isTrue);

      await tester.tap(_action('Generate commit message'));
      await tester.pump();
      expect(ctrl.generateCalls, 1);
      expect(_enabled(tester, 'Stage'), isFalse);
      ctrl.commitResults.single.complete(true);
      await tester.pump();
      expect(_enabled(tester, 'Stage'), isFalse);
      expect(_enabled(tester, 'Generate commit message'), isFalse);
      expect(find.byType(SnackBar), findsNothing);

      ctrl.generatedResult.complete('Second workspace message');
      await tester.pump();
      expect(
        tester.widget<TextField>(_message).controller!.text,
        'Second workspace message',
      );
      expect(_enabled(tester, 'Stage'), isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Replacing the controller invalidates an in-flight stage', (
    tester,
  ) async {
    final previous = _GitController();
    final current = _GitController();
    addTearDown(previous.dispose);
    addTearDown(current.dispose);
    await _pumpGit(tester, previous);

    await tester.tap(_action('Stage'));
    await tester.pump();
    expect(previous.stageCalls, 1);
    expect(_enabled(tester, 'Unstage'), isFalse);

    await _pumpGit(tester, current);
    expect(_enabled(tester, 'Unstage'), isTrue);
    await tester.tap(_action('Unstage'));
    await tester.pump();
    expect(current.unstageCalls, 1);

    previous.stageResult.complete(false);
    await tester.pump();
    expect(_enabled(tester, 'Stage'), isFalse);
    expect(find.byType(SnackBar), findsNothing);

    current.unstageResult.complete(true);
    await tester.pump();
    expect(_enabled(tester, 'Stage'), isTrue);
  });

  testWidgets(
    'Commit trims input and rejects whitespace without using stale errors',
    (tester) async {
      final ctrl = _GitController()..error = 'Previous unrelated failure';
      addTearDown(ctrl.dispose);
      await _pumpGit(tester, ctrl);
      await tester.enterText(_message, '  \n ');
      await tester.pump();
      expect(tester.widget<FilledButton>(_commit).onPressed, isNull);
      expect(ctrl.commitMessages, isEmpty);

      await tester.enterText(_message, '  Trimmed message  ');
      await tester.pump();
      await tester.tap(_commit);
      expect(ctrl.commitMessages, ['Trimmed message']);
      ctrl.commitResults.single.complete(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Commit failed'), findsOneWidget);
      expect(find.textContaining('Previous unrelated failure'), findsNothing);
      expect(
        tester.widget<TextField>(_message).controller!.text,
        '  Trimmed message  ',
      );
    },
  );

  for (final (label, stage) in [('Stage', true), ('Unstage', false)]) {
    testWidgets('$label is disabled offline and rejects stale error text', (
      tester,
    ) async {
      final ctrl = _GitController()
        ..running = false
        ..error = 'Previous unrelated failure';
      addTearDown(ctrl.dispose);
      await _pumpGit(tester, ctrl);
      expect(_enabled(tester, label), isFalse);

      ctrl.running = true;
      ctrl.notifyListeners();
      await tester.pump();
      await tester.tap(_action(label));
      (stage ? ctrl.stageResult : ctrl.unstageResult).complete(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('$label failed'), findsOneWidget);
      expect(find.textContaining('Previous unrelated failure'), findsNothing);
    });
  }

  testWidgets('Stage displays a new failure reported by the controller', (
    tester,
  ) async {
    final ctrl = _GitController()..error = 'Previous unrelated failure';
    addTearDown(ctrl.dispose);
    await _pumpGit(tester, ctrl);

    await tester.tap(_action('Stage'));
    ctrl.error = 'Could not update the index';
    ctrl.stageResult.complete(false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.text('Stage failed: Could not update the index'),
      findsOneWidget,
    );
    expect(find.textContaining('Previous unrelated failure'), findsNothing);
  });
}
