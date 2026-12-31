import 'package:flutter/foundation.dart' show VoidCallback, visibleForTesting;
import 'package:flutter/services.dart';

/// Routes native Windows paste triggers (such as `WM_PASTE` and synthetic
/// `Win+V` clipboard-history `Ctrl+V` injections) to whichever chat composer
/// currently owns input focus.
class NativePasteBridge {
  NativePasteBridge._();

  @visibleForTesting
  static const MethodChannel channel = MethodChannel('agy_client/paste');

  static final List<bool Function()> _handlers = [];
  static bool _installed = false;

  static VoidCallback register(bool Function() onPaste) {
    _handlers
      ..remove(onPaste)
      ..add(onPaste);
    if (!_installed) {
      _installed = true;
      channel.setMethodCallHandler(_handleCall);
    }
    return () {
      _handlers.remove(onPaste);
      if (_handlers.isEmpty && _installed) {
        _installed = false;
        channel.setMethodCallHandler(null);
      }
    };
  }

  static Future<void> _handleCall(MethodCall call) async {
    if (call.method != 'onNativePaste') return;
    for (var i = _handlers.length - 1; i >= 0; i--) {
      if (_handlers[i]()) {
        return;
      }
    }
  }
}

bool isImeComposing(TextEditingValue value) =>
    value.isComposingRangeValid && !value.composing.isCollapsed;

bool _matchesChatSendShortcut(KeyEvent event, String sendKeyMode) {
  if (event.logicalKey != LogicalKeyboardKey.enter &&
      event.logicalKey != LogicalKeyboardKey.numpadEnter) {
    return false;
  }
  final keyboard = HardwareKeyboard.instance;
  return !keyboard.isShiftPressed &&
      (sendKeyMode != 'ctrl_enter' ||
          keyboard.isControlPressed ||
          keyboard.isMetaPressed);
}

bool isChatSendKey(
  KeyEvent event,
  String sendKeyMode, {
  TextEditingValue? value,
  bool isComposing = false,
}) {
  if (isComposing || (value != null && isImeComposing(value))) {
    return false;
  }
  return event is KeyDownEvent && _matchesChatSendShortcut(event, sendKeyMode);
}

bool isChatSendKeyRepeat(
  KeyEvent event,
  String sendKeyMode, {
  TextEditingValue? value,
  bool isComposing = false,
}) {
  if (isComposing || (value != null && isImeComposing(value))) {
    return false;
  }
  return event is KeyRepeatEvent &&
      _matchesChatSendShortcut(event, sendKeyMode);
}
