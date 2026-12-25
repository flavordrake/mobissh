// File browser widget test (#559).
//
// Renders [FileBrowserScreen] against a real proxy wired to a task-side
// [SessionHost] with a fake [SftpSession]. Verifies:
//   - the browser lists the directory entries it receives,
//   - tapping a directory navigates into it,
//   - tapping a file triggers the download path (chunks assembled into an
//     injected in-memory sink, success snackbar shown).
//
// The download sink is overridden so no real filesystem is touched.

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/services/session_host.dart';
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/services/sftp_download.dart';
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
    // Never completes AND creates no timer (a bare Completer.future), so the
    // connect() stays parked without leaving a pending fake_async timer.
    socketOpener: (host, port, {timeout}) => Completer<SSHSocket>().future,
  );
}

class _ScriptedSftpSession implements SftpSession {
  _ScriptedSftpSession(this._byPath, this._fileBytes);

  final Map<String, List<SftpEntry>> _byPath;
  final List<int> _fileBytes;

  @override
  Future<List<SftpEntry>> list(String path) async => _byPath[path] ?? const [];

  @override
  Future<int?> sizeOf(String path) async => _fileBytes.length;

  @override
  Future<int> download(
    String path, {
    required void Function(Uint8List chunk, int offset) onChunk,
    int chunkSize = 64 * 1024,
  }) async {
    onChunk(Uint8List.fromList(_fileBytes), 0);
    return _fileBytes.length;
  }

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
    Future<void>? cancel,
  }) async {
    // Mirror the real task-side stream: report progress by byte count without
    // ever handing the bytes back across the isolate.
    final total = _fileBytes.length;
    onProgress(0, total);
    onProgress(total, total);
    return total;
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

/// Fake task-side download destination: no filesystem, no platform channel.
/// [publish] records that the finished staging file was handed off (#976).
class _FakeTarget implements FileDownloadTarget {
  _FakeTarget(this.localPath);

  @override
  final String localPath;

  bool published = false;
  bool aborted = false;

  @override
  Future<String> publish() async {
    published = true;
    return '/test/Download/${localPath.split('/').last}';
  }

  @override
  Future<void> abort() async {
    aborted = true;
  }
}

Future<void> _pump(WidgetTester tester, {int count = 10}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('lists entries; navigates into a dir; tapping a file downloads', (
    tester,
  ) async {
    final pair = InMemoryGatewayPair();
    addTearDown(pair.dispose);

    final fileBytes = List<int>.generate(12, (i) => i + 1);
    final fake = _ScriptedSftpSession({
      '/': const [
        SftpEntry(name: 'docs', path: '/docs', isDirectory: true),
        // A binary file with no registered viewer (#776), so tapping it still
        // exercises the download path rather than opening an in-app preview.
        SftpEntry(name: 'a.bin', path: '/a.bin', isDirectory: false, size: 12),
      ],
      '/docs': const [
        SftpEntry(
          name: 'inner.bin',
          path: '/docs/inner.bin',
          isDirectory: false,
          size: 12,
        ),
      ],
    }, fileBytes);

    final host = SessionHost(
      gateway: pair.taskSide,
      controllerFactory: _stubControllerFactory,
      sftpOpener: (_) async => fake,
      snapshotInterval: const Duration(hours: 1),
    );

    final target = _FakeTarget('/tmp/mobissh_test/a.bin');
    final container = ProviderContainer(
      overrides: [
        taskSshGatewayProvider.overrideWithValue(pair.uiSide),
        downloadTargetFactoryProvider.overrideWithValue(
          (name) async => target,
        ),
      ],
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
    // Register the session on the host so its SFTP opener can resolve. (The
    // controller's connect never reaches a real socket; we only need the host
    // to hold the session entry.)
    entry.proxy.connect(params);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: FileBrowserScreen(sessionId: entry.id)),
      ),
    );
    await _pump(tester);

    // Root listing rendered both entries.
    expect(find.byKey(const Key('file-browser-list')), findsOneWidget);
    expect(find.byKey(const Key('file-entry-docs')), findsOneWidget);
    expect(find.byKey(const Key('file-entry-a.bin')), findsOneWidget);

    // Navigate into the directory.
    await tester.tap(find.byKey(const Key('file-entry-docs')));
    await _pump(tester);
    expect(find.byKey(const Key('file-entry-inner.bin')), findsOneWidget);
    expect(find.text('/docs'), findsOneWidget);

    // Go back up to root.
    await tester.tap(find.byKey(const Key('file-browser-up')));
    await _pump(tester);
    expect(find.byKey(const Key('file-entry-a.bin')), findsOneWidget);

    // Tap the file → download runs through the task-side streaming path (#976):
    // the finished staging file is published, bytes never crossing the isolate.
    await tester.tap(find.byKey(const Key('file-entry-a.bin')));
    await _pump(tester);

    expect(target.published, isTrue);
    // Success snackbar.
    expect(find.textContaining('Downloaded a.bin'), findsOneWidget);

    // Cancel the host's periodic snapshot timer before the framework's
    // pending-timer invariant check (matches multi_session_rebind_test).
    host.disposeSyncForTest();
  });

  testWidgets('header shows the session label + a color swatch (#740)', (
    tester,
  ) async {
    final pair = InMemoryGatewayPair();
    addTearDown(pair.dispose);

    final host = SessionHost(
      gateway: pair.taskSide,
      controllerFactory: _stubControllerFactory,
      sftpOpener: (_) async => _ScriptedSftpSession({'/': const []}, const []),
      snapshotInterval: const Duration(hours: 1),
    );

    final container = ProviderContainer(
      overrides: [taskSshGatewayProvider.overrideWithValue(pair.uiSide)],
    );
    addTearDown(container.dispose);

    const params = SshConnectParams(
      host: 'example.com',
      port: 2222,
      username: 'alice',
      auth: SshAuth.password('p'),
    );
    final entry = container
        .read(sessionsProvider.notifier)
        .addOrActivate(params, title: 'Prod box');
    entry.proxy.connect(params);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: FileBrowserScreen(sessionId: entry.id)),
      ),
    );
    await _pump(tester);

    // Header reflects WHICH server is being browsed (#740). Scoped to the app
    // bar: the session bar on this screen (#1346) names the server too.
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('Prod box')),
      findsOneWidget,
    );
    // Color swatch present.
    expect(find.byKey(const Key('file-browser-swatch')), findsOneWidget);

    host.disposeSyncForTest();
  });

  testWidgets(
    'back-to-terminal returns to the correct session (multi-session) (#740)',
    (tester) async {
      final pair = InMemoryGatewayPair();
      addTearDown(pair.dispose);

      final host = SessionHost(
        gateway: pair.taskSide,
        controllerFactory: _stubControllerFactory,
        sftpOpener: (_) async =>
            _ScriptedSftpSession({'/': const []}, const []),
        snapshotInterval: const Duration(hours: 1),
      );

      final container = ProviderContainer(
        overrides: [taskSshGatewayProvider.overrideWithValue(pair.uiSide)],
      );
      addTearDown(container.dispose);

      const paramsA = SshConnectParams(
        host: 'a-host',
        port: 22,
        username: 'u',
        auth: SshAuth.password('p'),
      );
      const paramsB = SshConnectParams(
        host: 'b-host',
        port: 22,
        username: 'u',
        auth: SshAuth.password('p'),
      );
      final notifier = container.read(sessionsProvider.notifier);
      final a = notifier.addOrActivate(paramsA, title: 'Session A');
      final b = notifier.addOrActivate(paramsB, title: 'Session B');
      a.proxy.connect(paramsA);
      b.proxy.connect(paramsB);
      // A is active; we browse files for B and expect back to land on B.
      notifier.setActive(a.id);
      expect(container.read(sessionsProvider).activeId, a.id);

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            navigatorKey: navKey,
            home: const Scaffold(
              body: Center(child: Text('terminal-root')),
            ),
          ),
        ),
      );
      // Push the browser for session B onto the terminal-root navigator via the
      // real entry point (openFileBrowser names the route so the #855 one-tap
      // dismissal can pop the whole stack — see kFileBrowserRouteName).
      unawaited(openFileBrowser(navKey.currentContext!, b.id));
      await _pump(tester);

      expect(
        find.byKey(const Key('file-browser-back-to-terminal')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const Key('file-browser-back-to-terminal')),
      );
      await _pump(tester);

      // Returned to the terminal root...
      expect(find.text('terminal-root'), findsOneWidget);
      // ...with session B made active (the one we were browsing), not A.
      expect(container.read(sessionsProvider).activeId, b.id);

      host.disposeSyncForTest();
    },
  );

  testWidgets('a list error renders the error state', (tester) async {
    final pair = InMemoryGatewayPair();
    addTearDown(pair.dispose);

    final host = SessionHost(
      gateway: pair.taskSide,
      controllerFactory: _stubControllerFactory,
      sftpOpener: (_) async => _ThrowingSftpSession(),
      snapshotInterval: const Duration(hours: 1),
    );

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
    entry.proxy.connect(params);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: FileBrowserScreen(sessionId: entry.id)),
      ),
    );
    await _pump(tester);

    expect(find.byKey(const Key('file-browser-error')), findsOneWidget);

    host.disposeSyncForTest();
  });
}

class _ThrowingSftpSession implements SftpSession {
  @override
  Future<List<SftpEntry>> list(String path) async => throw Exception('nope');
  @override
  Future<int?> sizeOf(String path) async => null;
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
    Future<void>? cancel,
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
