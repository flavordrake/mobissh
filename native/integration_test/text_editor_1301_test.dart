// On-emulator TEXT VIEWER EDIT: a .json and a .conf are edited and saved over
// real SFTP, and the server's bytes are byte-exact (#1301).
//
// Setup (run FIRST): scripts/text-editor-1301-setup.sh
//
// #1301 (owner P0): the generic text viewer was read-only, so JSON/CSV/YAML/
// conf could not be edited. It now shares the markdown viewer's edit/save flow
// and #1227 integrity guard. This drives the REAL app, task isolate and IPC
// against the real test-sshd; the expected bytes are computed here
// independently of the app's read path.
//
//   data.json   '{"name": "café ✓ 日本語 🎉", "n": [1, 2, 3]}\n'  (LF, multibyte)
//   server.conf "# server 1301\r\nlisten 8080;\r\nname café;\r\n"   (CRLF)
//
// Each file: open (routes to the text viewer), Edit is ENABLED, the editor
// holds exactly the decoded text, append a line, Save, then download the file
// and compare against original + appended.
//
// Network: scripts/native-connect-test.sh sets up
//   emulator 127.0.0.1:2222 → (adb reverse → socat) → test-sshd:22

@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:mobissh/main.dart' show MobisshApp;
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/ssh/ssh_session.dart' show SshSessionState;
import 'package:mobissh/state/sessions.dart';
import 'package:mobissh/ui/file_browser_screen.dart';
import 'package:mobissh/ui/text_file_viewer.dart';

import 'support/connect_helpers.dart';

const _slice = Duration(milliseconds: 500);
const _root = '/home/testuser/edit_1301';

/// Recipes shared with scripts/text-editor-1301-setup.sh.
const _jsonDoc = '{"name": "café ✓ 日本語 🎉", "n": [1, 2, 3]}\n';
const _confDoc = '# server 1301\r\nlisten 8080;\r\nname café;\r\n';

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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'text viewer edits and saves a .json and a .conf byte-exact (#1301)',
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
        await _pumpUntil(
          tester,
          () => find
              .byKey(const Key('session-menu-button'))
              .evaluate()
              .isNotEmpty,
        ),
        isTrue,
        reason: 'never reached the terminal screen',
      );
      final entry = container.read(sessionsProvider).active;
      expect(entry, isNotNull, reason: 'no active session after connect');
      expect(entry!.proxy.data.state, SshSessionState.connected);

      final local = await Directory.systemTemp.createTemp('edit_1301_');
      addTearDown(() async {
        if (await local.exists()) await local.delete(recursive: true);
      });

      var seq = 0;
      Future<Uint8List> download(String remote) async {
        final id = 'it1301#dlf${seq++}';
        final file = File('${local.path}/$id.bin'.replaceAll('#', '_'));
        SftpDownloadDoneEvent? done;
        SftpErrorEvent? err;
        final sub = entry.proxy.sftpEvents.listen((e) {
          if (e is SftpDownloadDoneEvent && e.requestId == id) done = e;
          if (e is SftpErrorEvent && e.requestId == id) err = e;
        });
        entry.proxy.sftpDownloadFile(
          requestId: id,
          remotePath: remote,
          localPath: file.path,
        );
        final settled = await _pumpUntil(
          tester,
          () => done != null || err != null,
          maxSlices: 240,
        );
        await sub.cancel();
        expect(settled, isTrue, reason: 'download of $remote never settled');
        expect(err, isNull, reason: 'download errored: ${err?.message}');
        return file.readAsBytes();
      }

      final ctx = tester.element(find.byKey(const Key('session-menu-button')));
      unawaited(
        Navigator.of(ctx).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                FileBrowserScreen(sessionId: entry.id, initialPath: _root),
          ),
        ),
      );

      for (final (name, original) in const [
        ('data.json', _jsonDoc),
        ('server.conf', _confDoc),
      ]) {
        expect(
          await _pumpUntil(
            tester,
            () => find.byKey(Key('file-entry-$name')).evaluate().isNotEmpty,
          ),
          isTrue,
          reason: '$name not listed in the file browser',
        );
        await tester.tap(find.byKey(Key('file-entry-$name')));
        expect(
          await _pumpUntil(
            tester,
            () =>
                find.byType(TextFileViewerScreen).evaluate().isNotEmpty &&
                find.byKey(const Key('text-edit-toggle')).evaluate().isNotEmpty,
            maxSlices: 240,
          ),
          isTrue,
          reason: 'text viewer never finished loading $name',
        );
        expect(
          tester
              .widget<IconButton>(find.byKey(const Key('text-edit-toggle')))
              .onPressed,
          isNotNull,
          reason: '$name Edit must be enabled',
        );

        await tester.tap(find.byKey(const Key('text-edit-toggle')));
        await tester.pump(const Duration(milliseconds: 500));
        final editor = find.byKey(const Key('text-viewer-editor'));
        expect(editor, findsOneWidget, reason: '$name edit mode never opened');
        final loaded = tester.widget<TextField>(editor).controller!.text;
        expect(
          utf8.encode(loaded),
          utf8.encode(original),
          reason: '$name editor text differs from the server bytes',
        );

        const appended = 'appended 1301 ✓ 🎉\r\n';
        await tester.enterText(editor, '$loaded$appended');
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byKey(const Key('text-viewer-save')));
        expect(
          await _pumpUntil(
            tester,
            () =>
                find.byKey(const Key('text-viewer-editor')).evaluate().isEmpty ||
                find
                    .byKey(const Key('text-viewer-save-error'))
                    .evaluate()
                    .isNotEmpty,
            maxSlices: 240,
          ),
          isTrue,
          reason: '$name Save never settled',
        );
        expect(
          find.byKey(const Key('text-viewer-save-error')),
          findsNothing,
          reason: '$name Save reported an error',
        );

        expect(
          await download('$_root/$name'),
          utf8.encode('$original$appended'),
          reason: '$name server bytes != original + appended',
        );

        await tester.pageBack();
        await tester.pump(const Duration(milliseconds: 500));
      }

      final notifier = container.read(sessionsProvider.notifier);
      for (final id in container
          .read(sessionsProvider)
          .entries
          .map((e) => e.id)
          .toList(growable: false)) {
        notifier.close(id);
      }
      await _pumpUntil(
        tester,
        () => container.read(sessionsProvider).entries.isEmpty,
        maxSlices: 20,
      );
    },
  );
}
