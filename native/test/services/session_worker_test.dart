// SessionWorker (#1340): the SessionHost runs in a plain Dart worker isolate, never
// on the isolate (and so the Android thread) that received the command. A real
// SessionHost runs in a real spawned isolate; only its output port is a test port.
import 'dart:async';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/services/session_attention_notification.dart';
import 'package:mobissh/services/session_host.dart';
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/services/session_worker.dart';
import 'package:mobissh/services/task_ssh_gateway.dart';

/// Collects the worker's outbound events.
class _Events {
  _Events() {
    port.listen((m) {
      if (m is Map) {
        all.add(m.map((k, v) => MapEntry(k.toString(), v)));
      } else {
        other.add(m);
      }
      _changed.add(null);
    });
  }

  final port = ReceivePort();
  final all = <Map<String, dynamic>>[];
  final other = <Object?>[];
  final _changed = StreamController<void>.broadcast();

  Iterable<Map<String, dynamic>> ofKind(String kind) =>
      all.where((e) => (e['kind'] ?? e['type']) == kind);

  Future<void> waitFor(bool Function() test) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!test()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out; events so far: $all, other: $other');
      }
      await _changed.stream.first.timeout(
        const Duration(seconds: 10),
        onTimeout: () {},
      );
    }
  }

  void close() {
    port.close();
    _changed.close();
  }
}

String get _readyKind => const SshTaskReadyEvent().toJson()['kind'] as String;

void main() {
  test('the host is built in another isolate and announces ready', () async {
    final ev = _Events();
    addTearDown(ev.close);
    final worker = await SessionWorker.spawn(
      outbound: ev.port.sendPort,
      build: _namingBuilder(ev.port.sendPort),
    );
    await ev.waitFor(() => ev.ofKind(_readyKind).isNotEmpty);
    expect(ev.other, contains('built-in:mobissh-session-worker'));
    expect(Isolate.current.debugName, isNot('mobissh-session-worker'));
    await worker.dispose();
  });

  test('commands sent before the worker is up reach the host, in order', () async {
    final ev = _Events();
    addTearDown(ev.close);
    final worker = await SessionWorker.spawn(outbound: ev.port.sendPort);
    // Delivered immediately after spawn: the inbox port is not known yet, so
    // these are buffered and must arrive in order.
    for (final id in ['r1', 'r2', 'r3']) {
      worker.deliver(
        SftpListCommand(sessionId: 'nope', requestId: id, path: '~').toJson(),
      );
    }
    final errKind = SftpErrorEvent(
      sessionId: 's',
      requestId: 'x',
      message: 'm',
    ).toJson()['kind'] as String;
    await ev.waitFor(() => ev.ofKind(errKind).length == 3);
    expect(
      ev.ofKind(errKind).map((e) => e['requestId']).toList(),
      ['r1', 'r2', 'r3'],
    );
    await worker.dispose();
  });

  test('uiHello re-emits the ready event (#731)', () async {
    final ev = _Events();
    addTearDown(ev.close);
    final worker = await SessionWorker.spawn(outbound: ev.port.sendPort);
    await ev.waitFor(() => ev.ofKind(_readyKind).length == 1);
    worker.deliver(const SshUiHelloCommand().toJson());
    await ev.waitFor(() => ev.ofKind(_readyKind).length == 2);
    await worker.dispose();
  });

  test('attention post and cancel from the worker reach the task isolate notifier', () async {
    final ev = _Events();
    addTearDown(ev.close);
    final notifier = RecordingAttentionNotifier();
    final worker = await SessionWorker.spawn(
      outbound: ev.port.sendPort,
      notifier: notifier,
      build: _attentionBuilder,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (notifier.cancelled.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(notifier.posted.single.title, 'h - attention');
    expect(notifier.posted.single.tag, 'tag-h');
    expect(notifier.posted.single.payload, '{"sessionId":"s1"}');
    expect(notifier.posted.single.sourceWindow, 3);
    expect(notifier.posted.single.url, 'https://example.test/x');
    expect(notifier.cancelled, ['s1']);
    await worker.dispose();
  });

  test('dispose disposes the host and ends the worker', () async {
    final ev = _Events();
    addTearDown(ev.close);
    final worker = await SessionWorker.spawn(
      outbound: ev.port.sendPort,
      build: _disposeProbeBuilder(ev.port.sendPort),
    );
    await ev.waitFor(() => ev.ofKind(_readyKind).isNotEmpty);
    await worker.dispose();
    await ev.waitFor(() => ev.other.contains('host-disposed'));
    // A late command after dispose is dropped, not a crash.
    worker.deliver(const SshUiHelloCommand().toJson());
  });
}

// Builders capture ONLY a SendPort: the closure crosses Isolate.spawn, and a
// ReceivePort in its context is unsendable.
WorkerHostBuilder _namingBuilder(SendPort probe) =>
    (TaskSshGateway g, AttentionNotifier _) {
  probe.send('built-in:${Isolate.current.debugName}');
  return SessionHost(gateway: g);
};

SessionHost _attentionBuilder(TaskSshGateway g, AttentionNotifier n) {
  // Post then cancel in order, from inside the worker.
  n
      .post(
        const AttentionNotification(
          title: 'h - attention',
          body: 'b',
          tag: 'tag-h',
          payload: '{"sessionId":"s1"}',
          sourceWindow: 3,
          url: 'https://example.test/x',
        ),
      )
      .then((_) => n.cancel('s1'));
  return SessionHost(gateway: g);
}

WorkerHostBuilder _disposeProbeBuilder(SendPort probe) =>
    (TaskSshGateway g, AttentionNotifier _) => _DisposeProbeHost(g, probe);

class _DisposeProbeHost extends SessionHost {
  _DisposeProbeHost(TaskSshGateway g, this._probe) : super(gateway: g);

  final SendPort _probe;

  @override
  Future<void> dispose() async {
    await super.dispose();
    _probe.send('host-disposed');
  }
}
