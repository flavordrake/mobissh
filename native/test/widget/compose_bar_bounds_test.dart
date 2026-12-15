// #1335: the compose panel must never grow past the space actually available
// (screen minus top inset, keyboard and bottom chrome); long text scrolls
// inside the field instead.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/ui/compose_bar.dart';
import 'package:xterm/xterm.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final longText = List.generate(
    40,
    (i) => 'line $i /usr/bin/python3 /workspace/rh-worktrees/scripts/x.py',
  ).join('\n');

  // Mirrors terminal_screen: Scaffold (shrinks for the keyboard) > SafeArea >
  // Stack > ComposeBar, with bottom chrome of [reserve] px.
  Future<void> pump(
    WidgetTester tester, {
    required Size size,
    required double topPad,
    required double keyboard,
    double reserve = 100,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.padding = FakeViewPadding(top: topPad);
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(tester.view.reset);
    final c = ProviderContainer();
    // Unmount before the container is disposed (tearDown runs LIFO).
    addTearDown(c.dispose);
    addTearDown(() => tester.pumpWidget(const SizedBox()));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: SafeArea(
              child: Stack(
                children: [
                  ComposeBar(
                    terminal: Terminal(),
                    sessionId: 's',
                    onClose: () {},
                    bottomReserve: reserve,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('small screen + keyboard: panel stays inside the visible area', (
    tester,
  ) async {
    await pump(
      tester,
      size: const Size(466, 678),
      topPad: 59,
      keyboard: 300,
    );
    await tester.showKeyboard(find.byKey(const Key('compose-bar-input')));
    await tester.enterText(
      find.byKey(const Key('compose-bar-input')),
      longText,
    );
    await tester.pump(const Duration(milliseconds: 300));

    final rect = tester.getRect(find.byKey(const Key('compose-bar')));
    expect(rect.top, greaterThanOrEqualTo(59));
    expect(rect.bottom, lessThanOrEqualTo(678 - 300));
    // Controls stay reachable.
    final submit = tester.getRect(find.byKey(const Key('compose-bar-submit')));
    expect(submit.bottom, lessThanOrEqualTo(678 - 300));
    expect(submit.top, greaterThanOrEqualTo(59));
    // The text overflows INTO the field's own scroll extent.
    final editable = tester.state<EditableTextState>(
      find.descendant(
        of: find.byKey(const Key('compose-bar-input')),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.renderEditable.maxScrollExtent, greaterThan(0));
    // Field viewport stays inside the panel (the text scrolls within it).
    final field = tester.getRect(find.byKey(const Key('compose-bar-input')));
    expect(field.top, greaterThanOrEqualTo(rect.top));
    expect(field.bottom, lessThanOrEqualTo(rect.bottom));
  });

  testWidgets('normal phone: panel keeps its designed 352px height', (
    tester,
  ) async {
    await pump(
      tester,
      size: const Size(400, 900),
      topPad: 24,
      keyboard: 0,
    );
    final rect = tester.getRect(find.byKey(const Key('compose-bar')));
    expect(rect.height, 352);
  });
}
