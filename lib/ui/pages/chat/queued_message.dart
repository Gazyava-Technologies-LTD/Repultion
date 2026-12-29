import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import 'message_actions.dart';

Widget buildQueuedMessage(
  BuildContext context,
  AgyController ctrl,
  QueuedChatMessage message,
) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final error = message.error;
  final titleColor = error == null ? scheme.onSurface : scheme.onErrorContainer;
  final detailColor = error == null
      ? scheme.onSurfaceVariant
      : scheme.onErrorContainer;
  final status = error != null
      ? context.tr('Send failed')
      : message.sending
      ? context.tr('Sending…')
      : context.tr('Queued');
  final label = [
    if (message.text.isNotEmpty) message.text,
    if (message.attachments.isNotEmpty)
      context.tr('{0} attachment(s)', [message.attachments.length]),
  ].join(' · ');
  return Padding(
    key: ObjectKey(message),
    padding: const EdgeInsets.only(bottom: 4),
    child: Material(
      color: error == null ? scheme.surfaceContainer : scheme.errorContainer,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            children: [
              Icon(
                error != null
                    ? Symbols.error_rounded
                    : Symbols.schedule_send_rounded,
                size: 14,
                color: error != null ? scheme.onErrorContainer : scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: error ?? status,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        status,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: titleColor,
                        ),
                      ),
                      if (label.isNotEmpty)
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: detailColor,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (error != null || !message.sending)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * 0.6,
                  ),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    children: [
                      if (error != null)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          color: detailColor,
                          tooltip: context.tr('Retry sending'),
                          icon: const Icon(Symbols.refresh_rounded, size: 16),
                          onPressed: () => ctrl.retryQueuedMessage(message),
                        ),
                      if (!message.sending && !message.editing) ...[
                        if (error == null)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            color: scheme.primary,
                            tooltip: context.tr('Send now'),
                            icon: const Icon(Symbols.send_rounded, size: 16),
                            onPressed: () => ctrl.sendQueuedMessageNow(message),
                          ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          color: detailColor,
                          tooltip: context.tr('Edit queued message'),
                          icon: const Icon(Symbols.edit_rounded, size: 16),
                          onPressed: () =>
                              editQueuedMessageDialog(context, ctrl, message),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          color: detailColor,
                          tooltip: context.tr('Cancel queued message'),
                          icon: const Icon(Symbols.close_rounded, size: 16),
                          onPressed: () => ctrl.dismissQueuedMessage(message),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
