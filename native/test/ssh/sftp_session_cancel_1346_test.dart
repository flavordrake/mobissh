// #1346 part B: cancelling a DartSshSftpSession.downloadFile mid-transfer,
// against a REAL dartssh2 SftpClient (same in-process SFTP v3 server harness as
// sftp_session_short_read_1225_test.dart).
//
// The server answers the first [_FakeSftpServer.serveFirst] READs, then parks
// every further READ reply, like a slow link with requests in flight. On CLOSE
// it answers the parked READs first and then the CLOSE, in order, as OpenSSH's
// sftp-server does. A cancel must close the handle so dartssh2's downloadTo
// issues no further READ, delete the partial local file, and throw
// [DownloadCancelledException], never return a count.

// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/ssh/sftp_session.dart';

class _FakeSftpServer {
  _FakeSftpServer({required this.content, required this.serveFirst}) {
    _controller = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: 1024 * 1024,
      localInitialWindowSize: 64 * 1024 * 1024,
      remoteId: 2,
      remoteMaximumPacketSize: 1024 * 1024,
      remoteInitialWindowSize: 64 * 1024 * 1024,
      sendMessage: _onClientMessage,
    );
    client = SftpClient(_controller.channel);
  }

  final Uint8List content;

  /// READs answered straight away; later ones are parked until CLOSE.
  final int serveFirst;

  late final SSHChannelController _controller;
  late final SftpClient client;

  /// Every READ the client sent, in order.
  int readRequests = 0;

  /// READs that arrived after the handle's CLOSE.
  int readsAfterClose = 0;
  bool closeSeen = false;
  final List<SftpPacket> _parked = [];
  int get parked => _parked.length;

  static final _handle = Uint8List.fromList([7, 7, 7, 7]);

  void _onClientMessage(SSHMessage message) {
    if (message is! SSH_Message_Channel_Data) return;
    final reader = SSHMessageReader(message.data);
    final length = reader.readUint32();
    final payload = reader.readBytes(length);
    scheduleMicrotask(() => _handle_(payload));
  }

  void _handle_(Uint8List payload) {
    switch (payload[0]) {
      case SftpInitPacket.packetType:
        _send(SftpVersionPacket(3, {}));
      case SftpRealpathPacket.packetType:
        final p = SftpRealpathPacket.decode(payload);
        _send(SftpNamePacket(p.requestId, [
          SftpName(filename: '/home/u', longname: '/home/u', attr: SftpFileAttrs()),
        ]));
      case SftpOpenPacket.packetType:
        _send(SftpHandlePacket(SftpOpenPacket.decode(payload).requestId, _handle));
      case SftpStatPacket.packetType:
        _send(SftpAttrsPacket(SftpStatPacket.decode(payload).requestId,
            SftpFileAttrs(size: content.length)));
      case SftpFStatPacket.packetType:
        _send(SftpAttrsPacket(SftpFStatPacket.decode(payload).requestId,
            SftpFileAttrs(size: content.length)));
      case SftpReadPacket.packetType:
        final r = SftpReadPacket.decode(payload);
        readRequests++;
        if (closeSeen) readsAfterClose++;
        final end = (r.offset + r.length).clamp(0, content.length);
        final reply = r.offset >= content.length
            ? SftpStatusPacket(
                requestId: r.requestId,
                code: SftpStatusCode.eof,
                message: 'EOF',
              )
            : SftpDataPacket(
                r.requestId,
                Uint8List.sublistView(content, r.offset, end),
              );
        if (readRequests <= serveFirst) {
          _send(reply);
        } else {
          _parked.add(reply);
        }
      case SftpClosePacket.packetType:
        closeSeen = true;
        // In order: the READs queued before the CLOSE are answered first.
        for (final p in _parked) {
          _send(p);
        }
        _parked.clear();
        _send(SftpStatusPacket(
          requestId: SftpClosePacket.decode(payload).requestId,
          code: SftpStatusCode.ok,
          message: 'ok',
        ));
      default:
        fail('fake SFTP server: unexpected packet type ${payload[0]}');
    }
  }

  void _send(SftpPacket packet) {
    final body = packet.encode();
    final writer = SSHMessageWriter();
    writer.writeUint32(body.length);
    writer.writeBytes(body);
    _controller.handleMessage(
      SSH_Message_Channel_Data(
        recipientChannel: _controller.localId,
        data: writer.takeBytes(),
      ),
    );
  }

  void dispose() {
    unawaited(client.close());
    _controller.destroy();
  }
}

/// Poll [cond] for up to 5 s (#1178: bounded, never a fixed sleep).
Future<void> _until(bool Function() cond) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!cond() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(cond(), isTrue, reason: 'condition not reached within 5 s');
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mobissh_1346_');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('cancel mid-download closes the handle, sends no further READ, '
      'deletes the partial file and throws DownloadCancelledException',
      () async {
    // 8 MiB of 32 KiB reads: far more than the in-flight window, so a
    // download that ignored the cancel would keep issuing READs.
    final server = _FakeSftpServer(
      content: Uint8List(8 * 1024 * 1024),
      serveFirst: 4,
    );
    addTearDown(server.dispose);
    final session = DartSshSftpSession(server.client);
    final local = '${tmp.path}/big.bin';
    final cancel = Completer<void>();
    var lastProgress = 0;

    final result = session.downloadFile(
      '/home/u/big.bin',
      local,
      onProgress: (d, _) => lastProgress = d,
      cancel: cancel.future,
    );
    // Some bytes arrived and READs are in flight (parked) when the user cancels.
    await _until(() => server.parked > 0 && lastProgress > 0);
    expect(await File(local).exists(), isTrue);

    cancel.complete();

    await expectLater(result, throwsA(isA<DownloadCancelledException>()));
    expect(server.closeSeen, isTrue, reason: 'cancel closes the SftpFile');
    expect(server.readsAfterClose, 0,
        reason: 'no READ is issued once the handle is closed');
    final readsAtSettle = server.readRequests;
    // Let any straggling callbacks run; the count must not move.
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(server.readRequests, readsAtSettle);
    expect(readsAtSettle, lessThan(8 * 1024 * 1024 ~/ (32 * 1024)),
        reason: 'the download stopped well short of the whole file');
    expect(await File(local).exists(), isFalse,
        reason: 'the partial local file is deleted');
  });

  test('a download that is never cancelled still completes byte-exact',
      () async {
    final want = Uint8List.fromList(List<int>.generate(100000, (i) => i & 0xff));
    final server = _FakeSftpServer(content: want, serveFirst: 1 << 30);
    addTearDown(server.dispose);
    final session = DartSshSftpSession(server.client);
    final local = '${tmp.path}/ok.bin';

    final done = await session.downloadFile(
      '/home/u/ok.bin',
      local,
      onProgress: (_, _) {},
      cancel: Completer<void>().future,
    );

    expect(done, want.length);
    expect(await File(local).readAsBytes(), want);
  });
}
