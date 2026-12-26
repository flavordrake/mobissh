// #1346 owner flow on device, through the real UI: a large download started
// in the file browser stays alive and visible while the owner switches to the
// terminal, reopens the browser and closes it with the top-right X; its
// status shows on the session bar; cancel stops it.
//
// Setup (run FIRST): scripts/download-main-thread-1340-setup.sh
// Teardown (always): scripts/download-main-thread-1340-teardown.sh
//
// Screenshots: each SHOT1346_*_WINDOW_OPEN marker holds the screen for
// _shotHold so scripts/emu-shot.sh can capture it.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:mobissh/main.dart' show MobisshApp;
import 'package:mobissh/state/sessions.dart';
import 'package:mobissh/state/transfer_providers.dart';

import 'support/connect_helpers.dart';

const _slice = Duration(milliseconds: 500);
const _shotHold = Duration(seconds: 8);

Future<bool> _pumpUntil(
  WidgetTester tester,
  bool Function() test, {
  int maxSlices = 80,
}) async {
  for (var i = 0; i < maxSlices; i++) {
    await tester.pump(_slice);
    final trust = find.text('Trust + connect');
    if (trust.evaluate().isNotEmpty) {
      await tester.tap(trust.first);
      await tester.pump(const Duration(milliseconds: 300));
    }
    if (test()) return true;
  }
  return false;
}

bool _shown(Key k) => find.byKey(k).evaluate().isNotEmpty;

Future<void> _shot(WidgetTester tester, String name) async {
  debugPrint('SHOT1346_${name}_WINDOW_OPEN');
  final end = DateTime.now().add(_shotHold);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(_slice);
  }
  debugPrint('SHOT1346_${name}_WINDOW_CLOSED');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a download survives switching to the terminal and the browser X, shows '
    'on the session bar, and cancels (#1346)',
    timeout: const Timeout(Duration(minutes: 10)),
    (tester) async {
      FlutterForegroundTask.initCommunicationPort();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MobisshApp(),
        ),
      );
      await tester.pump(const Duration(seconds: 1));

      await adhocPasswordConnect(
        tester,
        host: '127.0.0.1',
        port: '2222',
        user: 'testuser',
        pass: 'testpass',
      );
      expect(
        await _pumpUntil(tester, () => _shown(const Key('session-menu-button'))),
        isTrue,
        reason: 'never reached the terminal screen',
      );
      final entry = container.read(sessionsProvider).active!;
      final out = <int>[];
      final outSub = entry.proxy.output.listen(out.addAll);
      addTearDown(outSub.cancel);

      // Open the browser the way the owner does: session menu, Files.
      await tester.tap(find.byKey(const Key('session-menu-button')));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(find.byKey(Key('session-menu-files-${entry.id}')));
      // The session menu's Files opens at the home directory (~).
      expect(
        await _pumpUntil(tester, () => _shown(const Key('file-entry-big_1340.bin'))),
        isTrue,
        reason: 'big_1340.bin not listed',
      );
      await tester.tap(find.byKey(const Key('file-entry-big_1340.bin')));
      expect(
        await _pumpUntil(
          tester,
          () => _shown(const Key('large-download-confirm-ok')),
        ),
        isTrue,
        reason: 'no large-download confirm',
      );
      await tester.tap(find.byKey(const Key('large-download-confirm-ok')));
      expect(
        await _pumpUntil(
          tester,
          () => _shown(const Key('file-browser-download-progress')),
        ),
        isTrue,
        reason: 'download progress row never showed',
      );
      expect(_shown(const Key('session-bar')), isTrue,
          reason: 'the session bar is not on the browser');
      await _shot(tester, 'BROWSER');

      // Switch to the terminal from the bar's left control.
      await tester.tap(find.byKey(const Key('session-bar-to-terminal')));
      expect(
        await _pumpUntil(
          tester,
          () =>
              !_shown(const Key('file-browser-download-progress')) &&
              _shown(const Key('session-bar-transfer')),
        ),
        isTrue,
        reason: 'terminal bar shows no transfer status after switching',
      );
      const marker = 'MARK1346ECHO';
      entry.proxy.sendInput(Uint8List.fromList(utf8.encode('echo $marker\n')));
      expect(
        await _pumpUntil(
          tester,
          () => utf8.decode(out, allowMalformed: true).contains(marker),
          maxSlices: 10,
        ),
        isTrue,
        reason: 'terminal input got no echo during the download',
      );
      await _shot(tester, 'TERMINAL');

      // Tap the status: back into the SAME transfer.
      await tester.tap(find.byKey(const Key('session-bar-transfer')));
      expect(
        await _pumpUntil(
          tester,
          () => _shown(const Key('file-browser-download-progress')),
        ),
        isTrue,
        reason: 'tapping the bar status did not reopen the running transfer',
      );
      final reqId = container.read(downloadTransferProvider(entry.id))!.requestId;

      // The top-right X closes the browser but keeps the transfer.
      await tester.tap(find.byKey(const Key('file-browser-close-to-terminal')));
      final r0 = container.read(downloadTransferProvider(entry.id))!.received;
      expect(
        await _pumpUntil(
          tester,
          () {
            final t = container.read(downloadTransferProvider(entry.id));
            return t != null &&
                t.requestId == reqId &&
                t.isRunning &&
                t.received > r0 &&
                _shown(const Key('session-bar-transfer'));
          },
          maxSlices: 20,
        ),
        isTrue,
        reason: 'the browser X stopped the transfer',
      );
      await _shot(tester, 'AFTER_X');

      // Cancel from the transfer's own X: status goes away.
      await tester.tap(find.byKey(const Key('session-bar-transfer')));
      expect(
        await _pumpUntil(
          tester,
          () => _shown(const Key('file-browser-download-cancel')),
        ),
        isTrue,
      );
      await tester.tap(find.byKey(const Key('file-browser-download-cancel')));
      expect(
        await _pumpUntil(
          tester,
          () =>
              !_shown(const Key('file-browser-download-progress')) &&
              !_shown(const Key('session-bar-transfer')) &&
              !(container.read(downloadTransferProvider(entry.id))?.isRunning ??
                  false),
          maxSlices: 20,
        ),
        isTrue,
        reason: 'cancel did not end the transfer',
      );
      await _shot(tester, 'CANCELLED');
    },
  );
}
