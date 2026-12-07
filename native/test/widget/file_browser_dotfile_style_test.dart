// Dotfile row styling (#1295 part 2).
//
// Dotfiles and dot-directories render with a dimmed, theme-derived name colour
// and a monochrome icon (gear for files, outlined folder for directories);
// regular rows keep the default look. The semantics label stays the filename.

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/services/session_host.dart';
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/services/task_ssh_gateway.dart';
import 'package:mobissh/ssh/sftp_session.dart';
import 'package:mobissh/ssh/ssh_connect_params.dart';
import 'package:mobissh/ssh/ssh_session.dart';
import 'package:mobissh/state/session_host_providers.dart';
import 'package:mobissh/state/sessions.dart';
import 'package:mobissh/ui/file_browser_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

SshSessionController _stubControllerFactory() {
  return SshSessionController(
    socketOpener: (host, port, {timeout}) => Completer<SSHSocket>().future,
  );
}

class _ScriptedSftpSession implements SftpSession {
  _ScriptedSftpSession(this._byPath);
  final Map<String, List<SftpEntry>> _byPath;

  @override
  Future<List<SftpEntry>> list(String path) async => _byPath[path] ?? const [];
  @override
  Future<int?> sizeOf(String path) async => 0;
  @override
  Future<int> download(
    String path, {
    required void Function(Uint8List chunk, int offset) onChunk,
    int chunkSize = 64 * 1024,
  }) async => 0;
  @override
  Future<int> upload(String path, Uint8List bytes) async => bytes.length;
  @override
  Future<int> uploadFile(
    String localPath,
    String remotePath, {
    required void Function(int sent, int total) onProgress,
    int chunkSize = 64 * 1024,
  }) async {
    onProgress(0, 0);
    return 0;
  }

  @override
  Future<int> downloadFile(
    String remotePath,
    String localPath, {
    required void Function(int done, int total) onProgress,
    int chunkSize = 64 * 1024,
  }) async {
    onProgress(0, 0);
    return 0;
  }

  // #1133 widened the SftpSession seam with mkdir; this fake doesn't
  // exercise directory creation.
  @override
  Future<void> mkdir(String path) async {}

  // #1222 widened the SftpSession seam with createFile; unused here.
  @override
  Future<void> createFile(String path) async {}

  @override
  Future<void> close() async {}
}

Future<void> _pump(WidgetTester tester, {int count = 14}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

final Map<String, List<SftpEntry>> _tree = {
  '/': [
    SftpEntry(name: '.config', path: '/.config', isDirectory: true),
    SftpEntry(name: 'docs', path: '/docs', isDirectory: true),
    SftpEntry(name: '.bashrc', path: '/.bashrc', isDirectory: false, size: 10),
    SftpEntry(name: 'a.txt', path: '/a.txt', isDirectory: false, size: 10),
  ],
};

const SshConnectParams _params = SshConnectParams(
  host: 'h',
  port: 22,
  username: 'u',
  auth: SshAuth.password('p'),
);

class _Harness {
  _Harness(this.host, this.container);
  final SessionHost host;
  final ProviderContainer container;
  void dispose() {
    host.disposeSyncForTest();
    container.dispose();
  }
}

Future<_Harness> _mount(WidgetTester tester, Brightness brightness) async {
  final pair = InMemoryGatewayPair();
  final host = SessionHost(
    gateway: pair.taskSide,
    controllerFactory: _stubControllerFactory,
    sftpOpener: (_) async => _ScriptedSftpSession(_tree),
    snapshotInterval: const Duration(hours: 1),
  );
  final container = ProviderContainer(
    overrides: [taskSshGatewayProvider.overrideWithValue(pair.uiSide)],
  );
  final entry = container.read(sessionsProvider.notifier).addOrActivate(_params);
  entry.proxy.connect(_params);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: FileBrowserScreen(sessionId: entry.id),
      ),
    ),
  );
  await _pump(tester);
  return _Harness(host, container);
}


Color? _nameColor(WidgetTester tester, String name) =>
    tester.widget<Text>(find.text(name)).style?.color;

IconData? _leadingIcon(WidgetTester tester, String name) {
  final tile = find.byKey(Key('file-entry-$name'));
  final icon = find.descendant(of: tile, matching: find.byType(Icon)).first;
  return tester.widget<Icon>(icon).icon;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  for (final brightness in [Brightness.light, Brightness.dark]) {
    group('dotfile row style (${brightness.name})', () {
      testWidgets('dotfile: dim theme colour + gear icon', (tester) async {
        final h = await _mount(tester, brightness);
        final scheme = Theme.of(
          tester.element(find.byType(FileBrowserScreen)),
        ).colorScheme;
        expect(_leadingIcon(tester, '.bashrc'), Icons.settings_outlined);
        expect(_nameColor(tester, '.bashrc'), scheme.onSurfaceVariant);
        h.dispose();
      });

      testWidgets('dot-directory: dim colour, folder glyph kept', (
        tester,
      ) async {
        final h = await _mount(tester, brightness);
        final scheme = Theme.of(
          tester.element(find.byType(FileBrowserScreen)),
        ).colorScheme;
        expect(_leadingIcon(tester, '.config'), Icons.folder_outlined);
        expect(_nameColor(tester, '.config'), scheme.onSurfaceVariant);
        h.dispose();
      });

      testWidgets('regular rows keep the default style', (tester) async {
        final h = await _mount(tester, brightness);
        expect(_leadingIcon(tester, 'a.txt'), Icons.insert_drive_file_outlined);
        expect(_nameColor(tester, 'a.txt'), isNull);
        expect(_leadingIcon(tester, 'docs'), Icons.folder);
        expect(_nameColor(tester, 'docs'), isNull);
        h.dispose();
      });

      testWidgets('semantics label stays the plain filename', (tester) async {
        final h = await _mount(tester, brightness);
        expect(find.bySemanticsLabel(RegExp(r'^\.bashrc')), findsWidgets);
        h.dispose();
      });
    });
  }
}
