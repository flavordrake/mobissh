// #1326: the main screens render at the smallest supported viewport (320x600
// logical, a foldable outer display) at both ends of the UI scale range with
// no overflow, and UiScaleScope scales the text of non-terminal UI only by the
// chosen factor.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/services/task_ssh_gateway.dart';
import 'package:mobissh/state/profiles_providers.dart';
import 'package:mobissh/state/session_host_providers.dart';
import 'package:mobissh/state/sessions.dart';
import 'package:mobissh/ssh/ssh_connect_params.dart';
import 'package:mobissh/storage/profiles_store.dart';
import 'package:mobissh/storage/secrets_store.dart';
import 'package:mobissh/ui/connect_form.dart';
import 'package:mobissh/ui/file_browser_screen.dart';
import 'package:mobissh/ui/profile_editor.dart';
import 'package:mobissh/ui/settings_screen.dart';
import 'package:mobissh/ui/ui_scale_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pump(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  void smallScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(320, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Widget scaled(double scale, Widget home) => MaterialApp(
    builder: (context, child) => UiScaleScope(scale: scale, child: child!),
    home: home,
  );

  for (final scale in [0.85, 1.15]) {
    final label = '${(scale * 100).round()}%';

    testWidgets('chooser at $label, 320x600: no overflow', (tester) async {
      smallScreen(tester);
      final store = ProfilesStore();
      await store.save(<SavedProfile>[
        SavedProfile(title: 'Box', host: 'box.example', port: 22, username: 'me'),
      ]);
      final pair = InMemoryGatewayPair();
      addTearDown(() async => pair.dispose());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskSshGatewayProvider.overrideWithValue(pair.uiSide),
            profilesStoreProvider.overrideWithValue(store),
            secretsStoreProvider.overrideWithValue(
              SecretsStore(backend: InMemorySecretsBackend()),
            ),
          ],
          child: scaled(scale, const Scaffold(body: ConnectForm())),
        ),
      );
      await _pump(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('profile editor at $label, 320x600: no overflow', (
      tester,
    ) async {
      smallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            profilesStoreProvider.overrideWithValue(ProfilesStore()),
            secretsStoreProvider.overrideWithValue(
              SecretsStore(backend: InMemorySecretsBackend()),
            ),
          ],
          child: scaled(scale, ProfileEditor(profile: blankProfile())),
        ),
      );
      await _pump(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('settings at $label, 320x600: no overflow', (tester) async {
      smallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          child: scaled(scale, const Scaffold(body: SettingsScreen())),
        ),
      );
      await _pump(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('file browser at $label, 320x600: no overflow', (tester) async {
      smallScreen(tester);
      final pair = InMemoryGatewayPair();
      addTearDown(() async => pair.dispose());
      final container = ProviderContainer(
        overrides: [taskSshGatewayProvider.overrideWithValue(pair.uiSide)],
      );
      addTearDown(container.dispose);
      const params = SshConnectParams(
        host: 'h',
        port: 22,
        username: 'u',
        auth: SshAuth.password('p'),
      );
      final entry = container
          .read(sessionsProvider.notifier)
          .addOrActivate(params);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: scaled(scale, FileBrowserScreen(sessionId: entry.id)),
        ),
      );
      await _pump(tester);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('UiScaleScope multiplies the ambient text scale', (tester) async {
    late double seen;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) =>
            UiScaleScope(scale: 1.15, child: child!),
        home: Builder(
          builder: (context) {
            seen = MediaQuery.textScalerOf(context).scale(10);
            return const SizedBox();
          },
        ),
      ),
    );
    expect(seen, closeTo(11.5, 0.001));
  });
}
