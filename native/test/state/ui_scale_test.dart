// #1326: the UI scale preference. Steps 85/90/100/115%, default 100%, stored
// as a double under its own key; a stored value that is not a step falls back
// to the default (corrupt-data resilience). Independent of the terminal font.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/state/ui_prefs_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('default is 100% and the steps are 85/90/100/115', () {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    expect(c.read(uiScaleProvider), 1.0);
    expect(kUiScaleSteps, [0.85, 0.90, 1.0, 1.15]);
  });

  test('set persists a step and hydrates on the next start', () async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await c.read(uiScaleProvider.notifier).set(1.15);
    expect(c.read(uiScaleProvider), 1.15);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(uiScalePrefKey), 1.15);

    final c2 = ProviderContainer();
    addTearDown(c2.dispose);
    expect(c2.read(uiScaleProvider), 1.0);
    await _settle();
    expect(c2.read(uiScaleProvider), 1.15);
  });

  test('a stored value that is not a step falls back to the default', () async {
    SharedPreferences.setMockInitialValues({uiScalePrefKey: 3.7});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.read(uiScaleProvider);
    await _settle();
    expect(c.read(uiScaleProvider), 1.0);
  });

  test('a value that is not a step is snapped on set', () async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await c.read(uiScaleProvider.notifier).set(0.86);
    expect(c.read(uiScaleProvider), 0.85);
  });

  test('changing the UI scale never changes the terminal font size', () async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await c.read(fontSizeProvider.notifier).set(17);
    await c.read(uiScaleProvider.notifier).set(0.85);
    await c.read(uiScaleProvider.notifier).set(1.15);
    expect(c.read(fontSizeProvider), 17);
    expect(c.read(sessionFontSizeProvider('s1')), 17);
  });
}
