// A download belongs to the SESSION, not to the file browser (#1346 part A).
//
// Closing the browser mid-download (the top-right X back to the terminal) must
// only detach the view: the transfer keeps running, its staging target is NOT
// aborted, reopening the browser shows the same progress, a done after close
// still publishes exactly once, and an error after close aborts the target.
//
// Same InMemoryGatewayPair + real SessionHost wiring as
// file_browser_download_progress_test.dart, with the browser pushed on top of a
// "terminal" base route so it can be closed and reopened.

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
import 'package:mobissh/state/transfer_providers.dart';
import 'package:mobissh/ui/file_browser_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

SshSessionController _stubControllerFactory() {
  return SshSessionController(
    socketOpener: (host, port, {timeout}) => Completer<SSHSocket>().future,
  );
}

/// Parks [downloadFile] after a first half-way progress event until [release]
/// completes; then finishes, or throws when [failAfterRelease].
class _ParkedSftp implements SftpSession {
  _ParkedSftp({required this.fileSize, this.failAfterRelease = false});

  final int fileSize;
  final bool failAfterRelease;
  final Completer<void> release = Completer<void>();
  int downloadFileCalls = 0;

  /// #1346 part B: set when the host fires the cancel signal it passes in.
  bool cancelSignalled = false;

  @override
  Future<List<SftpEntry>> list(String path) async => [
    SftpEntry(name: 'big.bin', path: '/big.bin', isDirectory: false, size: fileSize),
  ];

  @override
  Future<int?> sizeOf(String path) async => fileSize;

  @override
  Future<int> download(
    String path, {
    required void Function(Uint8List chunk, int offset) onChunk,
    int chunkSize = 64 * 1024,
  }) async => 0;

  @override
  Future<int> downloadFile(
    String remotePath,
    String localPath, {
    required void Function(int done, int total) onProgress,
    Future<void>? cancel,
  }) async {
    downloadFileCalls++;
    onProgress(fileSize ~/ 2, fileSize);
    final cancelled = Completer<void>();
    unawaited(cancel?.then((_) {
      cancelSignalled = true;
      if (!cancelled.isCompleted) cancelled.complete();
    }));
    await Future.any([release.future, cancelled.future]);
    if (cancelSignalled) throw const DownloadCancelledException();
    if (failAfterRelease) throw StateError('connection lost');
    onProgress(fileSize, fileSize);
    return fileSize;
  }

  @override
  Future<int> upload(String path, Uint8List bytes) async => bytes.length;

  @override
  Future<int> uploadFile(
    String localPath,
    String remotePath, {
    required void Function(int sent, int total) onProgress,
    int chunkSize = 64 * 1024,
  }) async => 0;

  @override
  Future<void> mkdir(String path) async {}

  @override
  Future<void> createFile(String path) async {}

  @override
  Future<void> close() async {}
}

class _FakeTarget implements FileDownloadTarget {
  @override
  final String localPath = '/tmp/mobissh_test/big.bin';

  int publishCount = 0;
  bool aborted = false;

  @override
  Future<String> publish() async {
    publishCount++;
    return '/test/Download/big.bin';
  }

  @override
  Future<void> abort() async {
    aborted = true;
  }
}

const _progressKey = Key('file-browser-download-progress');

Future<void> _pump(WidgetTester tester, {int count = 12}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
}

/// Pump until [done] holds, bounded (#1178: never a fixed sleep).
Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.pump(const Duration(milliseconds: 30));
  }
  expect(done(), isTrue, reason: 'condition not reached within the bound');
}

/// End of test: let the parked transfer finish, tear the host down and drain
/// the toast timers, so no timer outlives the test.
Future<void> _finish(WidgetTester tester, _Harness h) async {
  if (!h.fake.release.isCompleted) h.fake.release.complete();
  await _pump(tester);
  h.host.disposeSyncForTest();
  await tester.pump(const Duration(seconds: 3));
}

class _Harness {
  _Harness(
    this.fake,
    this.target,
    this.host,
    this.container,
    this.sessionId,
    this.closedSeen,
  );
  final _ParkedSftp fake;
  final _FakeTarget target;
  final SessionHost host;
  final ProviderContainer container;
  final String sessionId;

  /// Whether the host has sent SshClosedEvent for [sessionId] (its teardown,
  /// including the controller's timers, has finished).
  final bool Function() closedSeen;
}

/// Terminal base route with an "open files" button; returns once the browser
/// is open and a download of big.bin is parked half-way.
Future<_Harness> _startDownloadThenClose(
  WidgetTester tester, {
  bool failAfterRelease = false,
}) async {
  final pair = InMemoryGatewayPair();
  addTearDown(pair.dispose);
  // Under the large-file confirm threshold so no dialog interrupts.
  final fake = _ParkedSftp(fileSize: 1000, failAfterRelease: failAfterRelease);
  addTearDown(() {
    if (!fake.release.isCompleted) fake.release.complete();
  });
  final target = _FakeTarget();
  final host = SessionHost(
    gateway: pair.taskSide,
    controllerFactory: _stubControllerFactory,
    sftpOpener: (_) async => fake,
    snapshotInterval: const Duration(hours: 1),
  );

  final container = ProviderContainer(
    overrides: [
      taskSshGatewayProvider.overrideWithValue(pair.uiSide),
      downloadTargetFactoryProvider.overrideWithValue((name) async => target),
    ],
  );
  addTearDown(container.dispose);
  const params = SshConnectParams(
    host: 'h',
    port: 22,
    username: 'u',
    auth: SshAuth.password('p'),
  );
  final entry = container.read(sessionsProvider.notifier).addOrActivate(params);
  var closedSeen = false;
  final closedSub = pair.uiSide.incoming.listen((json) {
    if (json['kind'] == SshTaskEventKind.closed.name &&
        json['sessionId'] == entry.id) {
      closedSeen = true;
    }
  });
  addTearDown(closedSub.cancel);
  entry.proxy.connect(params);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const Key('open-files'),
              onPressed: () => openFileBrowser(context, entry.id),
              child: const Text('terminal'),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.byKey(const Key('open-files')));
  await _pump(tester);
  await tester.tap(find.byKey(const Key('file-entry-big.bin')));
  await _pumpUntil(tester, () => fake.downloadFileCalls == 1);
  await _pump(tester);
  expect(find.byKey(_progressKey), findsOneWidget);

  // Close the browser straight back to the terminal.
  await tester.tap(find.byKey(const Key('file-browser-close-to-terminal')));
  await _pumpUntil(
    tester,
    () => find.byType(FileBrowserScreen).evaluate().isEmpty,
  );
  return _Harness(fake, target, host, container, entry.id, () => closedSeen);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('closing the browser mid-download leaves the target unaborted',
      (tester) async {
    final h = await _startDownloadThenClose(tester);
    expect(h.target.aborted, isFalse,
        reason: 'closing the view must not delete the running staging file');
    expect(h.target.publishCount, 0);
    await _finish(tester, h);
  });

  testWidgets('reopening the browser shows the running transfer progress',
      (tester) async {
    final h = await _startDownloadThenClose(tester);
    await tester.tap(find.byKey(const Key('open-files')));
    await _pump(tester);
    expect(find.byKey(_progressKey), findsOneWidget);
    expect(find.textContaining('Downloading big.bin'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.descendant(
        of: find.byKey(_progressKey),
        matching: find.byType(LinearProgressIndicator),
      ),
    );
    expect(bar.value, closeTo(0.5, 0.001));
    expect(h.target.aborted, isFalse);
    await _finish(tester, h);
  });

  testWidgets('a done after close still publishes exactly once',
      (tester) async {
    final h = await _startDownloadThenClose(tester);
    h.fake.release.complete();
    await _pumpUntil(tester, () => h.target.publishCount > 0);
    await _pump(tester);
    expect(h.target.publishCount, 1);
    expect(h.target.aborted, isFalse);

    // Reopening after completion shows no stale progress row.
    await tester.tap(find.byKey(const Key('open-files')));
    await _pump(tester);
    expect(find.byKey(_progressKey), findsNothing);
    expect(h.target.publishCount, 1);
    await _finish(tester, h);
  });

  testWidgets('an error after close aborts the target', (tester) async {
    final h = await _startDownloadThenClose(tester, failAfterRelease: true);
    expect(h.target.aborted, isFalse, reason: 'still running after close');
    h.fake.release.complete();
    await _pumpUntil(tester, () => h.target.aborted);
    expect(h.target.publishCount, 0);
    await _finish(tester, h);
  });

  testWidgets('the progress row X sends a task-side cancel (#1346 part B)',
      (tester) async {
    final h = await _startDownloadThenClose(tester);
    await tester.tap(find.byKey(const Key('open-files')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('file-browser-download-cancel')));
    await _pumpUntil(tester, () => h.fake.cancelSignalled);
    await _pumpUntil(tester, () => h.target.aborted);
    await _pump(tester);
    expect(h.container.read(downloadTransferProvider(h.sessionId)), isNull);
    expect(find.byKey(_progressKey), findsNothing);
    expect(h.target.publishCount, 0);
    await _finish(tester, h);
  });

  testWidgets('closing the session drops its transfer (#1346 part B)',
      (tester) async {
    final h = await _startDownloadThenClose(tester);
    expect(h.container.read(downloadTransferProvider(h.sessionId)), isNotNull);
    h.container.read(sessionsProvider.notifier).close(h.sessionId);
    await _pumpUntil(tester, () => h.target.aborted);
    // The host's session teardown awaits futures the fake clock does not drain
    // (#1178), so tick real time, bounded, until it reports the session closed;
    // that also cancels the controller's ready timer before the test ends.
    for (var i = 0; i < 200 && !h.closedSeen(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(h.closedSeen(), isTrue, reason: 'the host tore the session down');
    expect(h.container.read(downloadTransferProvider(h.sessionId)), isNull,
        reason: 'a closed session keeps no transfer entry');
    expect(h.target.publishCount, 0);
    await _finish(tester, h);
  });
}
