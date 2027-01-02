import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../l10n/strings.dart';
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
      title: context.tr('Account & Authentication'),
      subtitle: context.tr('Switch locally between saved Google / Pro accounts in 1 click.'),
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
                    Symbols.person_add_rounded,
                    size: 19,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      context.tr('Add another account (Google / Pro)'),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  Icon(
                    Symbols.chevron_right_rounded,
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
        const SizedBox(height: 16),
        _GeminiApiKeySection(ctrl: ctrl),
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
                            : context.tr('Signed in'))
                        : context.tr('Not signed in'),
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
                tooltip: context.tr('Refresh plan & quota'),
                onPressed: ctrl.serverStatus.isRunning
                    ? () {
                        ctrl.refreshAuthAndProfile();
                        ctrl.refreshModels();
                      }
                    : null,
                icon: const Icon(Symbols.refresh_rounded, size: 18),
              ),
              FilledButton.tonal(
                onPressed: ctrl.serverStatus.isRunning && !ctrl.isLoggingOut
                    ? ctrl.logout
                    : null,
                child: Text(ctrl.isLoggingOut ? context.tr('Signing out…') : context.tr('Sign out')),
              ),
            ] else
              FilledButton(
                onPressed: ctrl.serverStatus.isRunning && !ctrl.loginInProgress
                    ? ctrl.startLogin
                    : null,
                child: Text(ctrl.loginInProgress ? context.tr('Signing in…') : context.tr('Sign in')),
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
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    padding: EdgeInsets.zero,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr('Waiting for Google OAuth sign-in…'),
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
                  child: Text(context.tr('Open browser')),
                ),
                TextButton(
                  onPressed: ctrl.cancelLogin,
                  child: Text(context.tr('Cancel')),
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
              decoration: agyFieldDecoration(context, hintText: context.tr('Paste OAuth code…')),
            ),
            action: FilledButton.tonal(
              onPressed: ctrl.isSubmittingAuthCode
                  ? null
                  : () => ctrl.submitAuthCode(authCodeCtrl.text),
              child: Text(ctrl.isSubmittingAuthCode ? context.tr('Submitting…') : context.tr('Submit')),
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
              acct.displayTitleFor(context.uiLanguage).characters.firstOrNull?.toUpperCase() ?? 'A',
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
                        acct.displayTitleFor(context.uiLanguage),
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
                              color: acct.isPro || badge == 'PLUS'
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
                                    color: acct.isPro || badge == 'PLUS'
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
              context.tr('Active'),
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
            )
          else ...[
            TextButton(
              onPressed: () => ctrl.switchAccount(acct.id),
              child: Text(context.tr('Switch')),
            ),
            if (acct.id != 'default')
              IconButton(
                tooltip: context.tr('Remove profile'),
                visualDensity: VisualDensity.compact,
                onPressed: () => showDestructiveActionDialog(
                  context: context,
                  title: context.tr('Remove profile?'),
                  target: acct.displayTitleFor(context.uiLanguage),
                  actionLabel: context.tr('Remove'),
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
                  Symbols.delete_rounded,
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
        ? context.tr('Duplicate of {0}', [acct.email.trim()])
        : context.tr('Unfinished sign-in • {0}', [acct.id]);
    return SettingsTile(
      child: Row(
        children: [
          CircleAvatar(
            radius: 15,
            backgroundColor: scheme.surfaceContainerHighest,
            child: Icon(
              Symbols.person_off_rounded,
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
                  acct.displayTitleFor(context.uiLanguage),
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
            tooltip: context.tr('Remove profile'),
            visualDensity: VisualDensity.compact,
            onPressed: () => showDestructiveActionDialog(
              context: context,
              title: context.tr('Remove profile?'),
              target: '${acct.displayTitleFor(context.uiLanguage)} ($detail)',
              actionLabel: context.tr('Remove'),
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
              Symbols.delete_rounded,
              size: 17,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _GeminiApiKeySection extends StatefulWidget {
  const _GeminiApiKeySection({required this.ctrl});

  final AgyController ctrl;

  @override
  State<_GeminiApiKeySection> createState() => _GeminiApiKeySectionState();
}

class _GeminiApiKeySectionState extends State<_GeminiApiKeySection> {
  bool _requested = false;

  @override
  void initState() {
    super.initState();
    _maybeLoad();
  }

  void _maybeLoad() {
    if (_requested || !widget.ctrl.serverStatus.isRunning) return;
    _requested = true;
    widget.ctrl.refreshGeminiApiKeyStatus();
  }

  Future<void> _showKeyDialog(BuildContext context) async {
    final keyCtrl = TextEditingController();
    final status = widget.ctrl.geminiApiKeyStatus;
    String? errorText;
    try {
      final result = await showDialog<({bool saved, bool cleared})>(
        context: context,
        builder: (dialogCtx) => StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            final scheme = Theme.of(dialogCtx).colorScheme;
            return AlertDialog(
              title: Text(dialogCtx.tr('Gemini API Key (BYOK)')),
              content: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      dialogCtx.tr(
                        'Use your own Gemini API key for model requests.',
                      ),
                      style: Theme.of(dialogCtx).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: keyCtrl,
                      obscureText: true,
                      autofocus: true,
                      decoration: agyFieldDecoration(
                        dialogCtx,
                        hintText: dialogCtx.tr('Enter Gemini API key…'),
                      ),
                    ),
                    if (errorText != null && errorText!.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        errorText!,
                        style: Theme.of(dialogCtx).textTheme.bodySmall
                            ?.copyWith(color: scheme.error),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                if (status?.hasSavedKey == true)
                  TextButton(
                    onPressed: widget.ctrl.geminiApiKeyBusy
                        ? null
                        : () async {
                            final res = await widget.ctrl.setGeminiApiKey('');
                            if (!dialogCtx.mounted) return;
                            if (res.ok) {
                              Navigator.of(
                                dialogCtx,
                              ).pop((saved: false, cleared: true));
                            } else {
                              setDialogState(() => errorText = res.error);
                            }
                          },
                    child: Text(dialogCtx.tr('Clear key')),
                  ),
                TextButton(
                  onPressed: () => Navigator.of(dialogCtx).pop(),
                  child: Text(dialogCtx.tr('Cancel')),
                ),
                FilledButton(
                  onPressed: widget.ctrl.geminiApiKeyBusy
                      ? null
                      : () async {
                          final raw = keyCtrl.text.trim();
                          if (raw.isEmpty) return;
                          final res = await widget.ctrl.setGeminiApiKey(raw);
                          if (!dialogCtx.mounted) return;
                          if (res.ok) {
                            Navigator.of(
                              dialogCtx,
                            ).pop((saved: true, cleared: false));
                          } else {
                            setDialogState(() => errorText = res.error);
                          }
                        },
                  child: Text(dialogCtx.tr('Save key')),
                ),
              ],
            );
          },
        ),
      );
      if (!context.mounted || result == null) return;
      final msg = result.cleared
          ? context.tr('Gemini API key cleared.')
          : context.tr('Gemini API key updated.');
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } finally {
      keyCtrl.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final status = widget.ctrl.geminiApiKeyStatus;
    final running = widget.ctrl.serverStatus.isRunning;
    if (running && !_requested) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeLoad());
    }
    final String subtitle;
    if (status == null) {
      subtitle = context.tr('Use your own Gemini API key for model requests.');
    } else if (!status.supported) {
      subtitle = status.errorMessage.isNotEmpty
          ? status.errorMessage
          : context.tr('Not supported by current server');
    } else if (status.hasSavedKey) {
      final preview = status.maskedPreview;
      subtitle = status.active
          ? '${context.tr('API key active')} • ${context.tr('Saved key ({0})', [preview])}'
          : context.tr('Saved key ({0})', [preview]);
    } else {
      subtitle = context.tr('No Gemini API key configured');
    }

    return SettingsGroup(
      children: [
        SettingsTile(
          child: settingsActionRow(
            label: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.tr('Gemini API Key (BYOK)'),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                if (status != null && status.restartMessage.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      status.restartMessage,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.primary,
                      ),
                    ),
                  ),
                if (status != null &&
                    status.supported &&
                    status.errorMessage.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      status.errorMessage,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.error,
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
                IconButton(
                  tooltip: context.tr('Refresh'),
                  onPressed: running && !widget.ctrl.geminiApiKeyBusy
                      ? () => widget.ctrl.refreshGeminiApiKeyStatus()
                      : null,
                  icon: const Icon(Symbols.refresh_rounded, size: 18),
                ),
                FilledButton.tonal(
                  onPressed: running &&
                          !widget.ctrl.geminiApiKeyBusy &&
                          (status == null || status.supported)
                      ? () => _showKeyDialog(context)
                      : null,
                  child: Text(
                    status?.hasSavedKey == true
                        ? context.tr('Update key')
                        : context.tr('Configure key'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
