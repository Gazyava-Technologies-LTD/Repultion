import 'package:material_ui/material_ui.dart';

Color diffAddedForeground(Brightness brightness) =>
    brightness == Brightness.dark
        ? const Color(0xFF91DAA3)
        : const Color(0xFF136332);

Color diffRemovedForeground(Brightness brightness) =>
    brightness == Brightness.dark
        ? const Color(0xFFFFB4AB)
        : const Color(0xFFA82329);

Color addedDiffBackground(ColorScheme scheme) =>
    scheme.brightness == Brightness.dark
        ? Color.alphaBlend(
            const Color(0xFF1D4D2E).withValues(alpha: 0.45),
            scheme.surface,
          )
        : const Color(0xFFDCFCE7);

Color removedDiffBackground(ColorScheme scheme) =>
    scheme.brightness == Brightness.dark
        ? Color.alphaBlend(
            const Color(0xFF5F1E24).withValues(alpha: 0.45),
            scheme.surface,
          )
        : const Color(0xFFFEE2E2);
