// #1326: dismissing the soft keyboard on form screens. [DismissKeyboardOnTap]
// unfocuses on a tap that lands on nothing interactive (buttons and fields win
// the tap first). [HideKeyboardButton] is the toolbar action, visible only
// while the keyboard covers content. Both unfocus the primary focus, which
// closes the IME. The terminal is NOT wrapped: its focus model is separate
// (the keybar key routes through the terminal controller instead).

import 'package:flutter/material.dart';

void _unfocus() => FocusManager.instance.primaryFocus?.unfocus();

class DismissKeyboardOnTap extends StatelessWidget {
  const DismissKeyboardOnTap({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.translucent,
    onTap: _unfocus,
    child: child,
  );
}

class HideKeyboardButton extends StatelessWidget {
  const HideKeyboardButton({super.key});

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.viewInsetsOf(context).bottom <= 0) {
      return const SizedBox.shrink();
    }
    return IconButton(
      key: const Key('hide-keyboard'),
      icon: const Icon(Icons.keyboard_hide_outlined),
      tooltip: 'Hide keyboard',
      onPressed: _unfocus,
    );
  }
}
