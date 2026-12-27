import '../../l10n/strings.dart';
import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// A normal dialog, but its caller can dispose controllers when this returns.
/// Navigator.pop completes the route result before the exit animation finishes.
Future<T?> showManagedDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<T>(
    context: context,
    builder: builder,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    barrierDismissible: barrierDismissible,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
  );
  final result = await navigator.push(route);
  await route.completed;
  return result;
}

final _poppedRoutes = Expando<bool>('poppedDialogRoutes');

/// Pops [context]'s enclosing route at most once while it is still current,
/// preventing double-pop crashes from same-frame taps or Enter + click races.
void popRouteOnce<T>(BuildContext context, [T? result]) {
  if (!context.mounted) return;
  final route = ModalRoute.of(context);
  if (route == null || !route.isCurrent || _poppedRoutes[route] == true) {
    return;
  }
  _poppedRoutes[route] = true;
  Navigator.of(context).pop<T>(result);
}

final _destructiveDialogOpen = Expando<bool>();

/// Keeps one confirmation open per navigator until its action finishes.
Future<bool> showDestructiveActionDialog({
  required BuildContext context,
  required String title,
  required String target,
  required String actionLabel,
  required Future<bool> Function() onConfirm,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  if (_destructiveDialogOpen[navigator] == true) return false;
  _destructiveDialogOpen[navigator] = true;

  final operationFinished = Completer<void>();
  var busy = false;
  try {
    final result = await showManagedDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) {
          final scheme = Theme.of(context).colorScheme;
          final route = ModalRoute.of<bool>(context)!;

          void cancel() {
            if (!busy && route.isCurrent) navigator.pop(false);
          }

          Future<void> confirm() async {
            if (busy || !route.isCurrent) return;
            setState(() => busy = true);
            var confirmed = false;
            try {
              confirmed = await onConfirm();
            } finally {
              operationFinished.complete();
              if (context.mounted && route.isActive) {
                if (route.isCurrent) {
                  navigator.pop(confirmed);
                } else {
                  navigator.removeRoute(route, confirmed);
                }
              }
            }
          }

          return PopScope(
            canPop: !busy,
            child: AlertDialog(
              scrollable: true,
              title: Text(title),
              content: Text(target),
              actions: [
                TextButton(
                  autofocus: true,
                  onPressed: busy ? null : cancel,
                  child: Text(context.tr('Cancel')),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  onPressed: busy ? null : confirm,
                  child: Text(busy ? context.tr('Working…') : actionLabel),
                ),
              ],
            ),
          );
        },
      ),
    );
    return result ?? false;
  } finally {
    if (busy) await operationFinished.future;
    _destructiveDialogOpen[navigator] = null;
  }
}
