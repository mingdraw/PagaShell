import 'package:flutter/widgets.dart';

class const CustomKeyboardListener({
  super.key,
  required final Widget child,
  required final FocusNode focusNode,
  final bool autofocus = false,
  required final void Function(String) onInsert,
  required final void Function(String?) onComposing,
  required final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent,
}) extends StatelessWidget {
  KeyEventResult _onKeyEvent(FocusNode focusNode, KeyEvent keyEvent) {
    // First try to handle the key event directly.
    final handled = onKeyEvent(focusNode, keyEvent);
    if (handled == KeyEventResult.ignored) {
      // If it was not handled, but the key corresponds to a character,
      // insert the character.
      if (keyEvent.character != null && keyEvent.character != '') {
        onInsert(keyEvent.character!);
        return KeyEventResult.handled;
      }
    }
    return handled;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: focusNode,
      autofocus: autofocus,
      onKeyEvent: _onKeyEvent,
      child: child,
    );
  }
}
