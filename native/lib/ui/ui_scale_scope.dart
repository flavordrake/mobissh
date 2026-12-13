// #1326: scales all non-terminal UI by the chosen factor, above every route.
// Text via MediaQuery.textScaler (composed with the system text scale), touch
// targets via VisualDensity (-1..+1 across the 85%..115% range). The terminal
// view keeps its own font size: it paints from a glyph atlas sized by
// fontSizeProvider and never reads MediaQuery.textScaler or the density.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/ui_prefs_providers.dart';

class UiScaleScope extends StatelessWidget {
  const UiScaleScope({super.key, required this.scale, required this.child});

  final double scale;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (scale == 1.0) return child;
    final mq = MediaQuery.of(context);
    // The scaler can be non-linear (Android 14); sample it at a typical size.
    final system = mq.textScaler.scale(14) / 14;
    final density = ((scale - 1.0) / 0.15).clamp(-1.0, 1.0);
    final theme = Theme.of(context);
    return MediaQuery(
      data: mq.copyWith(textScaler: TextScaler.linear(system * scale)),
      child: Theme(
        data: theme.copyWith(
          visualDensity: VisualDensity(horizontal: density, vertical: density),
        ),
        child: child,
      ),
    );
  }
}

/// [UiScaleScope] driven by [uiScaleProvider].
class UiScaleFromPrefs extends ConsumerWidget {
  const UiScaleFromPrefs({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      UiScaleScope(scale: ref.watch(uiScaleProvider), child: child);
}
