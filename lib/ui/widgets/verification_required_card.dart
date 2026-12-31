import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/verification.dart';
import '../../core/services/desktop.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';

/// Account verification prompt card matching Antigravity 2.0 (`vYd` /
/// `input-box-notification-card`): displays "Verification required", an
/// optional "Learn more" link, and the primary "Complete verification" action
/// that opens the validated Google account URL in the system browser.
class VerificationRequiredCard extends StatelessWidget {
  const VerificationRequiredCard({
    super.key,
    required this.info,
    this.onDismiss,
    this.detailsExpanded = false,
    this.onToggleDetails,
  });

  final AccountVerificationInfo info;
  final VoidCallback? onDismiss;
  final bool detailsExpanded;
  final VoidCallback? onToggleDetails;

  Future<void> _openExternal(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return;
    await launchSafeExternalUri(uri);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final learnMoreUrl = info.learnMoreUrl;

    return Material(
      color: scheme.errorContainer.withValues(alpha: 0.42),
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        side: BorderSide(color: scheme.error.withValues(alpha: 0.35)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(
                  Symbols.verified_user_rounded,
                  size: 18,
                  color: scheme.error,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr('Verification required'),
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (onDismiss != null)
                  IconButton(
                    key: const ValueKey('btn_dismiss_verification'),
                    tooltip: context.tr('Dismiss'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 16,
                    padding: const EdgeInsets.all(4),
                    constraints: const BoxConstraints(),
                    onPressed: onDismiss,
                    icon: Icon(
                      Symbols.close_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 4,
              children: [
                Text(
                  context.tr(
                    'Please verify your account to continue using Antigravity.',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                if (learnMoreUrl != null && learnMoreUrl.isNotEmpty)
                  InkWell(
                    key: const ValueKey('btn_verification_learn_more'),
                    borderRadius: BorderRadius.circular(4),
                    onTap: () => unawaited(_openExternal(learnMoreUrl)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 2,
                        vertical: 1,
                      ),
                      child: Text(
                        context.tr('Learn more'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.primary,
                          decoration: TextDecoration.underline,
                          decorationColor: scheme.primary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                if (onToggleDetails != null)
                  TextButton(
                    onPressed: onToggleDetails,
                    child: Text(
                      detailsExpanded
                          ? context.tr('Hide details')
                          : context.tr('Details'),
                    ),
                  ),
                FilledButton.icon(
                  key: const ValueKey('btn_complete_verification'),
                  onPressed: () => unawaited(_openExternal(info.validationUrl)),
                  icon: const Icon(Symbols.open_in_new_rounded, size: 16),
                  label: Text(context.tr('Complete verification')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
