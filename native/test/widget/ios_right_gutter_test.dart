// #1334: iPhone Duo right-gutter column. A Hide keyboard control laid in the
// right safe-area band, shown only on iOS, only when the right inset can hold
// a 44 pt target, and only while the keyboard is up. It reuses the keybar's
// keyboardHideProvider (#1326), no second dismiss path.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/platform/desktop.dart';
import 'package:mobissh/state/input_mode_reset_provider.dart';
import 'package:mobissh/ui/ios_right_gutter.dart';

const _size = Size(400, 800);

Future<ProviderContainer> _pump(
  WidgetTester tester, {
  required double right,
  required double keyboard,
  bool ios = true,
}) async {
  tester.view.physicalSize = _size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final container = ProviderContainer(
    overrides: [isIOSProvider.overrideWithValue(ios)],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: _size,
            padding: EdgeInsets.only(top: 50, right: right),
            viewPadding: EdgeInsets.only(top: 50, right: right),
            viewInsets: EdgeInsets.only(bottom: keyboard),
          ),
          // Same shape as TerminalScreen: capture the outer MediaQuery above
          // the Scaffold, re-supply it to the gutter inside the body.
          child: Builder(
            builder: (outer) {
              final mq = MediaQuery.of(outer);
              return Scaffold(
                body: Stack(
                  children: [
                    MediaQuery(
                      data: mq,
                      child: const IosRightGutter(sessionId: 's1'),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    ),
  );
  return container;
}

void main() {
  final button = find.byKey(const Key('gutter-hide-keyboard'));

  testWidgets('no right inset: no column', (tester) async {
    await _pump(tester, right: 0, keyboard: 300);
    expect(button, findsNothing);
  });

  testWidgets('right inset below a tap target: no column', (tester) async {
    await _pump(tester, right: 30, keyboard: 300);
    expect(button, findsNothing);
  });

  testWidgets('band 75 + keyboard up: button in the band, tap hides', (
    tester,
  ) async {
    final c = await _pump(tester, right: 75, keyboard: 300);
    expect(button, findsOneWidget);
    expect(find.byTooltip('Hide keyboard'), findsOneWidget);
    final band = Rect.fromLTWH(_size.width - 75, 0, 75, _size.height);
    expect(band.contains(tester.getCenter(button)), isTrue);
    expect(c.read(keyboardHideProvider), isEmpty);
    await tester.tap(button);
    expect(c.read(keyboardHideProvider)['s1'], 1);
  });

  testWidgets('keyboard down: hidden', (tester) async {
    await _pump(tester, right: 75, keyboard: 0);
    expect(button, findsNothing);
  });

  testWidgets('android: hidden', (tester) async {
    await _pump(tester, right: 75, keyboard: 300, ios: false);
    expect(button, findsNothing);
  });
}
