import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';

abstract final class ExpressiveShape {
  static const double none = 0;
  static const double extraSmall = 4;
  static const double small = 8;
  static const double medium = 12;
  static const double large = 16;
  static const double largeIncreased = 20;
  static const double extraLarge = 28;
  static const double extraLargeIncreased = 32;
  static const double extraExtraLarge = 48;
  static const double full = 9999;
  static const double _renderedFull = 999;

  static BorderRadius radius(double corner) =>
      BorderRadius.circular(corner == full ? _renderedFull : corner);

  static RoundedRectangleBorder border(double corner) =>
      RoundedRectangleBorder(borderRadius: radius(corner));
}

abstract final class ExpressiveSpacing {
  static const double none = 0;
  static const double hairline = 2;
  static const double extraSmall = 4;
  static const double small = 8;
  static const double medium = 12;
  static const double large = 16;
  static const double largeIncreased = 20;
  static const double extraLarge = 24;
  static const double extraLargeIncreased = 32;
  static const double extraExtraLarge = 48;
}

abstract final class ExpressiveIconSize {
  static const double inline = 16;
  static const double small = 18;
  static const double medium = 20;
  static const double large = 24;
  static const double extraLarge = 40;
}

enum ExpressiveAccent {
  primary,
  secondary,
  tertiary;

  Color container(ColorScheme scheme) => switch (this) {
    ExpressiveAccent.primary => scheme.primaryContainer,
    ExpressiveAccent.secondary => scheme.secondaryContainer,
    ExpressiveAccent.tertiary => scheme.tertiaryContainer,
  };

  Color onContainer(ColorScheme scheme) => switch (this) {
    ExpressiveAccent.primary => scheme.onPrimaryContainer,
    ExpressiveAccent.secondary => scheme.onSecondaryContainer,
    ExpressiveAccent.tertiary => scheme.onTertiaryContainer,
  };
}

abstract final class ExpressiveMotion {
  static const durationSnappy = Duration(milliseconds: 110);
  static const durationFast = Duration(milliseconds: 150);
  static const durationDefault = Duration(milliseconds: 220);
  static const durationSlow = Duration(milliseconds: 320);

  static const emphasized = Cubic(0.2, 0.0, 0.0, 1.0);
  static const emphasizedDecelerate = Cubic(0.05, 0.7, 0.1, 1.0);
  static const emphasizedAccelerate = Cubic(0.3, 0.0, 0.8, 0.15);

  /// M3 Expressive spatial spring for sliding indicators and toggles.
  /// Driven by vsync ticks so it stays silky at 120Hz/180Hz/240Hz+ and
  /// preserves momentum across rapid clicks while settling crisply.
  static const springSpatialFast = SpringDescription(
    mass: 1.0,
    stiffness: 680.0,
    damping: 44.0,
  );

  /// Critically-damped spring for smooth non-bouncy transitions (charts/panels).
  static const springEffects = SpringDescription(
    mass: 1.0,
    stiffness: 720.0,
    damping: 54.0,
  );
}

abstract final class AgyStatusColors {
  static const _green = Color(0xFF6BAF92);
  static const _orange = Color(0xFFC49060);

  static Color positive(BuildContext context) =>
      _green.harmonizeWith(Theme.of(context).colorScheme.primary);

  static Color warning(BuildContext context) =>
      _orange.harmonizeWith(Theme.of(context).colorScheme.primary);
}
