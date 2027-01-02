import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../l10n/strings.dart';
import '../../../core/agy_controller.dart';
import '../../../core/chat/interaction_decision.dart';
import '../../../core/models.dart';
import '../../theme.dart' show agyFieldDecoration;
import '../../widgets/dialog_lifecycle.dart';

enum _RevertChoice { conversationOnly, conversationAndFiles }

Future<void> editPastUserMessage(
  BuildContext context,
  AgyController ctrl,
  ChatStep step,
  bool Function() isMounted,
) async {
  final conversation = ctrl.activeCascadeId;
  var text = step.displayUserText;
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
        title: Text(dCtx.tr('Edit & Resend Message')),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                dCtx.tr('Resending replaces this message and removes all later turns in the conversation.'),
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
                  hintText: dCtx.tr('Edit your message…'),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(dCtx, text.trim()),
            child: Text(dCtx.tr('Resend')),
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
        title: Text(dCtx.tr('Edit Queued Message')),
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
              hintText: dCtx.tr('Edit queued message…'),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(dCtx, text.trim()),
            child: Text(dCtx.tr('Save')),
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
  final previewFuture = ctrl.getRevertPreview(stepIndex);
  final choice = await showDialog<_RevertChoice>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (ctx) => AlertDialog(
      title: Text(ctx.tr('Revert conversation?')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              ctx.tr(
                'This reverts the conversation back to this message and also reverts file changes made after this step. Choose "Conversation only" to keep file changes.',
              ),
            ),
            FutureBuilder<List<RevertFilePreview>>(
              future: previewFuture,
              builder: (context, snapshot) {
                final files = snapshot.data;
                if (files == null || files.isEmpty) {
                  return const SizedBox.shrink();
                }
                final scheme = Theme.of(context).colorScheme;
                final textTheme = Theme.of(context).textTheme;
                return Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        context.tr('Files affected ({0})', [files.length]),
                        style: textTheme.labelMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 140),
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (final f in files)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 2,
                                  ),
                                  child: Text(
                                    f.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => popRouteOnce(ctx),
          child: Text(ctx.tr('Cancel')),
        ),
        TextButton(
          onPressed: () => popRouteOnce(ctx, _RevertChoice.conversationOnly),
          child: Text(ctx.tr('Conversation only')),
        ),
        FilledButton(
          onPressed: () => popRouteOnce(ctx, _RevertChoice.conversationAndFiles),
          child: Text(ctx.tr('Revert')),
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
