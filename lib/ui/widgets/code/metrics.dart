import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../theme.dart' show kCodeFontFamily;

const codeHeight = 1.45;

double codeLineHeight(BuildContext context, double fontSize) =>
    (MediaQuery.textScalerOf(context).scale(fontSize) * codeHeight).ceilToDouble();

double diffSignWidth(BuildContext context, double fontSize) =>
    math.max(20, MediaQuery.textScalerOf(context).scale(fontSize - 1) * 0.65 + 4);

// The monospace gutter must fit the largest possible line number at the
// current text scale. Measure once for the viewer, never per visible line.
double lineNumberWidth(BuildContext context, int count, double fontSize) {
  final width = TextPainter.computeWidth(
    text: TextSpan(
      text: count.toString(),
      style: TextStyle(fontFamily: kCodeFontFamily, fontSize: fontSize),
    ),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  );
  return math.max(38, width.ceilToDouble() + 6);
}
