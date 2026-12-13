// #1326: one shared clear (x) button on every single-line text field, plus the
// keyboard-dismiss affordances (tap-outside, hide-keyboard control).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/state/profiles_providers.dart';
import 'package:mobissh/storage/profiles_store.dart';
import 'package:mobissh/storage/secrets_store.dart';
import 'package:mobissh/ui/clearable_text_field.dart';
import 'package:mobissh/ui/keyboard_dismiss.dart';
import 'package:mobissh/ui/profile_editor.dart';
import 'package:mobissh/ui/revealable_field.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget host(Widget body) => MaterialApp(home: Scaffold(body: body));

  const clearKey = Key('f-clear');

  testWidgets('clear button is hidden when empty, shown with text', (
    tester,
  ) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      host(
        ClearableTextField(
          fieldKey: const Key('f'),
          controller: ctrl,
          decoration: const InputDecoration(labelText: 'Name'),
        ),
      ),
    );
    expect(find.byKey(clearKey), findsNothing);

    await tester.enterText(find.byKey(const Key('f')), 'abc');
    await tester.pump();
    expect(find.byKey(clearKey), findsOneWidget);

    ctrl.text = '';
    await tester.pump();
    expect(find.byKey(clearKey), findsNothing);
  });

  testWidgets('tapping clear empties the field, keeps focus, fires onChanged', (
    tester,
  ) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);
    final changes = <String>[];
    await tester.pumpWidget(
      host(
        ClearableTextField(
          fieldKey: const Key('f'),
          controller: ctrl,
          decoration: const InputDecoration(labelText: 'Name'),
          onChanged: changes.add,
        ),
      ),
    );
    await tester.enterText(find.byKey(const Key('f')), 'abc');
    await tester.pump();
    await tester.tap(find.byKey(clearKey));
    await tester.pump();

    expect(ctrl.text, isEmpty);
    expect(find.byKey(clearKey), findsNothing);
    expect(changes.last, '');
    final field = tester.widget<TextField>(find.byKey(const Key('f')));
    expect(field.focusNode?.hasFocus ?? false, isTrue);
  });

  testWidgets('profile editor host field carries the clear button', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          profilesStoreProvider.overrideWithValue(ProfilesStore()),
          secretsStoreProvider.overrideWithValue(
            SecretsStore(backend: InMemorySecretsBackend()),
          ),
        ],
        child: MaterialApp(home: ProfileEditor(profile: blankProfile())),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('profile-editor-host-clear')), findsNothing);
    await tester.enterText(
      find.byKey(const Key('profile-editor-host')),
      'box.example',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('profile-editor-host-clear')));
    await tester.pump();
    final field = tester.widget<TextField>(
      find.byKey(const Key('profile-editor-host')),
    );
    expect(field.controller?.text, isEmpty);
  });

  testWidgets('password field keeps the eye and gains a clear button', (
    tester,
  ) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      host(
        RevealableTextField(
          fieldKeyName: 'pw',
          controller: ctrl,
          labelText: 'Password',
        ),
      ),
    );
    expect(find.byKey(const Key('pw-clear')), findsNothing);
    await tester.enterText(find.byKey(const Key('pw')), 'secret');
    await tester.pump();
    expect(find.byKey(const Key('pw-reveal')), findsOneWidget);
    await tester.tap(find.byKey(const Key('pw-clear')));
    await tester.pump();
    expect(ctrl.text, isEmpty);
  });

  testWidgets('tap outside a field unfocuses it', (tester) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      host(
        DismissKeyboardOnTap(
          child: Column(
            children: [
              ClearableTextField(
                fieldKey: const Key('f'),
                controller: ctrl,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              const Expanded(
                child: ColoredBox(key: Key('blank'), color: Colors.transparent),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('f')));
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.hasPrimaryFocus, isTrue);
    expect(tester.testTextInput.isVisible, isTrue);

    await tester.tap(find.byKey(const Key('blank')));
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse);
  });

  testWidgets('hide-keyboard button shows only with the keyboard up and '
      'unfocuses', (tester) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);
    Widget app(double inset) => MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          viewInsets: EdgeInsets.only(bottom: inset),
        ),
        child: child!,
      ),
      home: Scaffold(
        appBar: AppBar(actions: const [HideKeyboardButton()]),
        body: ClearableTextField(
          fieldKey: const Key('f'),
          controller: ctrl,
          decoration: const InputDecoration(labelText: 'Name'),
        ),
      ),
    );
    await tester.pumpWidget(app(0));
    expect(find.byKey(const Key('hide-keyboard')), findsNothing);

    await tester.pumpWidget(app(300));
    await tester.tap(find.byKey(const Key('f')));
    await tester.pump();
    expect(find.byKey(const Key('hide-keyboard')), findsOneWidget);
    await tester.tap(find.byKey(const Key('hide-keyboard')));
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse);
  });
}
