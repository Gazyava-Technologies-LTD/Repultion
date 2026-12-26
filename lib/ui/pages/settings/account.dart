import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'controls.dart';

class AccountSettings extends StatelessWidget {
  const AccountSettings(this.ctrl, this.authCodeCtrl, {super.key});

  final AgyController ctrl;
  final TextEditingController authCodeCtrl;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ctrl.settingsChanges, ctrl.serverChanges]),
    builder: (context, _) => buildContent(context),
  );

  Widget buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return pageShell(
      context,
      page: SettingsPageId.account,
      title: 'Account & Authentication',
      subtitle: 'Switch locally between saved Google / Pro accounts in 1 click.',
      children: [
        SettingsGroup(
          children: [
            _buildAuthStatus(context),
            if (ctrl.loginInProgress && ctrl.loginUrl != null)
              _buildManualLogin(context),
            for (final acct in ctrl.sortedAccounts)
              _savedAccountTile(context, ctrl, acct),
            SettingsTile(
              onTap: () => ctrl.addAccount(),
              child: Row(
                children: [
                  Icon(
                    Icons.person_add_outlined,
                    size: 19,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Add another account (Google / Pro)',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ],
        ),
        if (ctrl.abandonedProfiles.isNotEmpty) ...[
          const SizedBox(height: 16),
          SettingsGroup(
            children: [
              for (final acct in ctrl.abandonedProfiles)
                _abandonedProfileTile(context, ctrl, acct),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildAuthStatus(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final auth = ctrl.authStatus;
    return SettingsTile(
      child: settingsActionRow(
        label: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Flexible(
                  child: Text(
                    auth.hasValidAuth
                        ? (auth.userEmail.isNotEmpty
                            ? auth.userEmail
                            : 'Signed in')
                        : 'Not signed in',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (auth.planBadge.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      auth.planBadge,
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onPrimaryContainer,
                          ),
                    ),
                  ),
                ],
              ],
            ),
            if (auth.planName.isNotEmpty || auth.projectId.isNotEmpty)
              Text(
                [auth.planName, auth.projectId]
                    .where((s) => s.isNotEmpty)
                    .join(' • '),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
              ),
            if (auth.failureSummary != null)
              Text(
                auth.failureSummary!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
              ),
          ],
        ),
        action: Wrap(
          spacing: 4,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (auth.hasValidAuth) ...[
              IconButton(
                tooltip: 'Refresh plan & quota',
                onPressed: ctrl.serverStatus.isRunning
                    ? () {
                        ctrl.refreshAuthAndProfile();
                        ctrl.refreshModels();
                      }
                    : null,
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
              FilledButton.tonal(
                onPressed: ctrl.serverStatus.isRunning && !ctrl.isLoggingOut
                    ? ctrl.logout
                    : null,
                child: Text(ctrl.isLoggingOut ? 'Signing out…' : 'Sign out'),
              ),
            ] else
              FilledButton(
                onPressed: ctrl.serverStatus.isRunning && !ctrl.loginInProgress
                    ? ctrl.startLogin
                    : null,
                child: Text(ctrl.loginInProgress ? 'Signing in…' : 'Sign in'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildManualLogin(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SettingsTile(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          settingsActionRow(
            label: Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Waiting for Google OAuth sign-in…',
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ),
              ],
            ),
            action: Wrap(
              spacing: 4,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: ctrl.reopenLoginUrl,
                  child: const Text('Open browser'),
                ),
                TextButton(
                  onPressed: ctrl.cancelLogin,
                  child: const Text('Cancel'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          settingsActionRow(
            gap: 8,
            label: TextField(
              controller: authCodeCtrl,
              enabled: !ctrl.isSubmittingAuthCode,
              onSubmitted: ctrl.isSubmittingAuthCode
                  ? null
                  : ctrl.submitAuthCode,
              textAlignVertical: TextAlignVertical.center,
              style: Theme.of(context).textTheme.bodyMedium,
              decoration: agyFieldDecoration(context, hintText: 'Paste OAuth code…'),
            ),
            action: FilledButton.tonal(
              onPressed: ctrl.isSubmittingAuthCode
                  ? null
                  : () => ctrl.submitAuthCode(authCodeCtrl.text),
              child: Text(ctrl.isSubmittingAuthCode ? 'Submitting…' : 'Submit'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _savedAccountTile(
    BuildContext context,
    AgyController ctrl,
    AccountProfile acct,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final active = acct.id == ctrl.activeAccount.id;
    final badge = acct.planBadge;

    return SettingsTile(
      color: active
          ? scheme.secondaryContainer.withValues(alpha: 0.55)
          : Colors.transparent,
      onTap: active ? null : () => ctrl.switchAccount(acct.id),
      child: Row(
        children: [
          CircleAvatar(
            radius: 15,
            backgroundColor: active
                ? scheme.primaryContainer
                : scheme.surfaceContainerHighest,
            child: Text(
              acct.displayTitle.characters.firstOrNull?.toUpperCase() ?? 'A',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: active
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        acct.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                            ),
                      ),
                    ),
                    if (badge.isNotEmpty) ...[
                      const SizedBox(width: 7),
                      Flexible(
                        child: Tooltip(
                          message: badge,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: acct.isPro
                                  ? scheme.primaryContainer
                                  : scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              badge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: acct.isPro
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurfaceVariant,
                                  ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                Text(
                  acct.planName.isNotEmpty ? acct.planName : acct.appDataDir,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
          ),
          if (active)
            Text(
              'Active',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
            )
          else ...[
            TextButton(
              onPressed: () => ctrl.switchAccount(acct.id),
              child: const Text('Switch'),
            ),
            if (acct.id != 'default')
              IconButton(
                tooltip: 'Remove profile',
                visualDensity: VisualDensity.compact,
                onPressed: () => showDestructiveActionDialog(
                  context: context,
                  title: 'Remove profile?',
                  target: acct.displayTitle,
                  actionLabel: 'Remove',
                  onConfirm: () async {
                    if (!context.mounted ||
                        ctrl.activeAccount.id == acct.id ||
                        !ctrl.accounts.any((a) => a.id == acct.id)) {
                      return false;
                    }
                    await ctrl.removeAccount(acct.id);
                    return !ctrl.settings.accounts.any((a) => a.id == acct.id);
                  },
                ),
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _abandonedProfileTile(
    BuildContext context,
    AgyController ctrl,
    AccountProfile acct,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final detail = acct.email.trim().isNotEmpty
        ? 'Duplicate of ${acct.email.trim()}'
        : 'Unfinished sign-in • ${acct.id}';
    return SettingsTile(
      child: Row(
        children: [
          CircleAvatar(
            radius: 15,
            backgroundColor: scheme.surfaceContainerHighest,
            child: Icon(
              Icons.person_off_outlined,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  acct.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                ),
                Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Remove profile',
            visualDensity: VisualDensity.compact,
            onPressed: () => showDestructiveActionDialog(
              context: context,
              title: 'Remove profile?',
              target: '${acct.displayTitle} ($detail)',
              actionLabel: 'Remove',
              onConfirm: () async {
                if (!context.mounted ||
                    ctrl.activeAccount.id == acct.id ||
                    !ctrl.abandonedProfiles.any((a) => a.id == acct.id)) {
                  return false;
                }
                await ctrl.removeAccount(acct.id);
                return !ctrl.settings.accounts.any((a) => a.id == acct.id);
              },
            ),
            icon: Icon(
              Icons.delete_outline_rounded,
              size: 17,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
