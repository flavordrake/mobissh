// #1346 part B: SftpCancelCommand stops a running task-side download.
//
// Real SessionHost over an InMemoryGatewayPair with a fake SftpSession whose
// downloadFile emits a half-way progress event and then waits on the cancel
// signal the host passes in (the contract DartSshSftpSession implements against
// a real SftpClient, see test/ssh/sftp_session_cancel_1346_test.dart).

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/services/session_host.dart';
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/services/task_ssh_gateway.dart';
import 'package:mobissh/ssh/sftp_session.dart';
import 'package:mobissh/ssh/ssh_connect_params.dart';
import 'package:mobissh/ssh/ssh_session.dart';
import 'package:mobissh/ssh/ssh_session_proxy.dart';

SshSessionController _stubControllerFactory() {
  return SshSessionController(
    socketOpener: (host, port, {timeout}) => Completer<SSHSocket>().future,
  );
}

/// downloadFile reports half the file, then parks until [cancel] fires (and
/// throws [DownloadCancelledException], as the real session does) or until
/// [release] lets it finish. [progressAfterCancel] models in-flight READs
/// landing after the cancel.
class _CancellableSftp implements SftpSession {
  final Completer<void> release = Completer<void>();
  bool cancelSignalled = false;
  bool sawCancelSignal = false;
  int downloadFileCalls = 0;

  @override
  Future<List<SftpEntry>> list(String path) async => const [];

  @override
  Future<int?> sizeOf(String path) async => 1000;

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
    sawCancelSignal = cancel != null;
    onProgress(0, 1000);
    onProgress(500, 1000);
    final cancelled = Completer<void>();
    unawaited(cancel?.then((_) {
      cancelSignalled = true;
      if (!cancelled.isCompleted) cancelled.complete();
    }));
    await Future.any([release.future, cancelled.future]);
    if (cancelSignalled) {
      // An in-flight READ landing after the cancel still reports progress.
      onProgress(600, 1000);
      throw const DownloadCancelledException();
    }
    onProgress(1000, 1000);
    return 1000;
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

Future<void> _until(bool Function() cond) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!cond() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(cond(), isTrue, reason: 'condition not reached within 5 s');
}

void main() {
  test('SftpCancelCommand round-trips through JSON', () {
    const cmd = SftpCancelCommand(sessionId: 's1', requestId: 's1#dl0');
    final back = SshTaskCommand.fromJson(cmd.toJson());
    expect(back, isA<SftpCancelCommand>());
    back as SftpCancelCommand;
    expect(back.sessionId, 's1');
    expect(back.requestId, 's1#dl0');
  });

  Future<({SessionHost host, SshSessionProxy proxy, _CancellableSftp fake})>
      start(String sid) async {
    final pair = InMemoryGatewayPair();
    addTearDown(pair.dispose);
    final fake = _CancellableSftp();
    addTearDown(() {
      if (!fake.release.isCompleted) fake.release.complete();
    });
    final host = SessionHost(
      gateway: pair.taskSide,
      controllerFactory: _stubControllerFactory,
      sftpOpener: (_) async => fake,
      snapshotInterval: const Duration(hours: 1),
    );
    addTearDown(host.dispose);
    final proxy = SshSessionProxy(sessionId: sid, gateway: pair.uiSide);
    addTearDown(proxy.dispose);
    proxy.connect(const SshConnectParams(
      host: 'h',
      port: 22,
      username: 'u',
      auth: SshAuth.password('p'),
    ));
    return (host: host, proxy: proxy, fake: fake);
  }

  test('cancel mid-download stops progress and emits a Cancelled error, '
      'never a done', () async {
    final ctx = await start('sid-c');
    final events = <SshTaskEvent>[];
    final sub = ctx.proxy.sftpEvents.listen(events.add);
    addTearDown(sub.cancel);

    ctx.proxy.sftpDownloadFile(
      requestId: 'sid-c#dl0',
      remotePath: '/big.bin',
      localPath: '/tmp/unused-big.bin',
    );
    await _until(() => events
        .whereType<SftpDownloadProgressEvent>()
        .any((e) => e.done == 500));
    expect(ctx.fake.sawCancelSignal, isTrue,
        reason: 'the host hands downloadFile a cancel signal');

    ctx.proxy.sftpCancel(requestId: 'sid-c#dl0');
    await _until(() => events.whereType<SftpErrorEvent>().isNotEmpty);

    expect(ctx.fake.cancelSignalled, isTrue);
    final err = events.whereType<SftpErrorEvent>().single;
    expect(err.requestId, 'sid-c#dl0');
    expect(err.message, 'Cancelled');
    expect(events.whereType<SftpDownloadDoneEvent>(), isEmpty);
    final progress =
        events.whereType<SftpDownloadProgressEvent>().map((e) => e.done);
    expect(progress, isNot(contains(600)),
        reason: 'no progress is forwarded once the cancel arrived');
  });

  test('a cancel for another request id leaves the download running',
      () async {
    final ctx = await start('sid-o');
    final events = <SshTaskEvent>[];
    final sub = ctx.proxy.sftpEvents.listen(events.add);
    addTearDown(sub.cancel);

    ctx.proxy.sftpDownloadFile(
      requestId: 'sid-o#dl0',
      remotePath: '/big.bin',
      localPath: '/tmp/unused-big.bin',
    );
    await _until(() => ctx.fake.downloadFileCalls == 1);
    ctx.proxy.sftpCancel(requestId: 'sid-o#dl9');
    ctx.fake.release.complete();
    await _until(() => events.whereType<SftpDownloadDoneEvent>().isNotEmpty);

    expect(ctx.fake.cancelSignalled, isFalse);
    expect(events.whereType<SftpErrorEvent>(), isEmpty);
  });
}
