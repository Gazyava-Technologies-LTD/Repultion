import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart' show PluginThemeInfo;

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
    borderRadius: BorderRadius.circular(8),
    borderSide: BorderSide(color: scheme.outline),
  );
  return InputDecoration(
    hintText: hintText,
    labelText: labelText,
    isDense: true,
    visualDensity: VisualDensity.standard,
    filled: true,
    fillColor: scheme.surface,
    constraints: const BoxConstraints(minHeight: 34),
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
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

/// Compact desktop controls with the same color roles as the Kequi theme.
ThemeData buildAgyTheme({
  required Brightness brightness,
  ColorScheme? dynamicScheme,
  required Color seedColor,
  IconShape iconShape = IconShape.square,
  PluginThemeInfo? pluginTheme,
}) {
  final effectiveSeed = dynamicScheme?.primary ?? seedColor;
  final raw = ColorScheme.fromSeed(
    seedColor: effectiveSeed,
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.tonalSpot,
  );
  final refined = _refineSurfaceHierarchy(raw, brightness);
  final scheme = pluginTheme != null
      ? _applyPluginTheme(refined, pluginTheme, brightness)
      : refined;

  final baseText = buildExpressiveTextTheme(brightness)
      .apply(fontFamily: 'Google Sans');
  final textTheme = baseText.copyWith(
    bodySmall: baseText.bodySmall?.copyWith(letterSpacing: 0),
    labelMedium: baseText.labelMedium?.copyWith(letterSpacing: 0.1),
    labelSmall: baseText.labelSmall?.copyWith(letterSpacing: 0.1),
  );
  final buttonStyle = ButtonStyle(
    visualDensity: VisualDensity.standard,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    minimumSize: const WidgetStatePropertyAll(Size(32, 34)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    ),
    shape: WidgetStatePropertyAll(ExpressiveShape.border(8)),
  );
  final components = buildExpressiveComponentThemes(scheme);

  return ThemeData(
    useMaterial3: true,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size.square(32),
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.all(6),
        iconSize: 18,
        shape: ExpressiveShape.border(7),
      ),
    ),
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: 'Google Sans',
    textTheme: textTheme,
    scaffoldBackgroundColor: scheme.surfaceContainerLowest,
    dividerColor: scheme.outlineVariant.withValues(alpha: 0.45),
    appBarTheme: components.appBar.copyWith(
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
    ),
    cardTheme: components.card.copyWith(
      shape: ExpressiveShape.border(10),
      elevation: 0,
      margin: EdgeInsets.zero,
    ),
    dialogTheme: components.dialog.copyWith(shape: ExpressiveShape.border(12)),
    bottomSheetTheme: components.sheet,
    snackBarTheme: components.snackBar,
    chipTheme: components.chip,
    filledButtonTheme: FilledButtonThemeData(style: buttonStyle),
    outlinedButtonTheme: OutlinedButtonThemeData(style: buttonStyle),
    textButtonTheme: TextButtonThemeData(style: buttonStyle),
    floatingActionButtonTheme: components.fab,
    navigationBarTheme: components.navigationBar,
    listTileTheme: components.listTile.copyWith(
      dense: true,
      minTileHeight: 32,
      minVerticalPadding: 2,
      minLeadingWidth: 18,
      horizontalTitleGap: 8,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      shape: ExpressiveShape.border(6),
    ),
    inputDecorationTheme: components.inputDecoration.copyWith(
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
    ),
    popupMenuTheme: components.popupMenu.copyWith(
      shape: ExpressiveShape.border(10),
      color: scheme.surfaceContainerHigh,
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 400),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      textStyle: textTheme.labelSmall?.copyWith(
        color: scheme.onSurface,
        height: 1.4,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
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
    segmentedButtonTheme: components.segmentedButton,
    progressIndicatorTheme: components.progressIndicator,
    sliderTheme: components.slider,
    extensions: [ExpressiveIconShapeTheme(shape: iconShape)],
  );
}

/// Keep the editor at the quietest level and lift sidebars one step above it.
ColorScheme _refineSurfaceHierarchy(ColorScheme s, Brightness brightness) {
  if (brightness == Brightness.dark) {
    return s.copyWith(
      surface: s.surfaceContainerLowest,
      surfaceContainerLow: s.surface,
      surfaceContainer: s.surfaceContainerLow,
      surfaceContainerLowest: Color.lerp(
        s.surfaceContainerLowest,
        Colors.black,
        0.25,
      )!,
    );
  }
  return s.copyWith(surface: const Color(0xFFFFFFFF));
}

ColorScheme _applyPluginTheme(
  ColorScheme base,
  PluginThemeInfo theme,
  Brightness brightness,
) {
  final mode = theme.mode.trim().toLowerCase();
  final expected = brightness == Brightness.dark ? 'dark' : 'light';
  if (mode.isNotEmpty && mode != expected) return base;

  final bgArgb = theme.backgroundArgb;
  final sidebarArgb = theme.sidebarArgb;
  final cardArgb = theme.cardArgb;
  final fgArgb = theme.foregroundArgb;
  final primaryArgb = theme.primaryArgb;
  final primaryFgArgb = theme.primaryForegroundArgb;
  final errArgb = theme.errorArgb;

  final onSurface = fgArgb != null ? Color(fgArgb) : base.onSurface;
  final surface = bgArgb != null ? Color(bgArgb) : base.surface;
  final surfaceLowest = bgArgb != null
      ? (brightness == Brightness.dark
            ? Color.lerp(surface, Colors.black, 0.18)!
            : surface)
      : base.surfaceContainerLowest;
  final surfaceLow = sidebarArgb != null
      ? Color(sidebarArgb)
      : (bgArgb != null
            ? Color.alphaBlend(onSurface.withValues(alpha: 0.04), surface)
            : base.surfaceContainerLow);
  final surfaceContainer = cardArgb != null
      ? Color(cardArgb)
      : (bgArgb != null
            ? Color.alphaBlend(onSurface.withValues(alpha: 0.07), surface)
            : base.surfaceContainer);
  final surfaceHigh = cardArgb != null
      ? Color.alphaBlend(onSurface.withValues(alpha: 0.05), surfaceContainer)
      : (bgArgb != null
            ? Color.alphaBlend(onSurface.withValues(alpha: 0.11), surface)
            : base.surfaceContainerHigh);

  return base.copyWith(
    surface: surface,
    surfaceContainerLowest: surfaceLowest,
    surfaceContainerLow: surfaceLow,
    surfaceContainer: surfaceContainer,
    surfaceContainerHigh: surfaceHigh,
    onSurface: onSurface,
    onSurfaceVariant: fgArgb != null
        ? onSurface.withValues(alpha: 0.72)
        : base.onSurfaceVariant,
    onPrimary: primaryArgb != null && primaryFgArgb != null
        ? Color(primaryFgArgb)
        : base.onPrimary,
    error: errArgb != null ? Color(errArgb) : base.error,
  );
}
