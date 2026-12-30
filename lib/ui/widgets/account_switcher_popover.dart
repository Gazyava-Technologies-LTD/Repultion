import 'dart:async';
import 'dart:math' as math;

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import 'account_quota_rings.dart';
import 'popover_motion.dart';

/// Bottom-of-sidebar account pill with an anchored fast account switcher popover
/// showing subscription tiers and remaining quota by account.
class AccountSwitcherPill extends StatefulWidget {
  const AccountSwitcherPill({
    super.key,
    required this.controller,
    required this.onOpenSettings,
    this.onOpenCluster,
  });

  final AgyController controller;
  final VoidCallback onOpenSettings;
  final VoidCallback? onOpenCluster;

  @override
  State<AccountSwitcherPill> createState() => _AccountSwitcherPillState();
}

class _AccountSwitcherPillState extends State<AccountSwitcherPill> {
  final OverlayPortalController _portalCtrl = OverlayPortalController();

  void _toggle() {
    if (_portalCtrl.isShowing) {
      _portalCtrl.hide();
    } else {
      _portalCtrl.show();
      unawaited(widget.controller.refreshAccountQuotas());
    }
    setState(() {});
  }

  void _close() {
    if (_portalCtrl.isShowing) {
      _portalCtrl.hide();
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final background = scheme.surfaceContainer;
    final status = ctrl.serverStatus;
    final auth = ctrl.authStatus;
    final activeAcct = ctrl.activeAccount;

    final statusDot = switch (status.state) {
      'running' => AgyStatusColors.positive(context),
      'starting' => scheme.primary,
      'error' => scheme.error,
      _ => scheme.outline,
    };

    final displayName = auth.hasValidAuth
        ? (auth.userEmail.isNotEmpty ? auth.userEmail : activeAcct.displayTitleFor(context.uiLanguage))
        : (activeAcct.email.isNotEmpty ? activeAcct.email : context.tr('Not signed in'));
    final needsSignIn = status.isRunning &&
        ctrl.authChecked &&
        !auth.hasValidAuth &&
        !ctrl.loginInProgress;
    final badge = needsSignIn
        ? ''
        : (auth.planBadge.isNotEmpty ? auth.planBadge : activeAcct.planBadge);

    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portalCtrl,
      overlayChildBuilder: (context, layoutInfo) => PopoverFocus(
        onDismiss: _close,
        child: _buildOverlay(context, layoutInfo),
      ),
      child: Material(
        color: background,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _toggle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                Stack(
                  children: [
                    CircleAvatar(
                      radius: 13,
                      backgroundColor: scheme.primaryContainer,
                      child: Text(
                        _initials(displayName),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: scheme.onPrimaryContainer,
                              fontWeight: FontWeight.w700,
                            ),
                      ),
                    ),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Container(
                        width: 9,
                        height: 9,
                        decoration: BoxDecoration(
                          color: statusDot,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: background,
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) => Row(
                          children: [
                            Flexible(
                              child: Text(
                                displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                            if (badge.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              _planPill(
                                context,
                                badge,
                                highlight:
                                    auth.isPro ||
                                    activeAcct.isPro ||
                                    badge == 'PLUS',
                                maxWidth: math.min(84.0, constraints.maxWidth * 0.45),
                              ),
                            ],
                          ],
                        ),
                      ),
                      Text(
                        ctrl.loginInProgress
                            ? context.tr('Waiting for browser sign-in…')
                            : (status.isRunning
                                ? (needsSignIn
                                    ? context.tr('Not signed in · LS :{0}', [status.port])
                                    : 'LS :${status.port}')
                                : (status.isStarting
                                    ? context.tr('Switching profile…')
                                    : 'LS ${context.tr(status.state)}')),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: ctrl.loginInProgress
                                  ? scheme.primary
                                  : (needsSignIn
                                      ? scheme.error
                                      : scheme.onSurfaceVariant),
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Symbols.unfold_more_rounded,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOverlay(
    BuildContext context,
    OverlayChildLayoutInfo layoutInfo,
  ) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _close,
          ),
        ),
        AnchoredPopover(
          layoutInfo: layoutInfo,
          child: PopoverMotion(
            alignment: Alignment.bottomLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: 268,
                maxWidth: 420,
                maxHeight: 420,
              ),
              child: Material(
                color: scheme.surfaceContainerHigh,
                elevation: 6,
                shadowColor: scheme.shadow,
                borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
                clipBehavior: Clip.antiAlias,
                child: ListenableBuilder(
                  listenable: Listenable.merge([
                    ctrl.serverChanges,
                    ctrl.settingsChanges,
                  ]),
                  builder: (context, _) => _buildAccountMenu(context),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAccountMenu(BuildContext context) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final summary = formatAccountTierSummary(ctrl.accounts);
    final email = ctrl.activeAccount.email;
    final heading = Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Text(context.tr('Accounts'), style: textTheme.titleSmall),
          if (summary.isNotEmpty)
            Text(
              summary,
              style: textTheme.labelSmall?.copyWith(color: scheme.primary),
            ),
        ],
      ),
    );
    final actions = <Widget>[
      if (ctrl.serverStatus.isRunning &&
          ctrl.authChecked &&
          !ctrl.authStatus.hasValidAuth &&
          !ctrl.loginInProgress)
        Tooltip(
          message: email,
          excludeFromSemantics: true,
          child: _actionRow(
            context,
            icon: Symbols.login_rounded,
            label: email.isNotEmpty ? context.tr('Sign in ({0})', [email]) : context.tr('Sign in with Google'),
            maxLines: email.isNotEmpty ? 2 : null,
            onTap: () {
              _close();
              ctrl.startLogin(loginHintEmail: email.isNotEmpty ? email : null);
            },
          ),
        ),
      _actionRow(
        context,
        icon: Symbols.person_add_rounded,
        label: context.tr('Add account (Pro / Google)'),
        onTap: () {
          _close();
          ctrl.addAccount();
        },
      ),
      if (widget.onOpenCluster != null)
        _actionRow(
          context,
          icon: Symbols.memory_rounded,
          label: context.tr('Account Cluster ({0} nodes)', [ctrl.accounts.length]),
          onTap: () {
            _close();
            widget.onOpenCluster!();
          },
        ),
    ];

    final settings = _actionRow(
      context,
      icon: Symbols.manage_accounts_rounded,
      label: context.tr('Account settings'),
      onTap: () {
        _close();
        widget.onOpenSettings();
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final pinSettings =
            constraints.maxHeight >
            48 + MediaQuery.textScalerOf(context).scale(36);
        final menu = SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              heading,
              _AccountChoices(
                controller: ctrl,
                onSwitchAccount: (id) {
                  _close();
                  ctrl.switchAccount(id);
                },
              ),
              _buildQuotaDividerRow(context, ctrl),
              ...actions,
              if (!pinSettings) settings,
            ],
          ),
        );
        return Padding(
          padding: const EdgeInsets.all(6),
          child: pinSettings
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Flexible(child: menu),
                    settings,
                  ],
                )
              : menu,
        );
      },
    );
  }

  Widget _buildQuotaDividerRow(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final refreshing = ctrl.refreshingAccountQuotas;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final fg = refreshing ? scheme.primary : scheme.onSurfaceVariant;
    final tooltip = refreshing
        ? context.tr('Refreshing account limits…')
        : context.tr('Refresh account limits');
    final onTap = refreshing
        ? null
        : () => unawaited(
            ctrl.refreshAccountQuotas(
              force: true,
              probeSleeping: true,
            ),
          );

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 4, 2),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showLabel =
              constraints.maxWidth >=
              MediaQuery.textScalerOf(context).scale(110);
          return Row(
            children: [
              const Expanded(child: Divider(height: 1)),
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: math.max(28.0, constraints.maxWidth - 24),
                ),
                child: Semantics(
                  button: true,
                  enabled: !refreshing,
                  label: tooltip,
                  onTap: onTap,
                  excludeSemantics: true,
                  child: Tooltip(
                    message: tooltip,
                    excludeFromSemantics: true,
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const ValueKey('refresh_account_quotas_button'),
                        onTap: onTap,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 3,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (refreshing && !disableAnimations)
                                SizedBox.square(
                                  dimension: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    padding: EdgeInsets.zero,
                                    color: fg,
                                  ),
                                )
                              else
                                Icon(
                                  Symbols.refresh_rounded,
                                  size: 14,
                                  color: fg,
                                ),
                              if (showLabel) ...[
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    refreshing ? context.tr('Refreshing…') : context.tr('Refresh'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.labelSmall?.copyWith(
                                      color: fg,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _actionRow(
    BuildContext context, {
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    int? maxLines,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              Icon(icon, size: 16, color: scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: maxLines,
                  overflow: maxLines == null ? null : TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AccountChoices extends StatelessWidget {
  const _AccountChoices({
    required this.controller,
    required this.onSwitchAccount,
  });

  final AgyController controller;
  final ValueChanged<String> onSwitchAccount;

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    final scheme = Theme.of(context).colorScheme;
    final accounts = ctrl.sortedAccounts;
    final activeId = ctrl.activeAccount.id;
    final otherPro = ctrl.proAccounts
        .where((a) => a.id != activeId)
        .firstOrNull;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (ctrl.loginInProgress)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.surfaceContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          padding: EdgeInsets.zero,
                          color: scheme.primary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          context.tr('Finish sign-in in browser'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      IconButton(
                        tooltip: context.tr('Cancel sign-in'),
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        onPressed: ctrl.cancelLogin,
                        icon: const Icon(Symbols.close_rounded),
                      ),
                    ],
                  ),
                  if (ctrl.loginUrl != null)
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        onPressed: ctrl.reopenLoginUrl,
                        child: Text(context.tr('Open')),
                      ),
                    ),
                ],
              ),
            ),
          ),
        if (!ctrl.activeAccount.isPro &&
            !ctrl.authStatus.isPro &&
            otherPro != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: FilledButton.tonalIcon(
              onPressed: () => onSwitchAccount(otherPro.id),
              style: FilledButton.styleFrom(
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              icon: const Icon(Symbols.bolt_rounded, size: 16),
              label: Text(
                context.tr('Switch to Pro ({0})', [otherPro.displayTitleFor(context.uiLanguage)]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        for (final acct in accounts)
          _accountRow(
            context,
            account: acct,
            selected: acct.id == activeId,
            onTap: () => onSwitchAccount(acct.id),
          ),
      ],
    );
  }

  Widget _accountRow(
    BuildContext context, {
    required AccountProfile account,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final badge = account.planBadge;
    final secondary = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;

    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LayoutBuilder(
          builder: (context, constraints) => Row(
            children: [
              Flexible(
                child: Text(
                  account.displayTitleFor(context.uiLanguage),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? scheme.onSecondaryContainer
                        : scheme.onSurface,
                  ),
                ),
              ),
              if (badge.isNotEmpty) ...[
                const SizedBox(width: 6),
                _planPill(
                  context,
                  badge,
                  highlight: account.isPro || badge == 'PLUS',
                  selected: selected,
                  maxWidth: math.min(84.0, constraints.maxWidth * 0.45),
                ),
              ],
            ],
          ),
        ),
        if (account.planName.isNotEmpty)
          Text(
            account.planName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: secondary),
          ),
      ],
    );

    return Padding(
      key: ValueKey(account.id),
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 13,
                  backgroundColor: selected
                      ? scheme.primary
                      : scheme.surfaceContainerHighest,
                  child: Text(
                    _initials(account.displayTitleFor(context.uiLanguage)),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: selected
                          ? scheme.onPrimary
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final rings = AccountQuotaRings(
                        snapshot: controller.quotaForAccount(account),
                        selected: selected,
                      );
                      final minDetailsWidth = MediaQuery.textScalerOf(context)
                          .scale(168);
                      if (constraints.maxWidth <
                          minDetailsWidth +
                              AccountQuotaRings.inlineWidth(context) +
                              8) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [details, const SizedBox(height: 6), rings],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: details),
                          const SizedBox(width: 8),
                          rings,
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox.square(
                  dimension: 16,
                  child: selected
                      ? Icon(
                          Symbols.check_rounded,
                          size: 16,
                          color: scheme.onSecondaryContainer,
                        )
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Widget _planPill(
  BuildContext context,
  String label, {
  required bool highlight,
  bool selected = false,
  double maxWidth = 84.0,
}) {
  final scheme = Theme.of(context).colorScheme;
  final onLightSelection = selected && scheme.brightness == Brightness.light;
  return ConstrainedBox(
    constraints: BoxConstraints(maxWidth: maxWidth),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
      decoration: BoxDecoration(
        color: highlight
            ? (onLightSelection
                  ? scheme.surfaceContainerLowest
                  : scheme.primaryContainer)
            : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          fontWeight: FontWeight.w700,
          color: highlight
              ? (onLightSelection ? scheme.primary : scheme.onPrimaryContainer)
              : scheme.onSurfaceVariant,
        ),
      ),
    ),
  );
}

String formatAccountTierSummary(List<AccountProfile> accounts) {
  var ultra = 0;
  var pro = 0;
  var plus = 0;
  var ent = 0;
  var team = 0;
  for (final a in accounts) {
    switch (a.planBadge) {
      case 'ULTRA':
        ultra++;
      case 'PRO':
        pro++;
      case 'PLUS':
        plus++;
      case 'ENT':
        ent++;
      case 'TEAM':
        team++;
    }
  }
  final parts = <String>[
    if (ultra > 0) '$ultra Ultra',
    if (pro > 0) '$pro Pro',
    if (plus > 0) '$plus Plus',
    if (ent > 0) '$ent Ent',
    if (team > 0) '$team Team',
  ];
  return parts.join(' · ');
}

String _initials(String src) {
  final t = src.trim();
  if (t.isEmpty) return 'A';
  final first = t.characters.firstOrNull;
  return (first == null || first.isEmpty) ? 'A' : first.toUpperCase();
}
