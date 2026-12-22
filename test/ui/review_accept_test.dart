import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _fileUri = 'file:///workspace/review.txt';
const _original = 'top\nunchanged\nbottom\n';
const _lowerEdit = 'top\nunchanged\nnew bottom\n';
const _twoEdits = 'new top\nunchanged\nnew bottom\n';

class _ReviewController extends HermeticTestController {
  _ReviewController() : super(backend: FakeNativeBackend());

  @override
  String activeCascadeId = 'conversation-a';

  @override
  List<FileDiffItem> activeDiffs = [];

  void showEdit(String modified) {
    activeDiffs = [
      FileDiffItem(
        uri: _fileUri,
        originalContent: _original,
        modifiedContent: modified,
      ),
    ];
  }
}

Future<void> _pumpReview(WidgetTester tester, _ReviewController controller) =>
    tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: InspectorPanel(
            controller: controller,
            activeTab: InspectorTab.diffs,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      ),
    );

void main() {
  testWidgets('a changed diff clears the accepted hunk index', (tester) async {
    final controller = _ReviewController()..showEdit(_lowerEdit);
    addTearDown(controller.dispose);
    await _pumpReview(tester, controller);

    await tester.tap(find.text('Accept'));
    await tester.pump();
    expect(find.text('Accepted'), findsOneWidget);

    controller.showEdit(_lowerEdit);
    await _pumpReview(tester, controller);
    expect(find.text('Accepted'), findsOneWidget);

    controller.showEdit(_twoEdits);
    await _pumpReview(tester, controller);
    expect(find.text('Accepted'), findsNothing);
    expect(find.text('Accept'), findsNWidgets(2));
  });

  testWidgets('file acceptance only applies to the current diff and chat', (
    tester,
  ) async {
    final controller = _ReviewController()..showEdit(_lowerEdit);
    addTearDown(controller.dispose);
    await _pumpReview(tester, controller);

    final acceptFile = find.byTooltip('Accept file');
    final acceptedFile = find.byTooltip('Accepted (click to unmark)');
    await tester.tap(acceptFile);
    await tester.pump();
    expect(acceptedFile, findsOneWidget);

    controller.showEdit(_twoEdits);
    await _pumpReview(tester, controller);
    expect(acceptedFile, findsNothing);
    expect(find.text('Accept'), findsNWidgets(2));

    await tester.tap(acceptFile);
    await tester.pump();
    expect(acceptedFile, findsOneWidget);

    controller.activeCascadeId = 'conversation-b';
    await _pumpReview(tester, controller);
    expect(acceptedFile, findsNothing);
    expect(acceptFile, findsOneWidget);
  });
}
