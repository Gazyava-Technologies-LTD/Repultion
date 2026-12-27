import '../../l10n/strings.dart';
import '../../core/agy_controller.dart';

/// Returns null on success, otherwise a message for the current Git action.
/// The caller checks that the original workspace is still visible.
Future<String?> runGitActionForFeedback(
  AgyController controller,
  String label,
  Future<bool> Function() run,
) async {
  final previous = controller.lastError;
  try {
    final pending = run();
    // Commit clears the error before its RPC; stage and unstage can replace it.
    final cleared = controller.lastError == null;
    if (await pending) return null;
    final error = controller.lastError;
    if (error != null &&
        error.trim().isNotEmpty &&
        (cleared || !identical(error, previous))) {
      return translate(controller.settings.uiLanguage, '{0} failed: {1}', [label, error]);
    }
    return translate(controller.settings.uiLanguage, '{0} failed', [label]);
  } catch (error) {
    return translate(controller.settings.uiLanguage, '{0} failed: {1}', [label, error]);
  }
}
