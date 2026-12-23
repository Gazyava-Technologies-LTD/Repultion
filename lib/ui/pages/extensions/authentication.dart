import 'dart:async';

import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import 'badges.dart';

Widget buildAuthSection(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
  List<PluginAuthProviderInfo> providers, {
  required bool loadingAuth,
  required void Function(PluginItem, PluginAuthProviderInfo, {bool addAccount})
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
            ? 'This plugin requires authentication.'
            : 'No auth providers reported.',
        style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
    );
  }

  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final provider in providers)
        ExpressiveGroupTile(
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
                        provider.connected && !provider.needsAuth
                            ? 'Connected'
                            : (provider.signInPending
                                  ? 'Pending'
                                  : 'Not connected'),
                        background: provider.connected && !provider.needsAuth
                            ? scheme.primaryContainer
                            : scheme.errorContainer,
                        foreground: provider.connected && !provider.needsAuth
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
                        onPressed: () {
                          if (provider.isApiKeyOrSecret) {
                            promptSecretSignIn(
                              plugin,
                              provider,
                              addAccount: provider.connected,
                            );
                          } else {
                            unawaited(
                              ctrl.startPluginAuthSignIn(
                                plugin: plugin.pluginKey.encode(),
                                provider: provider.provider,
                                addAccount: provider.connected,
                              ),
                            );
                          }
                        },
                        icon: Icon(
                          provider.connected
                              ? Icons.person_add_alt_1_rounded
                              : Icons.login_rounded,
                          size: 15,
                        ),
                        label: Text(
                          provider.connected ? 'Add account' : 'Sign in',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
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
                  Padding(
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
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    acc.displayLabel,
                                    style: textTheme.bodySmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (acc.isDefault)
                                    BadgeChip(
                                      'Default',
                                      background: scheme.secondaryContainer,
                                      foreground: scheme.onSecondaryContainer,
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
                            ],
                          ),
                          Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              TextButton(
                                onPressed: () => promptEditAccountLabel(
                                  plugin,
                                  provider,
                                  acc,
                                ),
                                child: const Text('Label'),
                              ),
                              if (!acc.isDefault && !acc.cannotBeDefault)
                                TextButton(
                                  onPressed: () => unawaited(
                                    ctrl.setDefaultPluginAuthAccount(
                                      plugin: plugin.pluginKey.encode(),
                                      provider: provider.provider,
                                      accountId: acc.accountId,
                                    ),
                                  ),
                                  child: const Text('Set default'),
                                ),
                              TextButton(
                                onPressed: () => unawaited(
                                  ctrl.signOutPluginAuthProvider(
                                    plugin: plugin.pluginKey.encode(),
                                    provider: provider.provider,
                                    accountId: acc.accountId,
                                  ),
                                ),
                                child: Text(
                                  'Sign out',
                                  style: TextStyle(color: scheme.error),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
    ],
  );
}
