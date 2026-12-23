import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/chat/interaction_decision.dart';
import '../../../core/models.dart';
import '../../theme.dart' show agyFieldDecoration;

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
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (dCtx) => AlertDialog(
      title: const Text('Edit & Resend Message'),
      content: SizedBox(
        width: 460,
        child: TextFormField(
          initialValue: text,
          onChanged: (value) => text = value,
          autofocus: true,
          minLines: 2,
          maxLines: 8,
          decoration: agyFieldDecoration(dCtx, hintText: 'Edit your message…'),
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
    ),
  );
  if (!isMounted() ||
      ctrl.activeCascadeId != conversation ||
      updated == null ||
      (updated.isEmpty && step.mediaBase64.isEmpty)) {
    return;
  }
  final reverted = await ctrl.revertToStep(step.index, conversationOnly: true);
  if (reverted && isMounted() && ctrl.activeCascadeId == conversation) {
    await ctrl.sendMessage(updated, attachments: step.mediaBase64);
  }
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
  final confirmed = await showDialog<bool>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (ctx) => AlertDialog(
      title: const Text('Revert conversation?'),
      content: const Text(
        'This reverts the conversation back to this message.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Revert'),
        ),
      ],
    ),
  );
  if (confirmed == true &&
      isMounted() &&
      ctrl.activeCascadeId == conversation) {
    await ctrl.revertToStep(stepIndex);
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
