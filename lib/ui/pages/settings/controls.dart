import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

enum SettingsPageId {
  general,
  application,
  appearance,
  shortcuts,
  notifications,
  models,
  environment,
  browser,
  memrova,
  project,
  conversations,
  usage,
  about,
  account,
}

class SettingsValueBuilder<T> extends StatefulWidget {
  const SettingsValueBuilder({
    super.key,
    required this.changes,
    required this.select,
    required this.builder,
    this.equals,
  });

  final Listenable changes;
  final T Function() select;
  final WidgetBuilder builder;
  final bool Function(T, T)? equals;

  @override
  State<SettingsValueBuilder<T>> createState() =>
      _SettingsValueBuilderState<T>();
}

class _SettingsValueBuilderState<T> extends State<SettingsValueBuilder<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.select();
    widget.changes.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant SettingsValueBuilder<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.changes != oldWidget.changes) {
      oldWidget.changes.removeListener(_changed);
      widget.changes.addListener(_changed);
    }
    _value = widget.select();
  }

  void _changed() {
    final value = widget.select();
    if (widget.equals?.call(_value, value) ?? (_value == value)) return;
    setState(() => _value = value);
  }

  @override
  void dispose() {
    widget.changes.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final (index, child) in children.indexed) ...[
        if (index > 0) Divider(height: 1, color: Theme.of(context).dividerColor),
        child,
      ],
    ],
  );
}

class SettingsTile extends ExpressiveGroupTile {
  const SettingsTile({
    super.key,
    required super.child,
    super.onTap,
    super.color = Colors.transparent,
  }) : super(
         radius: const BorderRadius.all(Radius.circular(ExpressiveShape.medium)),
         padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
       );
}

Widget settingLabel(
  BuildContext context,
  String title,
  String subtitle, {
  Color? subtitleColor,
}) {
  final theme = Theme.of(context);
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 2,
    children: [
      Text(title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
      Text(
        subtitle,
        style: theme.textTheme.bodySmall?.copyWith(
          color: subtitleColor ?? theme.colorScheme.onSurfaceVariant,
        ),
      ),
    ],
  );
}

Widget settingTile(
  BuildContext context, {
  required String title,
  required String subtitle,
  required Widget action,
}) => SettingsTile(
  child: settingsActionRow(
    label: settingLabel(context, title, subtitle),
    action: action,
  ),
);

Widget settingsActionRow({
  required Widget label,
  required Widget action,
  double gap = 16,
}) => LayoutBuilder(
  builder: (context, constraints) {
    if (constraints.maxWidth < MediaQuery.textScalerOf(context).scale(480)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          label,
          Align(alignment: AlignmentDirectional.centerStart, child: action),
        ],
      );
    }
    return Row(
      spacing: gap,
      children: [
        Expanded(child: label),
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.58),
          child: action,
        ),
      ],
    );
  },
);

class _SmoothSettingsListView extends StatefulWidget {
  const _SmoothSettingsListView({
    required this.storageKey,
    required this.padding,
    required this.children,
  });

  final Key storageKey;
  final EdgeInsetsGeometry padding;
  final List<Widget> children;

  @override
  State<_SmoothSettingsListView> createState() =>
      _SmoothSettingsListViewState();
}

class _SmoothSettingsListViewState extends State<_SmoothSettingsListView> {
  final SmoothScrollController _scrollCtrl = SmoothScrollController();

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: widget.storageKey,
      controller: _scrollCtrl,
      padding: widget.padding,
      children: widget.children,
    );
  }
}

Widget pageShell(
  BuildContext context, {
  required SettingsPageId page,
  String? projectId,
  required String title,
  required String subtitle,
  required List<Widget> children,
}) {
  final theme = Theme.of(context);
  return _SmoothSettingsListView(
    storageKey: PageStorageKey((page, projectId)),
    // Leave the close button its own gutter, including while scrolling.
    padding: const EdgeInsetsDirectional.fromSTEB(24, 18, 48, 24),
    children: [
      // Stop unkeyed scrollables (including text fields) from inheriting
      // the list's storage key. Logs and release notes have their own keys.
      PageStorage(
        bucket: PageStorage.of(context),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 700),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (children.isNotEmpty && children.first is! SettingsHeading)
                  const SizedBox(height: 20),
                ...children,
              ],
            ),
          ),
        ),
      ),
    ],
  );
}

class SettingsHeading extends StatelessWidget {
  const SettingsHeading(this.title, {super.key, this.subtitle, this.action});

  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(
            title,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: theme.colorScheme.onSurface,
            ),
          ),
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 2),
          Text(
            subtitle!,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 8),
      child: action == null
          ? label
          : settingsActionRow(label: label, action: action!),
    );
  }
}

Widget choiceGroup(
  BuildContext context, {
  required List<(String, String)> options,
  required String selected,
  required ValueChanged<String> onSelected,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final reduceMotion = MediaQuery.disableAnimationsOf(context);
  final duration = reduceMotion
      ? Duration.zero
      : ExpressiveMotion.durationFast;

  Widget choice(int index, {required bool first, required bool last}) {
    final (value, label) = options[index];
    final active = selected == value;
    // M3 Expressive connected button group: outer ends are full pills,
    // inner junctions stay softly rounded, and the active segment morphs
    // into a full pill.
    final shape = active
        ? ExpressiveShape.radius(ExpressiveShape.full)
        : BorderRadiusDirectional.horizontal(
            start: Radius.circular(
              first ? ExpressiveShape.full : ExpressiveShape.small,
            ),
            end: Radius.circular(
              last ? ExpressiveShape.full : ExpressiveShape.small,
            ),
          );
    final checkBadge = active
        ? const Padding(
            padding: EdgeInsetsDirectional.only(end: 4),
            child: Icon(Symbols.check_rounded, size: 16),
          )
        : const SizedBox.shrink();
    return Semantics(
      selected: active,
      inMutuallyExclusiveGroup: true,
      child: FilledButton(
        onPressed: () => onSelected(value),
        style: ButtonStyle(
          animationDuration: duration,
          minimumSize: const WidgetStatePropertyAll(Size(36, 36)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          ),
          backgroundColor: WidgetStatePropertyAll(
            active ? scheme.primary : scheme.surfaceContainerHigh,
          ),
          foregroundColor: WidgetStatePropertyAll(
            active ? scheme.onPrimary : scheme.onSurface,
          ),
          textStyle: WidgetStatePropertyAll(theme.textTheme.labelLarge),
          shape: WidgetStateProperty.resolveWith((states) {
            final pressed = states.contains(WidgetState.pressed);
            return RoundedRectangleBorder(
              borderRadius: pressed
                  ? ExpressiveShape.radius(ExpressiveShape.medium)
                  : shape,
            );
          }),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (reduceMotion)
              checkBadge
            else
              AnimatedSize(
                duration: duration,
                curve: ExpressiveMotion.emphasizedDecelerate,
                alignment: AlignmentDirectional.centerStart,
                child: AnimatedOpacity(
                  opacity: active ? 1.0 : 0.0,
                  duration: duration,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  child: AnimatedScale(
                    scale: active ? 1.0 : 0.65,
                    duration: duration,
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    child: checkBadge,
                  ),
                ),
              ),
            Flexible(child: Text(label, textAlign: TextAlign.center)),
          ],
        ),
      ),
    );
  }

  return RepaintBoundary(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final scaler = MediaQuery.textScalerOf(context);
        final direction = Directionality.of(context);
        // Reserve the check and padding in every segment so a selection never
        // changes the wrapping or moves the next button out from under the pointer.
        final widths = [
          for (final option in options)
            TextPainter.computeWidth(
              text: TextSpan(text: option.$2, style: theme.textTheme.labelLarge),
              textScaler: scaler,
              textDirection: direction,
            ).ceilToDouble() + 50,
        ];
        const gap = 3.0;
        final rowWidth = widths.reduce((a, b) => a + b + gap);
        final fits = rowWidth <= constraints.maxWidth;
        final pairs = options.length == 4 &&
            widths.every((w) => w * 2 + gap <= constraints.maxWidth);
        final columns = fits ? options.length : (pairs ? 2 : 1);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 4,
          children: [
            for (var start = 0; start < options.length; start += columns)
              IntrinsicHeight(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: gap,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < columns; i++)
                      SizedBox(
                        width: fits
                            ? widths[start + i]
                            : (constraints.maxWidth + gap) / columns - gap,
                        child: choice(
                          start + i,
                          first: i == 0,
                          last: i == columns - 1,
                        ),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    ),
  );
}

Widget switchTile(
  BuildContext context, {
  required String title,
  required String subtitle,
  required bool value,
  required ValueChanged<bool>? onChanged,
}) {
  return MergeSemantics(
    child: SettingsTile(
      onTap: onChanged == null ? null : () => onChanged(!value),
      child: Row(
        children: [
          Expanded(child: settingLabel(context, title, subtitle)),
          const SizedBox(width: 12),
          ExcludeFocus(child: Switch(value: value, onChanged: onChanged)),
        ],
      ),
    ),
  );
}
