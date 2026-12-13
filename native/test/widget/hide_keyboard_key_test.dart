// #1326: keybar hide-keyboard key. Out-of-band (no byte to the remote), a
// monochrome icon, routed per session through keyboardHideProvider, and
// present in the settings UI-scale control.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/state/input_mode_reset_provider.dart';
import 'package:mobissh/state/ui_prefs_providers.dart';
import 'package:mobissh/ui/keybar.dart';
import 'package:mobissh/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('keybar has an out-of-band hide-keyboard key before the ctrl group', () {
    final key = kDefaultKeybarKeys.firstWhere(
      (k) => k.id == 'keyHideKeyboard',
      orElse: () => throw StateError('keyHideKeyboard missing'),
    );
    expect(key.sequence, isEmpty);
    expect(key.icon, Icons.keyboard_hide_outlined);
    final ids = kDefaultKeybarKeys.map((k) => k.id).toList();
    expect(ids.indexOf('keyHideKeyboard'), lessThan(ids.indexOf('keyCtrlC')));
  });

  test('keyboardHideProvider bumps only the requested session', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    expect(c.read(keyboardHideProvider), isEmpty);
    c.read(keyboardHideProvider.notifier).requestHide('s1');
    c.read(keyboardHideProvider.notifier).requestHide('s1');
    expect(c.read(keyboardHideProvider)['s1'], 2);
    expect(c.read(keyboardHideProvider)['s2'], isNull);
  });

  testWidgets('settings has a UI scale control that persists a step', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: SettingsScreen())),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byKey(const Key('ui-scale-115')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(container.read(uiScaleProvider), 1.15);
  });
}
