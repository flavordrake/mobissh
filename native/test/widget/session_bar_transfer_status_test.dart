// Transfer status on the session bar (#1346 part C, owner spec 2026-12-25).
//
// While the active session has a running download, the session bar's right
// slot shows a compact progress indicator; tapping it opens that session's
// file browser. The same bar stays on the browser screen (with the same
// transfer), and there a switch-to-terminal control sits on the LEFT, after
// the session count badge. The indicator goes away on done, failed and cancel.
//
// Wiring: InMemoryGatewayPair + a real SessionHost + a parked fake SFTP (as in
// file_browser_transfer_persistence_test.dart), with TerminalScreen mounted
// over a fake shell transport (as in session_bar_swatch_test.dart).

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
import 'package:mobissh/ssh/ssh_shell.dart';
import 'package:mobissh/state/session_host_providers.dart';
import 'package:mobissh/state/sessions.dart';
import 'package:mobissh/state/terminal_providers.dart';
import 'package:mobissh/state/transfer_providers.dart';
import 'package:mobissh/ui/file_browser_screen.dart';
import 'package:mobissh/ui/terminal_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_ssh_shell_transport.dart';

SshSessionController _stubControllerFactory() {
  return SshSessionController(
    socketOpener: (host, port, {timeout}) => Completer<SSHSocket>().future,
  );
}

/// Parks [downloadFile] after a half-way progress event until [release]
/// completes (or the host's cancel signal fires); then finishes, or throws
/// when [failAfterRelease].
class _ParkedSftp implements SftpSession {
  _ParkedSftp({required this.fileSize, this.failAfterRelease = false});

  final int fileSize;
  final bool failAfterRelease;
  final Completer<void> release = Completer<void>();
  int downloadFileCalls = 0;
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

const _indicatorKey = Key('session-bar-transfer');
const _toTerminalKey = Key('session-bar-to-terminal');

const _params = SshConnectParams(
  host: 'h',
  port: 22,
  username: 'u',
  auth: SshAuth.password('p'),
);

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

class _Harness {
  _Harness(this.fake, this.target, this.host, this.container, this.entry);
  final _ParkedSftp fake;
  final _FakeTarget target;
  final SessionHost host;
  final ProviderContainer container;
  final SessionEntry entry;

  DownloadTransferNotifier get transfers =>
      container.read(downloadTransferProvider(entry.id).notifier);
}

/// Mount TerminalScreen for one SessionHost-backed session (plus, with
/// [secondSession], a second one so the count badge shows; the first stays
/// active).
Future<_Harness> _mount(
  WidgetTester tester, {
  bool failAfterRelease = false,
  bool secondSession = false,
}) async {
  final pair = InMemoryGatewayPair();
  addTearDown(pair.dispose);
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
  final entries = <String, SessionEntry>{};
  final container = ProviderContainer(
    overrides: [
      taskSshGatewayProvider.overrideWithValue(pair.uiSide),
      downloadTargetFactoryProvider.overrideWithValue((name) async => target),
      sshShellProvider.overrideWith((ref, sessionId) async {
        final shell = SshShell(FakeSshShellTransport());
        shell.attach(entries[sessionId]!.terminal);
        ref.onDispose(shell.dispose);
        return shell;
      }),
    ],
  );
  addTearDown(container.dispose);
  final notifier = container.read(sessionsProvider.notifier);
  final entry = notifier.addOrActivate(_params, title: 'whatbox.ca');
  entries[entry.id] = entry;
  entry.proxy.connect(_params);
  if (secondSession) {
    final other = notifier.addOrActivate(
      const SshConnectParams(
        host: 'other',
        port: 22,
        username: 'u',
        auth: SshAuth.password('p'),
      ),
      title: 'other',
    );
    entries[other.id] = other;
    notifier.setActive(entry.id);
  }

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: TerminalScreen()),
    ),
  );
  await _pump(tester);
  return _Harness(fake, target, host, container, entry);
}

/// Start a download of big.bin and wait until it is parked half-way.
Future<void> _startDownload(WidgetTester tester, _Harness h) async {
  final started = h.transfers.start(
    name: 'big.bin',
    remotePath: '/big.bin',
    target: h.target,
    total: 1000,
  );
  expect(started, isTrue);
  await _pumpUntil(tester, () => h.fake.downloadFileCalls == 1);
  await _pumpUntil(
    tester,
    () =>
        h.container.read(downloadTransferProvider(h.entry.id))?.received == 500,
  );
  await _pump(tester);
}

/// Open the browser by tapping the bar's transfer indicator.
Future<void> _openViaIndicator(WidgetTester tester) async {
  await tester.tap(find.byKey(_indicatorKey));
  await _pumpUntil(
    tester,
    () => find.byType(FileBrowserScreen).evaluate().isNotEmpty,
  );
  // Let the route transition finish so the terminal goes offstage.
  await _pump(tester, count: 20);
}

Future<void> _finish(WidgetTester tester, _Harness h) async {
  if (!h.fake.release.isCompleted) h.fake.release.complete();
  await _pump(tester);
  h.host.disposeSyncForTest();
  await tester.pump(const Duration(seconds: 3));
}

Finder _inBrowser(Finder f) =>
    find.descendant(of: find.byType(FileBrowserScreen), matching: f);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('(a) no transfer: no indicator on the session bar',
      (tester) async {
    final h = await _mount(tester);
    expect(find.byKey(const Key('session-bar')), findsOneWidget);
    expect(find.byKey(_indicatorKey), findsNothing);
    expect(find.byKey(_toTerminalKey), findsNothing,
        reason: 'the switch-to-terminal control is for the browser only');
    await _finish(tester, h);
  });

  testWidgets('(b) a running transfer shows its progress on the terminal bar',
      (tester) async {
    final h = await _mount(tester);
    await _startDownload(tester, h);
    final indicator = find.descendant(
      of: find.byKey(const Key('session-bar')),
      matching: find.byKey(_indicatorKey),
    );
    expect(indicator, findsOneWidget);
    expect(
      find.descendant(of: indicator, matching: find.text('50%')),
      findsOneWidget,
    );
    final ring = tester.widget<CircularProgressIndicator>(
      find.descendant(
        of: indicator,
        matching: find.byType(CircularProgressIndicator),
      ),
    );
    expect(ring.value, closeTo(0.5, 0.001));
    // It sits in the bar's right half (the slot the owner circled).
    final bar = tester.getRect(find.byKey(const Key('session-bar')));
    expect(tester.getCenter(indicator).dx, greaterThan(bar.center.dx));
    await _finish(tester, h);
  });

  testWidgets(
      '(e)+(c) tapping the indicator opens the browser, whose bar shows the '
      'same transfer', (tester) async {
    final h = await _mount(tester);
    await _startDownload(tester, h);
    await _openViaIndicator(tester);

    expect(_inBrowser(find.byKey(const Key('session-bar'))), findsOneWidget);
    final indicator = _inBrowser(find.byKey(_indicatorKey));
    expect(indicator, findsOneWidget);
    expect(
      find.descendant(of: indicator, matching: find.text('50%')),
      findsOneWidget,
    );
    // The browser's own progress row (with its cancel X) is there too.
    expect(
      find.byKey(const Key('file-browser-download-progress')),
      findsOneWidget,
    );
    await _finish(tester, h);
  });

  testWidgets(
      '(d) the browser bar has switch-to-terminal after the count badge, and '
      'it returns to the terminal', (tester) async {
    final h = await _mount(tester, secondSession: true);
    await _startDownload(tester, h);
    await _openViaIndicator(tester);

    final bar = _inBrowser(find.byKey(const Key('session-bar')));
    final toTerminal = find.descendant(
      of: bar,
      matching: find.byKey(_toTerminalKey),
    );
    expect(toTerminal, findsOneWidget);
    final badge = find.descendant(of: bar, matching: find.text('2'));
    expect(badge, findsOneWidget, reason: 'two sessions: the count badge');
    final barRect = tester.getRect(bar);
    final switchRect = tester.getRect(toTerminal);
    expect(switchRect.left, greaterThanOrEqualTo(tester.getRect(badge).right),
        reason: 'the switch sits right after the count badge');
    expect(switchRect.center.dx, lessThan(barRect.center.dx),
        reason: 'on the LEFT of the bar');

    // The browser's existing top-left terminal icon is kept.
    expect(
      find.byKey(const Key('file-browser-back-to-terminal')),
      findsOneWidget,
    );

    await tester.tap(toTerminal);
    await _pumpUntil(
      tester,
      () => find.byType(FileBrowserScreen).evaluate().isEmpty,
    );
    expect(find.byKey(const Key('session-menu-button')), findsOneWidget);
    expect(h.container.read(sessionsProvider).active?.id, h.entry.id);
    // The transfer keeps running and is still on the terminal bar.
    expect(find.byKey(_indicatorKey), findsOneWidget);
    expect(h.target.aborted, isFalse);
    await _finish(tester, h);
  });

  testWidgets('(f) the indicator goes away when the transfer is done',
      (tester) async {
    final h = await _mount(tester);
    await _startDownload(tester, h);
    expect(find.byKey(_indicatorKey), findsOneWidget);
    h.fake.release.complete();
    await _pumpUntil(tester, () => h.target.publishCount > 0);
    await _pumpUntil(tester, () => find.byKey(_indicatorKey).evaluate().isEmpty);
    await _finish(tester, h);
  });

  testWidgets('(f) the indicator goes away when the transfer fails',
      (tester) async {
    final h = await _mount(tester, failAfterRelease: true);
    await _startDownload(tester, h);
    expect(find.byKey(_indicatorKey), findsOneWidget);
    h.fake.release.complete();
    await _pumpUntil(tester, () => h.target.aborted);
    await _pumpUntil(tester, () => find.byKey(_indicatorKey).evaluate().isEmpty);
    expect(
      h.container.read(downloadTransferProvider(h.entry.id))?.state,
      TransferState.failed,
    );
    await _finish(tester, h);
  });

  testWidgets('(f) the indicator goes away when the transfer is cancelled',
      (tester) async {
    final h = await _mount(tester);
    await _startDownload(tester, h);
    expect(find.byKey(_indicatorKey), findsOneWidget);
    await h.transfers.cancel();
    await _pumpUntil(tester, () => h.fake.cancelSignalled);
    await _pumpUntil(tester, () => find.byKey(_indicatorKey).evaluate().isEmpty);
    await _finish(tester, h);
  });
}
