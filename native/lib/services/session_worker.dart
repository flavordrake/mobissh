// SSH session work in a plain Dart worker isolate, off Android's main thread (#1340).
//
// Since Flutter 3.29, every FlutterEngine on Android runs its root isolate on the
// platform (main) thread, the foreground-task engine included, and Flutter 3.44
// ignores the DisableMergedPlatformUIThread opt-out in release builds. With the
// SessionHost in that root isolate, the pure-Dart SSH decryption of a 100 MiB
// download kept the main thread busy for the whole transfer (96.3% of the
// process CPU, download_main_thread_1340_test.dart): Android's "isn't
// responding" dialog. An isolate made with Isolate.spawn runs on the Dart VM's
// thread pool, never on the platform thread, so the host lives here instead.
//
// The foreground task isolate stays the service anchor: it receives the UI's
// commands (TaskHandler.onReceiveData) and forwards them to the worker in order.
// The worker sends events to the UI itself (sendDataToMain resolves the UI port
// through IsolateNameServer, which is process-wide). Plugin calls from the host
// (shared_preferences) go through BackgroundIsolateBinaryMessenger, bound to the
// task engine's token. Attention notifications are the exception: the
// notifications plugin registers a method-call handler, which a background
// isolate cannot do, so the worker relays post/cancel to the task isolate
// ([RelayAttentionNotifier]), which owns the real notifier.
//
// Rejected: a second SSH login per file transfer in its own isolate (logs in
// twice, breaks jump hosts and keyboard-interactive, and heavy terminal output
// would still block the main thread).

import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/services.dart';

import '../diagnostics/connect_trace.dart';
import 'session_attention_notification.dart';
import 'session_host.dart';
import 'session_messages.dart';
import 'task_ssh_gateway.dart';

/// Builds the worker's [SessionHost]. Runs INSIDE the worker isolate, so it is
/// sent across [Isolate.spawn] (allowed within one isolate group). [notifier]
/// relays to the task isolate's real notifier.
typedef WorkerHostBuilder =
    SessionHost Function(TaskSshGateway gateway, AttentionNotifier notifier);

SessionHost defaultWorkerHostBuilder(
  TaskSshGateway gateway,
  AttentionNotifier notifier,
) => SessionHost(
  gateway: gateway,
  // #840: attention notifications come from the session side, which is always
  // alive while a session is.
  attentionNotifier: notifier,
);

/// Worker-side [AttentionNotifier]: hands post/cancel to the task isolate.
/// Fire-and-forget, so a slow platform call never delays session events.
class RelayAttentionNotifier implements AttentionNotifier {
  RelayAttentionNotifier(this._to);

  final SendPort _to;

  @override
  Future<void> post(AttentionNotification n) async => _to.send(<String, Object?>{
    'attention': 'post',
    'title': n.title,
    'body': n.body,
    'tag': n.tag,
    'payload': n.payload,
    'sourceWindow': n.sourceWindow,
    'url': n.url,
  });

  @override
  Future<void> cancel(String sessionId) async =>
      _to.send(<String, Object?>{'attention': 'cancel', 'sessionId': sessionId});
}

/// Control message that asks the worker to dispose its host and exit.
const String kWorkerDispose = '__sessionWorkerDispose';

/// Task-side transport whose outbound goes to a [SendPort] instead of the UI
/// (tests observe the worker's events this way).
class PortTaskTransport extends TaskSideFftTransport {
  PortTaskTransport(this._out);

  final SendPort _out;

  @override
  void send(Object payload) => _out.send(payload);
}

class _WorkerArgs {
  const _WorkerArgs(this.reply, this.token, this.build, this.outbound);

  /// Receives the worker's inbox [SendPort], then the dispose acknowledgement.
  final SendPort reply;

  /// The task engine's root isolate token, for plugin calls; null in tests.
  final RootIsolateToken? token;
  final WorkerHostBuilder build;

  /// Where events go: null means the UI (sendDataToMain).
  final SendPort? outbound;
}

void _workerMain(_WorkerArgs args) {
  final token = args.token;
  if (token != null) {
    BackgroundIsolateBinaryMessenger.ensureInitialized(token);
    DartPluginRegistrant.ensureInitialized();
  }
  final out = args.outbound;
  final transport = out == null ? TaskSideFftTransport() : PortTaskTransport(out);
  final gateway = TaskSideForegroundGateway(transport: transport);
  // The host announces readiness in its constructor (#539).
  final host = args.build(gateway, RelayAttentionNotifier(args.reply));
  final inbox = ReceivePort();
  inbox.listen((Object? data) async {
    if (data == kWorkerDispose) {
      // Quiet first: once the service is stopping, the UI has marked it
      // stopped, and any late event would read as a fresh readiness signal.
      await gateway.dispose();
      try {
        await host.dispose();
      } catch (e) {
        ctrace('task.worker', 'dispose failed — $e');
      }
      inbox.close();
      args.reply.send(kWorkerDispose);
      return;
    }
    if (data == null) return;
    // #731: a fresh UI gateway bound to an already-running service re-asks for
    // the readiness handshake that the host's constructor sent once.
    final kind = data is Map ? (data['kind'] ?? data['type']) : null;
    if (kind == SshTaskCommandKind.uiHello.name) {
      gateway.send(const SshTaskReadyEvent().toJson());
      return;
    }
    transport.deliver(data);
  });
  args.reply.send(inbox.sendPort);
}

/// The foreground-task side of the worker: spawns it, forwards UI commands in
/// arrival order (buffering until the worker's inbox is known) and disposes it.
class SessionWorker {
  SessionWorker._(this._isolate, this._replies, this._notifier);

  final Isolate _isolate;
  final ReceivePort _replies;

  /// The real notifier the worker's relay calls into; null drops them (tests).
  final AttentionNotifier? _notifier;
  SendPort? _inbox;
  final List<Object> _pending = [];
  Completer<void>? _disposed;

  /// Spawn the worker. [token] is the task engine's [RootIsolateToken]; tests
  /// pass none plus an [outbound] port and a stub [build].
  static Future<SessionWorker> spawn({
    RootIsolateToken? token,
    WorkerHostBuilder build = defaultWorkerHostBuilder,
    SendPort? outbound,
    AttentionNotifier? notifier,
  }) async {
    final replies = ReceivePort();
    final isolate = await Isolate.spawn(
      _workerMain,
      _WorkerArgs(replies.sendPort, token, build, outbound),
      debugName: 'mobissh-session-worker',
    );
    final worker = SessionWorker._(isolate, replies, notifier);
    replies.listen(worker._onReply);
    return worker;
  }

  void _onReply(Object? msg) {
    if (msg is SendPort) {
      _inbox = msg;
      for (final p in _pending) {
        msg.send(p);
      }
      _pending.clear();
    } else if (msg == kWorkerDispose) {
      _disposed?.complete();
    } else if (msg is Map && msg['attention'] != null) {
      unawaited(_relayAttention(msg));
    }
  }

  Future<void> _relayAttention(Map<Object?, Object?> msg) async {
    final notifier = _notifier;
    if (notifier == null) return;
    try {
      if (msg['attention'] == 'cancel') {
        await notifier.cancel(msg['sessionId']! as String);
      } else {
        await notifier.post(
          AttentionNotification(
            title: msg['title']! as String,
            body: msg['body']! as String,
            tag: msg['tag']! as String,
            payload: msg['payload']! as String,
            sourceWindow: msg['sourceWindow'] as int?,
            url: msg['url'] as String?,
          ),
        );
      }
    } catch (e) {
      ctrace('task.worker', 'attention ${msg['attention']} failed — $e');
    }
  }

  /// Forward one UI command to the worker.
  void deliver(Object data) {
    final inbox = _inbox;
    if (inbox == null) {
      _pending.add(data);
    } else {
      inbox.send(data);
    }
  }

  /// Dispose the worker's host (closing every session), then end the isolate.
  /// Waits at most [timeout] for the host; the isolate is killed either way.
  Future<void> dispose({Duration timeout = const Duration(seconds: 5)}) async {
    final done = _disposed ??= Completer<void>();
    deliver(kWorkerDispose);
    try {
      await done.future.timeout(timeout);
    } on TimeoutException {
      ctrace('task.worker', 'dispose timed out after $timeout; killing');
    }
    _replies.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}
