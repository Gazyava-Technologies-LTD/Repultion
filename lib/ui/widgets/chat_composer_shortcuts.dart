import 'package:flutter/services.dart';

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
