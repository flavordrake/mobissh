// #1334: side column in the right safe-area band (iPhone Duo outer display).
// The band is read from the right inset, never a device model: where iOS
// reserves a side band wide enough for a tap target, controls go there and
// the content is already offset by SafeArea. First control: Hide keyboard,
// bottom of the band while the keyboard is up. It routes through the same
// keyboardHideProvider as the keybar key (#1326), no second dismiss path.
//
// Must be built with the OUTER MediaQuery (above the Scaffold/SafeArea):
// inside the body the right inset is consumed and the keyboard inset removed.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../platform/desktop.dart';
import '../state/input_mode_reset_provider.dart';

/// Smallest right inset that can hold a tap target (44 pt, Apple HIG).
const double kGutterMinBand = 44;

/// Gap kept below the top inset (status area) and above the keyboard.
const double kGutterMargin = 8;

class IosRightGutter extends ConsumerWidget {
  const IosRightGutter({super.key, required this.sessionId});

  final String sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pad = MediaQuery.viewPaddingOf(context);
    final keyboardUp = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (!ref.watch(isIOSProvider) || pad.right < kGutterMinBand || !keyboardUp) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: EdgeInsets.only(
        top: pad.top + kGutterMargin,
        // The body is already resized above the keyboard.
        bottom: kGutterMargin,
      ),
      child: Align(
        alignment: Alignment.bottomRight,
        child: SizedBox(
          width: pad.right,
          child: IconButton(
            key: const Key('gutter-hide-keyboard'),
            icon: const Icon(Icons.keyboard_hide_outlined),
            tooltip: 'Hide keyboard',
            onPressed: () =>
                ref.read(keyboardHideProvider.notifier).requestHide(sessionId),
          ),
        ),
      ),
    );
  }
}
