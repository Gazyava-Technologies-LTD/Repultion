import 'package:flutter/foundation.dart';

import 'session.dart';

/// Routes pane updates independently of shell and whole-application listeners.
abstract class ControllerNotifications extends ChangeNotifier {
  final ChangeNotifier _shellChanges = ChangeNotifier();
  final ChangeNotifier cacheEvictionSignal = ChangeNotifier();

  final _sliceChanges = {
    for (final slice in ChangeSlice.values) slice: ChangeNotifier(),
  };

  String? _notifiedError;

  Listenable get serverChanges => _sliceChanges[ChangeSlice.server]!;

  Listenable get settingsChanges => _sliceChanges[ChangeSlice.settings]!;

  Listenable get conversationChanges =>
      _sliceChanges[ChangeSlice.conversation]!;

  Listenable get mainConversationChanges =>
      _sliceChanges[ChangeSlice.mainConversation]!;

  Listenable get splitConversationChanges =>
      _sliceChanges[ChangeSlice.splitConversation]!;

  Listenable get workspaceChanges => _sliceChanges[ChangeSlice.workspace]!;

  Listenable get terminalChanges => _sliceChanges[ChangeSlice.terminal]!;

  Listenable get extensionsChanges => _sliceChanges[ChangeSlice.extensions]!;

  Listenable get sidebarChanges => _sliceChanges[ChangeSlice.sidebar]!;

  Listenable get voiceChanges => _sliceChanges[ChangeSlice.voice]!;

  Listenable get shellChanges => _shellChanges;

  @protected
  void notifySlices(
    Set<ChangeSlice> slices, {
    required bool shellVisible,
    required String? lastError,
  }) {
    if (slices.contains(ChangeSlice.mainConversation) ||
        slices.contains(ChangeSlice.splitConversation)) {
      slices.add(ChangeSlice.conversation);
    }
    // Errors can surface during an operation that also changes a pane.
    final errorChanged = _notifiedError != lastError;
    _notifiedError = lastError;
    final notifyShell =
        shellVisible ||
        errorChanged ||
        slices.contains(ChangeSlice.server) ||
        slices.contains(ChangeSlice.settings) ||
        slices.contains(ChangeSlice.sidebar);
    for (final slice in slices) {
      _sliceChanges[slice]!.notifyListeners();
    }
    if (notifyShell) _shellChanges.notifyListeners();
    if (notifyShell ||
        slices.any(
          (slice) => switch (slice) {
            ChangeSlice.conversation ||
            ChangeSlice.mainConversation ||
            ChangeSlice.splitConversation ||
            ChangeSlice.voice ||
            ChangeSlice.draft => false,
            _ => true,
          },
        )) {
      super.notifyListeners();
    }
  }

  @override
  void dispose() {
    _shellChanges.dispose();
    cacheEvictionSignal.dispose();
    for (final notifier in _sliceChanges.values) {
      notifier.dispose();
    }
    super.dispose();
  }
}
