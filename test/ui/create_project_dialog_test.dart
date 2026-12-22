import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/create_project_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _CreateProjectController extends HermeticTestController {
  _CreateProjectController({this.failCreate = false})
      : super(backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'));

  final bool failCreate;
  final List<Map<String, dynamic>> createCalls = [];
  final List<Map<String, dynamic>> persistedProjects = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'CreateProject':
        createCalls.add(body);
        final proj = body['project'] as Map<String, dynamic>?;
        final id = proj?['id']?.toString() ?? '';
        if (id.isEmpty) {
          throw StateError('CreateProject: missing project id');
        }
        if (failCreate) {
          throw StateError('CreateProject failed on backend');
        }
        persistedProjects.add(Map<String, dynamic>.from(proj!));
        // Real language_server returns an empty CreateProjectResponse.
        return const {};
      case 'ListProjects':
        return {
          'projectIds': persistedProjects
              .where((p) {
                final wantRemote = body['backend'] == 'BACKEND_TYPE_REMOTE_AICODE';
                final isRemote = p['backendType'] == 'BACKEND_TYPE_REMOTE_AICODE';
                return wantRemote == isRemote;
              })
              .map((p) => p['id'])
              .toList(),
        };
      case 'ReadProjects':
        final ids = (body['ids'] as List<dynamic>? ?? const []).map((e) => '$e').toSet();
        return {
          'projects': persistedProjects
              .where((p) => ids.isEmpty || ids.contains(p['id']))
              .toList(),
        };
      default:
        return const {};
    }
  }
}

void main() {
  test('createProject sends UUID project.id and succeeds with empty CreateProjectResponse', () async {
    final ctrl = _CreateProjectController();
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final result = await ctrl.createProject(
      folderPathsOrUris: ['file:///d:/Projects/Alpha', 'file:///d:/Projects/Beta'],
      name: 'Workspace AB',
    );

    expect(result.ok, isTrue);
    expect(result.error, isNull);
    expect(result.project, isNotNull);
    expect(ctrl.createCalls, hasLength(1));

    final sentProject = ctrl.createCalls.single['project'] as Map<String, dynamic>;
    final sentId = sentProject['id'] as String? ?? '';
    expect(
      sentId,
      matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')),
    );
    expect(sentProject['name'], 'Workspace AB');
    final resources = (sentProject['projectResources'] as Map<String, dynamic>)['resources']
        as List<dynamic>;
    expect(resources, hasLength(2));

    expect(result.project!.id, sentId);
    expect(ctrl.draftProject?.id, sentId);
    expect(ctrl.visibleProjects.any((p) => p.id == sentId), isTrue);
  });

  test('createProject surfaces backend error instead of swallowing it', () async {
    final ctrl = _CreateProjectController(failCreate: true);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final result = await ctrl.createProject(
      folderPathsOrUris: ['file:///d:/Projects/Broken'],
    );

    expect(result.ok, isFalse);
    expect(result.project, isNull);
    expect(result.error, contains('CreateProject failed on backend'));
    expect(ctrl.lastError, contains('CreateProject failed on backend'));
  });

  testWidgets('Create Project dialog supports adding folder and creating project', (tester) async {
    final ctrl = _CreateProjectController();
    await ctrl.initialize();
    try {
      CreateProjectDialogOutcome? outcome;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async {
                    outcome = await showCreateProjectDialog(
                      context: context,
                      controller: ctrl,
                      pickFolder: () async => 'file:///d:/Projects/SampleApp',
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('Create Project'), findsOneWidget);
      expect(find.text('This Computer'), findsOneWidget);
      expect(find.text('Remote'), findsOneWidget);
      expect(find.text('Select Folder(s)'), findsOneWidget);
      expect(find.text('Add Folder'), findsOneWidget);
      expect(find.text('Skip'), findsOneWidget);

      await tester.tap(find.text('Add Folder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('SampleApp'), findsWidgets);
      expect(find.widgetWithText(FilledButton, 'Create Project'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, 'Create Project'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(outcome, isNotNull);
      expect(outcome!.skipped, isFalse);
      expect(outcome!.project, isNotNull);
      expect(outcome!.project!.name, 'SampleApp');
      expect(ctrl.draftProject?.id, outcome!.project!.id);
    } finally {
      ctrl.dispose();
    }
  });

  testWidgets('Create Project dialog Skip returns skipped outcome', (tester) async {
    final ctrl = _CreateProjectController();
    await ctrl.initialize();
    try {
      CreateProjectDialogOutcome? outcome;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async {
                    outcome = await showCreateProjectDialog(
                      context: context,
                      controller: ctrl,
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.text('Skip'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(outcome, isNotNull);
      expect(outcome!.skipped, isTrue);
      expect(outcome!.project, isNull);
    } finally {
      ctrl.dispose();
    }
  });
}
