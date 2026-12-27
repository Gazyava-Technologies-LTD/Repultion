import '../../l10n/strings.dart';
import '../design/design.dart';

import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import 'dialog_lifecycle.dart';

Future<void> confirmConversationDeletion(
  BuildContext context,
  AgyController controller,
  String cascadeId,
  String title, {
  bool Function()? isSourceCurrent,
}) async {
  final isCurrentContext = controller.captureConversationContext();
  final scheme = Theme.of(context).colorScheme;
  final confirmed = await showDialog<bool>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : AnimationStyle(
            duration: ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            reverseCurve: ExpressiveMotion.emphasizedAccelerate.flipped,
          ),
    builder: (context) => AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.all(16),
      shape: ExpressiveShape.border(ExpressiveShape.medium),
      titlePadding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
      contentPadding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
      actionsPadding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      title: Text(context.tr('Delete conversation?')),
      content: Text(title),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => popRouteOnce(context, false),
          child: Text(context.tr('Cancel')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: scheme.error,
            foregroundColor: scheme.onError,
          ),
          onPressed: () => popRouteOnce(context, true),
          child: Text(context.tr('Delete')),
        ),
      ],
    ),
  );
  if (confirmed == true &&
      context.mounted &&
      isCurrentContext() &&
      (isSourceCurrent?.call() ?? true)) {
    await controller.deleteConversation(cascadeId);
  }
}
