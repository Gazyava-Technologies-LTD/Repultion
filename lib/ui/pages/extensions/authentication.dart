import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'badges.dart';

Future<void> _confirmSignOutAccount(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
  PluginAuthProviderInfo provider,
  PluginAuthAccountInfo account,
) async {
  var submitted = false;
  final confirmed = await showManagedDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text(ctx.tr('Sign out account?')),
        content: Text(
          ctx.tr('Sign out "{0}" from {1}?', [account.displayLabel, provider.provider]),
        ),
        actions: [
          TextButton(
            onPressed: submitted ? null : () => popRouteOnce(ctx, false),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: submitted
                ? null
                : () {
                    setState(() => submitted = true);
                    popRouteOnce(ctx, true);
                  },
            child: Text(ctx.tr('Sign out')),
          ),
        ],
      ),
    ),
  );
  if (confirmed != true || !context.mounted) return;
  await ctrl.signOutPluginAuthProvider(
    plugin: plugin.pluginKey.encode(),
    provider: provider.provider,
    accountId: account.accountId,
  );
}

Widget buildAuthSection(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
  List<PluginAuthProviderInfo> providers, {
  required bool loadingAuth,
  required void Function(
    PluginItem,
    PluginAuthProviderInfo, {
    String? accountId,
    bool addAccount,
  })
  promptSecretSignIn,
  required void Function(
    PluginItem,
    PluginAuthProviderInfo,
    PluginAuthAccountInfo,
  )
  promptEditAccountLabel,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  if (loadingAuth && providers.isEmpty) {
    return ExpressiveCard(
      corner: 10,
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.all(12),
      child: const LinearProgressIndicator(),
    );
  }
  if (providers.isEmpty) {
    return ExpressiveCard(
      corner: 10,
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.all(12),
      child: Text(
        plugin.needsAuth
            ? context.tr('This plugin requires authentication.')
            : context.tr('No auth providers reported.'),
        style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
    );
  }

  final pluginKey = plugin.pluginKey.encode();
  final isRunning = ctrl.serverStatus.isRunning;

  void startAuth(
    PluginAuthProviderInfo provider, {
    String? accountId,
    bool addAccount = false,
  }) {
    final normalizedAccountId = accountId != null && accountId.isNotEmpty
        ? accountId
        : null;
    if (provider.isApiKeyOrSecret) {
      promptSecretSignIn(
        plugin,
        provider,
        accountId: normalizedAccountId,
        addAccount: addAccount,
      );
    } else {
      unawaited(
        ctrl.startPluginAuthSignIn(
          plugin: pluginKey,
          provider: provider.provider,
          accountId: normalizedAccountId,
          addAccount: addAccount,
        ),
      );
    }
  }

  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final provider in providers)
        Builder(
          builder: (context) {
            final needsReauth = provider.connected && provider.needsAuth;
            final isHealthy = provider.connected && !provider.needsAuth;
            final signingIn = ctrl.isPluginAuthSigningIn(
              pluginKey,
              provider.provider,
            );
            final reauthAccount =
                provider.accounts.where((a) => a.needsAuth).firstOrNull ??
                (needsReauth
                    ? provider.accounts.where((a) => a.isDefault).firstOrNull ??
                          provider.accounts.firstOrNull
                    : null);
            final badgeLabel = isHealthy
                ? context.tr('Connected')
                : (provider.signInPending
                      ? context.tr('Pending')
                      : (needsReauth ? context.tr('Needs re-auth') : context.tr('Not connected')));
            return ExpressiveGroupTile(
              color: scheme.surfaceContainerLow,
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            provider.provider,
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          BadgeChip(
                            badgeLabel,
                            background: isHealthy
                                ? scheme.primaryContainer
                                : scheme.errorContainer,
                            foreground: isHealthy
                                ? scheme.onPrimaryContainer
                                : scheme.onErrorContainer,
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: !isRunning || signingIn
                                ? null
                                : () => startAuth(
                                    provider,
                                    accountId: needsReauth
                                        ? reauthAccount?.accountId
                                        : null,
                                    addAccount: isHealthy,
                                  ),
                            icon: Icon(
                              isHealthy
                                  ? Icons.person_add_alt_1_rounded
                                  : (needsReauth
                                        ? Icons.refresh_rounded
                                        : Icons.login_rounded),
                              size: 15,
                            ),
                            label: Text(
                              isHealthy
                                  ? context.tr('Add account')
                                  : (needsReauth
                                        ? context.tr('Re-authenticate')
                                        : context.tr('Sign in')),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (provider.needsAuth &&
                      provider.needsAuthReason.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      provider.needsAuthReason,
                      style: textTheme.bodySmall?.copyWith(color: scheme.error),
                    ),
                  ],
                  if (provider.lastSignInError.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      provider.lastSignInError,
                      style: textTheme.bodySmall?.copyWith(color: scheme.error),
                    ),
                  ],
                  if (provider.accounts.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    for (final acc in provider.accounts)
                      Builder(
                        builder: (context) {
                          final accountBusy = ctrl.isPluginAuthAccountBusy(
                            pluginKey,
                            provider.provider,
                            acc.accountId,
                          );
                          return Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainer,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                alignment: WrapAlignment.spaceBetween,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          Text(
                                            acc.displayLabel,
                                            style: textTheme.bodySmall
                                                ?.copyWith(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                          ),
                                          if (acc.isDefault)
                                            BadgeChip(
                                              context.tr('Default'),
                                              background:
                                                  scheme.secondaryContainer,
                                              foreground:
                                                  scheme.onSecondaryContainer,
                                            ),
                                          if (acc.needsAuth)
                                            BadgeChip(
                                              context.tr('Needs re-auth'),
                                              background: scheme.errorContainer,
                                              foreground:
                                                  scheme.onErrorContainer,
                                            ),
                                        ],
                                      ),
                                      if (acc.identity.isNotEmpty &&
                                          acc.identity != acc.displayLabel)
                                        Text(
                                          acc.identity,
                                          style: textTheme.labelSmall?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      if (acc.needsAuth &&
                                          acc.needsAuthReason.isNotEmpty)
                                        Text(
                                          acc.needsAuthReason,
                                          style: textTheme.labelSmall?.copyWith(
                                            color: scheme.error,
                                          ),
                                        ),
                                    ],
                                  ),
                                  Wrap(
                                    spacing: 4,
                                    runSpacing: 4,
                                    children: [
                                      if (acc.needsAuth)
                                        TextButton(
                                          onPressed: !isRunning || signingIn
                                              ? null
                                              : () => startAuth(
                                                  provider,
                                                  accountId: acc.accountId,
                                                  addAccount: false,
                                                ),
                                          child: Text(context.tr('Re-authenticate')),
                                        ),
                                      TextButton(
                                        onPressed: !isRunning || accountBusy
                                            ? null
                                            : () => promptEditAccountLabel(
                                                plugin,
                                                provider,
                                                acc,
                                              ),
                                        child: Text(context.tr('Label')),
                                      ),
                                      if (!acc.isDefault &&
                                          !acc.cannotBeDefault)
                                        TextButton(
                                          onPressed: !isRunning || accountBusy
                                              ? null
                                              : () => unawaited(
                                                  ctrl.setDefaultPluginAuthAccount(
                                                    plugin: pluginKey,
                                                    provider: provider.provider,
                                                    accountId: acc.accountId,
                                                  ),
                                                ),
                                          child: Text(context.tr('Set default')),
                                        ),
                                      TextButton(
                                        onPressed: !isRunning || accountBusy
                                            ? null
                                            : () => unawaited(
                                                _confirmSignOutAccount(
                                                  context,
                                                  ctrl,
                                                  plugin,
                                                  provider,
                                                  acc,
                                                ),
                                              ),
                                        child: Text(
                                          context.tr('Sign out'),
                                          style: TextStyle(color: scheme.error),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ],
              ),
            );
          },
        ),
    ],
  );
}
