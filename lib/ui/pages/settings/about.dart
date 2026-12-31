import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/app_updater.dart' show kRepultionAppVersion;
import '../../../core/services/github_contributors.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import '../../widgets/app_update_dialog.dart';
import 'controls.dart';

/// KeqDroid-inspired About page placed directly under Settings → Usage.
/// Displays Repultion app identity and the three core contributors resolved
/// live by their permanent numeric GitHub IDs.
class AboutSettings extends StatefulWidget {
  const AboutSettings(
    this.controller, {
    super.key,
    this.contributorsService,
  });

  final AgyController controller;
  final GitHubContributorsService? contributorsService;

  @override
  State<AboutSettings> createState() => _AboutSettingsState();
}

class _AboutSettingsState extends State<AboutSettings> {
  late List<RepultionContributor> _contributors;
  late List<RepultionContributor> _specialThanks;
  late RepultionContributor _organization;

  GitHubContributorsService get _service =>
      widget.contributorsService ?? GitHubContributorsService.instance;

  @override
  void initState() {
    super.initState();
    _contributors = _service.currentSnapshot;
    _specialThanks = _service.currentSpecialThanksSnapshot;
    _organization = _service.currentOrganizationSnapshot;
    unawaited(_loadProfiles());
  }

  Future<void> _loadProfiles() async {
    final results = await Future.wait<Object>([
      _service.fetchCoreContributors(),
      _service.fetchSpecialThanks(),
      _service.fetchOrganization(),
    ]);
    if (!mounted) return;
    setState(() {
      _contributors = results[0] as List<RepultionContributor>;
      _specialThanks = results[1] as List<RepultionContributor>;
      _organization = results[2] as RepultionContributor;
    });
  }

  Future<void> _openUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return;
    await launchSafeExternalUri(uri);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final ctrl = widget.controller;
    final rawVersion = ctrl.appUpdater.state.currentVersion.trim();
    final version = rawVersion.isNotEmpty ? rawVersion : kRepultionAppVersion;

    return pageShell(
      context,
      page: SettingsPageId.about,
      title: context.tr('About'),
      subtitle: context.tr('Repultion desktop client for Antigravity.'),
      children: [
        // Top app card + GitHub repository link (KeqDroid ExpressiveGroup style)
        ExpressiveGroup(
          children: [
            ExpressiveGroupTile(
              padding: const EdgeInsets.all(16),
              onTap: () => unawaited(_openUrl(kRepultionRepoUrl)),
              child: Row(
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(15),
                    ),
                    child: Image.asset(
                      'assets/icons/repultion.png',
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.medium,
                      errorBuilder: (_, _, _) => Icon(
                        Symbols.bolt_rounded,
                        size: 26,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: ExpressiveSpacing.large),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              'Repultion',
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scheme.onSurface,
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.secondaryContainer,
                                borderRadius: ExpressiveShape.radius(
                                  ExpressiveShape.full,
                                ),
                              ),
                              child: Text(
                                'v$version',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSecondaryContainer,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'github.com/Gazyava-Technologies-LTD/Repultion',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: ExpressiveSpacing.small),
                  Icon(
                    Symbols.open_in_new_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ],
        ),

        const SizedBox(height: 12),

        // KeqDroid-style version & update card
        AppVersionUpdateCard(ctrl.appUpdater),

        ExpressiveSectionHeader(
          context.tr('This project wouldn\'t be possible without these people'),
        ),

        // Core contributors list (3 pinned GitHub IDs, KeqDroid _AuthorGroup style)
        ExpressiveGroup(
          children: [
            for (var i = 0; i < _contributors.length; i++)
              _ContributorTile(
                tileKey: ValueKey('about_contributor_${_contributors[i].id}'),
                contributor: _contributors[i],
                accent: ExpressiveAccent
                    .values[i % ExpressiveAccent.values.length],
                onTap: () => unawaited(_openUrl(_contributors[i].profileUrl)),
              ),
          ],
        ),

        const SizedBox(height: 12),

        // KeqDroid-style version & update card
        AppVersionUpdateCard(ctrl.appUpdater),

        ExpressiveSectionHeader(context.tr('Special thanks')),

        // Special thanks card (e.g. Lemonochka / keqdroid inspiration)
        ExpressiveGroup(
          children: [
            for (var i = 0; i < _specialThanks.length; i++)
              _ContributorTile(
                tileKey: ValueKey(
                  'about_special_thanks_${_specialThanks[i].id}',
                ),
                contributor: _specialThanks[i],
                accent: ExpressiveAccent.tertiary,
                onTap: () => unawaited(_openUrl(_specialThanks[i].profileUrl)),
              ),
          ],
        ),

        const SizedBox(height: 12),

        // KeqDroid-style version & update card
        AppVersionUpdateCard(ctrl.appUpdater),

        ExpressiveSectionHeader(context.tr('Organization')),

        // Organization card in the same KeqDroid style
        ExpressiveGroup(
          children: [
            _ContributorTile(
              tileKey: ValueKey('about_organization_${_organization.id}'),
              contributor: _organization,
              accent: ExpressiveAccent.primary,
              onTap: () => unawaited(_openUrl(_organization.profileUrl)),
            ),
          ],
        ),
      ],
    );
  }
}

class _ContributorTile extends StatelessWidget {
  const _ContributorTile({
    required this.tileKey,
    required this.contributor,
    required this.accent,
    required this.onTap,
  });

  final Key tileKey;
  final RepultionContributor contributor;
  final ExpressiveAccent accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    const avatarSize = 52.0;

    return ExpressiveGroupTile(
      key: tileKey,
      padding: const EdgeInsets.all(16),
      onTap: onTap,
      child: Row(
        children: [
          _ContributorAvatar(
            contributor: contributor,
            accent: accent,
            size: avatarSize,
            disableAnimations: disableAnimations,
          ),
          const SizedBox(width: ExpressiveSpacing.large),
          Expanded(
            child: AnimatedSwitcher(
              duration: disableAnimations
                  ? Duration.zero
                  : ExpressiveMotion.durationFast,
              switchInCurve: ExpressiveMotion.emphasizedDecelerate,
              switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
              layoutBuilder: (current, previous) => Stack(
                alignment: AlignmentDirectional.centerStart,
                children: [...previous, ?current],
              ),
              child: Column(
                key: ValueKey(
                  '${contributor.id}:${contributor.displayName}:${contributor.login}',
                ),
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    contributor.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    '@${contributor.login}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: ExpressiveSpacing.small),
          Icon(
            Symbols.open_in_new_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
        ],
      ),
    );
  }
}

class _ContributorAvatar extends StatelessWidget {
  const _ContributorAvatar({
    required this.contributor,
    required this.accent,
    required this.size,
    required this.disableAnimations,
  });

  final RepultionContributor contributor;
  final ExpressiveAccent accent;
  final double size;
  final bool disableAnimations;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final initial = contributor.displayName.trim().isNotEmpty
        ? contributor.displayName.trim().characters.first.toUpperCase()
        : contributor.login.trim().characters.first.toUpperCase();
    final radius = BorderRadius.circular(size * 0.30);

    final fallback = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: accent.container(scheme),
        borderRadius: radius,
      ),
      child: Text(
        initial,
        style: theme.textTheme.titleMedium?.copyWith(
          color: accent.onContainer(scheme),
          fontWeight: FontWeight.w700,
        ),
      ),
    );

    return ClipRRect(
      borderRadius: radius,
      child: SizedBox.square(
        dimension: size,
        child: Image.network(
          contributor.avatarUrl,
          width: size,
          height: size,
          fit: BoxFit.cover,
          cacheWidth: 128,
          cacheHeight: 128,
          errorBuilder: (context, error, stackTrace) => fallback,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || disableAnimations) {
              return frame != null ? child : fallback;
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                fallback,
                AnimatedOpacity(
                  opacity: frame != null ? 1.0 : 0.0,
                  duration: ExpressiveMotion.durationFast,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  child: child,
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
