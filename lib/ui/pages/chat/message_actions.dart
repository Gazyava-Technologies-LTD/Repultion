import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/chat/interaction_decision.dart';
import '../../../core/models.dart';
import '../../theme.dart' show agyFieldDecoration;

enum _RevertChoice { conversationOnly, conversationAndFiles }

Future<void> editPastUserMessage(
  BuildContext context,
  AgyController ctrl,
  ChatStep step,
  bool Function() isMounted,
) async {
  final conversation = ctrl.activeCascadeId;
  var text = step.text;
  final updated = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (dCtx) {
      final scheme = Theme.of(dCtx).colorScheme;
      final textTheme = Theme.of(dCtx).textTheme;
      return AlertDialog(
        title: const Text('Edit & Resend Message'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Resending replaces this message and removes all later turns in the conversation.',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              TextFormField(
                initialValue: text,
                onChanged: (value) => text = value,
                autofocus: true,
                minLines: 2,
                maxLines: 8,
                decoration: agyFieldDecoration(
                  dCtx,
                  hintText: 'Edit your message…',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dCtx).pop(text.trim()),
            child: const Text('Resend'),
          ),
        ],
      );
    },
  );
  if (conversation == null || updated == null) {
    return;
  }
  if (updated.isEmpty && !step.mediaBase64.any((a) => a.hasSendableMedia)) {
    if (step.mediaBase64.isNotEmpty) {
      ctrl.logDiag(
        'WARN',
        'EDIT_RESEND',
        'Dropped ${step.mediaBase64.length} attachment(s) without inlineData or uri',
      );
    }
    return;
  }
  await ctrl.editAndResendMessage(
    cascadeId: conversation,
    stepIndex: step.index,
    text: updated,
    attachments: step.mediaBase64,
  );
}

Future<void> editQueuedMessageDialog(
  BuildContext context,
  AgyController ctrl,
  QueuedChatMessage message,
) async {
  if (!ctrl.beginQueuedMessageEdit(message)) return;
  String? updated;
  var text = message.text;
  try {
    updated = await showDialog<String>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (dCtx) => AlertDialog(
        title: const Text('Edit Queued Message'),
        content: SizedBox(
          width: 420,
          child: TextFormField(
            initialValue: message.text,
            onChanged: (value) => text = value,
            autofocus: true,
            minLines: 2,
            maxLines: 6,
            decoration: agyFieldDecoration(
              dCtx,
              hintText: 'Edit queued message…',
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dCtx).pop(text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  } finally {
    ctrl.finishQueuedMessageEdit(message, updated);
  }
}

Future<void> confirmRevert(
  BuildContext context,
  AgyController ctrl,
  int stepIndex,
  bool Function() isMounted,
) async {
  final conversation = ctrl.activeCascadeId;
  final choice = await showDialog<_RevertChoice>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (ctx) => AlertDialog(
      title: const Text('Revert conversation?'),
      content: const Text(
        'This reverts the conversation back to this message and also reverts file changes made after this step. Choose "Conversation only" to keep file changes.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(_RevertChoice.conversationOnly),
          child: const Text('Conversation only'),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.of(ctx).pop(_RevertChoice.conversationAndFiles),
          child: const Text('Revert'),
        ),
      ],
    ),
  );
  if (choice != null &&
      isMounted() &&
      ctrl.activeCascadeId == conversation) {
    await ctrl.revertToStep(
      stepIndex,
      conversationOnly: choice == _RevertChoice.conversationOnly,
    );
  }
}

void handleInteraction(
  AgyController ctrl,
  ChatStep step, {
  required bool allow,
  String? cascadeId,
}) {
  final payload = interactionDecision(step, allow: allow);
  if (payload == null) return;
  unawaited(
    ctrl.respondToInteraction(
      cascadeId: cascadeId ?? ctrl.activeCascadeId,
      stepIndex: step.index,
      interactionPayload: payload,
    ),
  );
}
