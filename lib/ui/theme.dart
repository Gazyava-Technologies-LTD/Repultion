import 'package:material_ui/material_ui.dart';

import '../core/models.dart' show PluginThemeInfo;
import 'design/design.dart';

const kCodeFontFamily = 'Roboto Mono';

const int kAgyDefaultSeedArgb = 0xFF1A73E8;

const kAgySeedPalette = [
  (0xFF1A73E8, 'Cobalt'),
  (0xFF006D77, 'Slate teal'),
  (0xFF3F6212, 'Moss'),
  (0xFF8C5200, 'Ochre'),
  (0xFF5E4DB2, 'Indigo'),
  (0xFF475569, 'Graphite'),
];

InputDecoration agyFieldDecoration(
  BuildContext context, {
  String? hintText,
  String? labelText,
}) {
  final scheme = Theme.of(context).colorScheme;
  final border = OutlineInputBorder(
    borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
    borderSide: BorderSide(color: scheme.outline),
  );
  return InputDecoration(
    hintText: hintText,
    labelText: labelText,
    isDense: true,
    visualDensity: VisualDensity.standard,
    filled: true,
    fillColor: scheme.surface,
    constraints: const BoxConstraints(minHeight: 36),
    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    border: border,
    enabledBorder: border,
    focusedBorder: border.copyWith(
      borderSide: BorderSide(color: scheme.primary, width: 1.5),
    ),
    disabledBorder: border.copyWith(
      borderSide: BorderSide(
        color: scheme.outlineVariant.withValues(alpha: 0.4),
      ),
    ),
    errorBorder: border.copyWith(borderSide: BorderSide(color: scheme.error)),
    focusedErrorBorder: border.copyWith(
      borderSide: BorderSide(color: scheme.error, width: 1.5),
    ),
  );
}

TextTheme _buildDesktopTextTheme() {
  const regular = FontWeight.w400;
  const medium = FontWeight.w500;
  const base = TextTheme(
    displayLarge: TextStyle(
      fontSize: 57,
      height: 64 / 57,
      letterSpacing: -0.2,
      fontWeight: regular,
    ),
    displayMedium: TextStyle(
      fontSize: 45,
      height: 52 / 45,
      letterSpacing: 0,
      fontWeight: regular,
    ),
    displaySmall: TextStyle(
      fontSize: 36,
      height: 44 / 36,
      letterSpacing: 0,
      fontWeight: regular,
    ),
    headlineLarge: TextStyle(
      fontSize: 32,
      height: 40 / 32,
      letterSpacing: 0,
      fontWeight: regular,
    ),
    headlineMedium: TextStyle(
      fontSize: 28,
      height: 36 / 28,
      letterSpacing: 0,
      fontWeight: regular,
    ),
    headlineSmall: TextStyle(
      fontSize: 24,
      height: 32 / 24,
      letterSpacing: 0,
      fontWeight: regular,
    ),
    titleLarge: TextStyle(
      fontSize: 22,
      height: 28 / 22,
      letterSpacing: 0,
      fontWeight: regular,
    ),
    titleMedium: TextStyle(
      fontSize: 16,
      height: 24 / 16,
      letterSpacing: 0.2,
      fontWeight: medium,
    ),
    titleSmall: TextStyle(
      fontSize: 14,
      height: 20 / 14,
      letterSpacing: 0.1,
      fontWeight: medium,
    ),
    bodyLarge: TextStyle(
      fontSize: 16,
      height: 24 / 16,
      letterSpacing: 0.5,
      fontWeight: regular,
    ),
    bodyMedium: TextStyle(
      fontSize: 14,
      height: 20 / 14,
      letterSpacing: 0.2,
      fontWeight: regular,
    ),
    bodySmall: TextStyle(
      fontSize: 12,
      height: 16 / 12,
      letterSpacing: 0.4,
      fontWeight: regular,
    ),
    labelLarge: TextStyle(
      fontSize: 14,
      height: 20 / 14,
      letterSpacing: 0.1,
      fontWeight: medium,
    ),
    labelMedium: TextStyle(
      fontSize: 12,
      height: 16 / 12,
      letterSpacing: 0.5,
      fontWeight: medium,
    ),
    labelSmall: TextStyle(
      fontSize: 11,
      height: 16 / 11,
      letterSpacing: 0.5,
      fontWeight: medium,
    ),
  );

  final applied = base.apply(fontFamily: 'Google Sans');
  return applied.copyWith(
    bodySmall: applied.bodySmall?.copyWith(letterSpacing: 0),
    labelMedium: applied.labelMedium?.copyWith(letterSpacing: 0.1),
    labelSmall: applied.labelSmall?.copyWith(letterSpacing: 0.1),
  );
}

/// Compact desktop controls built on semantic Material 3 color roles.
ThemeData buildAgyTheme({
  required Brightness brightness,
  ColorScheme? dynamicScheme,
  required Color seedColor,
  PluginThemeInfo? pluginTheme,
}) {
  final effectiveSeed = dynamicScheme?.primary ?? seedColor;
  final raw = ColorScheme.fromSeed(
    seedColor: effectiveSeed,
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
  );
  final refined = _refineSurfaceHierarchy(raw, brightness);
  final scheme = pluginTheme != null
      ? _applyPluginTheme(refined, pluginTheme, brightness)
      : refined;

  final textTheme = _buildDesktopTextTheme();
  final buttonStyle = ButtonStyle(
    animationDuration: ExpressiveMotion.durationFast,
    visualDensity: VisualDensity.standard,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    minimumSize: const WidgetStatePropertyAll(Size(36, 36)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 14, vertical: 8),
    ),
    shape: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.pressed)) {
        return ExpressiveShape.border(ExpressiveShape.medium);
      }
      return ExpressiveShape.border(ExpressiveShape.full);
    }),
  );

  return ThemeData(
    useMaterial3: true,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        animationDuration: ExpressiveMotion.durationFast,
        minimumSize: const Size.square(34),
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.all(6),
        iconSize: 18,
        shape: ExpressiveShape.border(ExpressiveShape.full),
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return BorderSide.none;
        }
        if (states.contains(WidgetState.disabled)) {
          return BorderSide(
            color: scheme.onSurface.withValues(alpha: 0.28),
            width: 1.8,
          );
        }
        return BorderSide(color: scheme.outline, width: 1.8);
      }),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    switchTheme: SwitchThemeData(
      thumbIcon: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return const Icon(Symbols.check_rounded, size: 14);
        }
        return null;
      }),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: 'Google Sans',
    textTheme: textTheme,
    iconTheme: IconThemeData(
      color: scheme.onSurface,
      weight: 400,
      grade: 0,
      opticalSize: 20,
      fill: 0,
    ),
    scaffoldBackgroundColor: scheme.surfaceContainerLowest,
    dividerColor: scheme.outlineVariant.withValues(alpha: 0.45),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: scheme.primary,
      selectionHandleColor: scheme.primary,
      selectionColor: scheme.primary.withValues(
        alpha: brightness == Brightness.dark ? 0.38 : 0.28,
      ),
    ),
    appBarTheme: AppBarThemeData(
      backgroundColor: scheme.surface,
      foregroundColor: scheme.onSurface,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      iconTheme: IconThemeData(
        color: scheme.onSurface,
        size: ExpressiveIconSize.large,
        weight: 400,
        grade: 0,
        opticalSize: 24,
        fill: 0,
      ),
      actionsIconTheme: IconThemeData(
        color: scheme.onSurfaceVariant,
        size: ExpressiveIconSize.large,
        weight: 400,
        grade: 0,
        opticalSize: 24,
        fill: 0,
      ),
    ),
    cardTheme: CardThemeData(
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      color: scheme.surfaceContainerHigh,
      shape: ExpressiveShape.border(ExpressiveShape.large),
      margin: EdgeInsets.zero,
    ),
    dialogTheme: DialogThemeData(
      surfaceTintColor: Colors.transparent,
      backgroundColor: scheme.surfaceContainerHigh,
      shape: ExpressiveShape.border(ExpressiveShape.extraLarge),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      surfaceTintColor: Colors.transparent,
      backgroundColor: scheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ExpressiveShape.extraLarge),
        ),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: ExpressiveShape.border(ExpressiveShape.medium),
    ),
    chipTheme: ChipThemeData(
      shape: ExpressiveShape.border(ExpressiveShape.medium),
      side: BorderSide(color: scheme.outlineVariant),
    ),
    filledButtonTheme: FilledButtonThemeData(style: buttonStyle),
    outlinedButtonTheme: OutlinedButtonThemeData(style: buttonStyle),
    textButtonTheme: TextButtonThemeData(style: buttonStyle),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      shape: ExpressiveShape.border(ExpressiveShape.largeIncreased),
      sizeConstraints: const BoxConstraints.tightFor(width: 68, height: 68),
      extendedSizeConstraints: const BoxConstraints.tightFor(height: 68),
      extendedPadding: const EdgeInsets.symmetric(horizontal: 24),
      extendedIconLabelSpacing: 12,
      iconSize: ExpressiveIconSize.large,
      elevation: 3,
      focusElevation: 3,
      hoverElevation: 4,
      highlightElevation: 3,
    ),
    navigationBarTheme: NavigationBarThemeData(
      surfaceTintColor: Colors.transparent,
      backgroundColor: scheme.surfaceContainer,
      elevation: 0,
      indicatorShape: ExpressiveShape.border(ExpressiveShape.full),
      indicatorColor: scheme.secondaryContainer,
      labelBehavior: NavigationDestinationLabelBehavior.onlyShowSelected,
    ),
    listTileTheme: ListTileThemeData(
      dense: true,
      minTileHeight: 32,
      minVerticalPadding: 2,
      minLeadingWidth: 18,
      horizontalTitleGap: 8,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10),
      shape: ExpressiveShape.border(ExpressiveShape.medium),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      // Desktop density otherwise subtracts 8 px from single-line fields,
      // shifting the baseline even in a collapsed search decoration.
      visualDensity: VisualDensity.standard,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      filled: false,
      border: InputBorder.none,
      enabledBorder: InputBorder.none,
      focusedBorder: InputBorder.none,
      disabledBorder: InputBorder.none,
      errorBorder: InputBorder.none,
      focusedErrorBorder: InputBorder.none,
      hintStyle: TextStyle(color: scheme.onSurfaceVariant),
      helperStyle: TextStyle(color: scheme.onSurfaceVariant),
      labelStyle: TextStyle(color: scheme.onSurfaceVariant),
      floatingLabelStyle: TextStyle(color: scheme.primary),
      prefixIconColor: scheme.onSurfaceVariant,
      suffixIconColor: scheme.onSurfaceVariant,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      elevation: 3,
      shape: ExpressiveShape.border(ExpressiveShape.large),
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 400),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      textStyle: textTheme.labelSmall?.copyWith(
        color: scheme.onSurface,
        height: 1.4,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: brightness == Brightness.dark ? 0.35 : 0.12,
            ),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        animationDuration: ExpressiveMotion.durationFast,
        shape: ExpressiveShape.border(ExpressiveShape.full),
        side: BorderSide(color: scheme.outlineVariant),
        selectedBackgroundColor: scheme.secondaryContainer,
        selectedForegroundColor: scheme.onSecondaryContainer,
        foregroundColor: scheme.onSurfaceVariant,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
    ),
    // Keep the updated Material 3 progress indicator and slider metrics.
    // ignore: deprecated_member_use
    progressIndicatorTheme: const ProgressIndicatorThemeData(year2023: false),
    // ignore: deprecated_member_use
    sliderTheme: const SliderThemeData(year2023: false),
  );
}

/// Preserves a lively M3 tonal surface hierarchy while keeping the chat canvas
/// calmly recessed below sidebars, cards, and popovers.
ColorScheme _refineSurfaceHierarchy(ColorScheme s, Brightness brightness) {
  if (brightness == Brightness.dark) {
    final surface = Color.alphaBlend(s.primary.withValues(alpha: 0.03), s.surface);
    final lowest = Color.alphaBlend(
      s.primary.withValues(alpha: 0.02),
      s.surfaceContainerLowest,
    );
    final low = Color.alphaBlend(
      s.primary.withValues(alpha: 0.045),
      s.surfaceContainerLow,
    );
    final container = Color.alphaBlend(
      s.primary.withValues(alpha: 0.06),
      s.surfaceContainer,
    );
    final high = Color.alphaBlend(
      s.primary.withValues(alpha: 0.075),
      s.surfaceContainerHigh,
    );
    final highest = Color.alphaBlend(
      s.primary.withValues(alpha: 0.09),
      s.surfaceContainerHighest,
    );
    return s.copyWith(
      surface: surface,
      surfaceContainerLowest: lowest,
      surfaceContainerLow: low,
      surfaceContainer: container,
      surfaceContainerHigh: high,
      surfaceContainerHighest: highest,
    );
  }
  return s.copyWith(surface: const Color(0xFFFFFFFF));
}

/// Returns true when [theme] applies to [brightness]. When [theme.mode] is
/// empty, infers brightness from the theme's background color if present.
bool pluginThemeMatchesBrightness(PluginThemeInfo theme, Brightness brightness) {
  final mode = theme.mode.trim().toLowerCase();
  final expected = brightness == Brightness.dark ? 'dark' : 'light';
  if (mode.isNotEmpty) return mode == expected;
  final bgArgb = theme.backgroundArgb;
  if (bgArgb == null) return true;
  return ThemeData.estimateBrightnessForColor(_opaque(bgArgb)) == brightness;
}

Color _opaque(int argb) => Color(argb | 0xFF000000);

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  final lighter = l1 > l2 ? l1 : l2;
  final darker = l1 > l2 ? l2 : l1;
  return (lighter + 0.05) / (darker + 0.05);
}

Color _ensureReadableOn(Color background, Color preferred, Color fallback) {
  if (_contrastRatio(background, preferred) >= 4.5) return preferred;
  if (_contrastRatio(background, fallback) >= 4.5) return fallback;
  return _contrastRatio(background, Colors.black) >=
          _contrastRatio(background, Colors.white)
      ? Colors.black
      : Colors.white;
}

ColorScheme _applyPluginTheme(
  ColorScheme base,
  PluginThemeInfo theme,
  Brightness brightness,
) {
  if (!pluginThemeMatchesBrightness(theme, brightness)) return base;

  final bgArgb = theme.backgroundArgb;
  final sidebarArgb = theme.sidebarArgb;
  final cardArgb = theme.cardArgb;
  final fgArgb = theme.foregroundArgb;
  final primaryArgb = theme.primaryArgb;
  final primaryFgArgb = theme.primaryForegroundArgb;
  final errArgb = theme.errorArgb;

  final surface = bgArgb != null ? _opaque(bgArgb) : base.surface;
  final onSurface = fgArgb != null ? _opaque(fgArgb) : base.onSurface;
  if ((bgArgb != null || fgArgb != null) &&
      _contrastRatio(surface, onSurface) < 4.5) {
    return base;
  }

  Color pickSurface(Color candidate, Color fallbackSurface) =>
      _contrastRatio(candidate, onSurface) >= 4.5 ? candidate : fallbackSurface;

  final surfaceLowest = bgArgb != null
      ? (brightness == Brightness.dark
            ? Color.lerp(surface, Colors.black, 0.18)!
            : surface)
      : base.surfaceContainerLowest;
  final derivedLow = bgArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.04), surface)
      : base.surfaceContainerLow;
  final fallbackLow = pickSurface(derivedLow, surface);
  final surfaceLow = sidebarArgb != null
      ? pickSurface(_opaque(sidebarArgb), fallbackLow)
      : fallbackLow;

  final derivedContainer = bgArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.07), surface)
      : base.surfaceContainer;
  final fallbackContainer = pickSurface(derivedContainer, surface);
  final hasValidCard =
      cardArgb != null && _contrastRatio(_opaque(cardArgb), onSurface) >= 4.5;
  final surfaceContainer = hasValidCard
      ? _opaque(cardArgb)
      : fallbackContainer;

  final derivedHigh = bgArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.11), surface)
      : base.surfaceContainerHigh;
  final fallbackHigh = pickSurface(derivedHigh, surface);
  final surfaceHigh = hasValidCard
      ? pickSurface(
          Color.alphaBlend(onSurface.withValues(alpha: 0.05), surfaceContainer),
          fallbackHigh,
        )
      : fallbackHigh;

  final derivedHighest = bgArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.15), surface)
      : base.surfaceContainerHighest;
  final fallbackHighest = pickSurface(derivedHighest, surface);
  final surfaceHighest = hasValidCard
      ? pickSurface(
          Color.alphaBlend(onSurface.withValues(alpha: 0.09), surfaceContainer),
          fallbackHighest,
        )
      : fallbackHighest;

  final surfaceDim = bgArgb != null
      ? (brightness == Brightness.dark
            ? surfaceLowest
            : Color.alphaBlend(onSurface.withValues(alpha: 0.06), surface))
      : base.surfaceDim;
  final surfaceBright = bgArgb != null
      ? (brightness == Brightness.dark
            ? Color.alphaBlend(onSurface.withValues(alpha: 0.16), surface)
            : surface)
      : base.surfaceBright;
  final outline = bgArgb != null || fgArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.38), surface)
      : base.outline;
  final outlineVariant = bgArgb != null || fgArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.16), surface)
      : base.outlineVariant;

  final onSurfaceVariant = (fgArgb != null || bgArgb != null)
      ? (() {
          final blended = Color.alphaBlend(
            onSurface.withValues(alpha: 0.72),
            surface,
          );
          return _contrastRatio(blended, surface) >= 4.5 &&
                  _contrastRatio(blended, surfaceHighest) >= 4.5
              ? blended
              : onSurface;
        })()
      : base.onSurfaceVariant;

  final primary = primaryArgb != null ? _opaque(primaryArgb) : base.primary;
  final onPrimary = primaryArgb != null
      ? (primaryFgArgb != null
            ? _ensureReadableOn(
                primary,
                _opaque(primaryFgArgb),
                base.onPrimary,
              )
            : _ensureReadableOn(primary, base.onPrimary, Colors.white))
      : base.onPrimary;

  final error = errArgb != null ? _opaque(errArgb) : base.error;
  final onError = errArgb != null
      ? _ensureReadableOn(error, base.onError, Colors.white)
      : base.onError;

  return base.copyWith(
    primary: primary,
    onPrimary: onPrimary,
    surface: surface,
    surfaceDim: surfaceDim,
    surfaceBright: surfaceBright,
    surfaceContainerLowest: surfaceLowest,
    surfaceContainerLow: surfaceLow,
    surfaceContainer: surfaceContainer,
    surfaceContainerHigh: surfaceHigh,
    surfaceContainerHighest: surfaceHighest,
    onSurface: onSurface,
    onSurfaceVariant: onSurfaceVariant,
    outline: outline,
    outlineVariant: outlineVariant,
    error: error,
    onError: onError,
  );
}
