// Per-session SFTP download transfer state (#1346 part A).
//
// The download belongs to the SESSION, not to the file browser screen: closing
// the browser (or switching to the terminal) only detaches the view, and the
// transfer keeps running, completes, publishes and fails here. Reopening the
// browser for the same session renders the running transfer's progress again.
//
// One download per session at a time (the browser's Slice 1 rule). The
// notifier subscribes to the session proxy's sftpEvents and handles only its
// own request ids, which carry a `#dl` infix so they never collide with the
// browser's per-instance listing ids (a reopened browser restarts its counter).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/session_messages.dart';
import '../services/sftp_download.dart';
import '../ssh/sftp_session.dart';
import '../ssh/ssh_session_proxy.dart';
import 'sessions.dart';

/// Coalesces the task's frequent download-progress events into bounded UI
/// rebuilds (#976). The old chunk path did one `setState` per chunk; the
/// streaming path can emit progress just as often, so throttle: emit at most
/// once per [minInterval] OR when progress advances by [minFraction] of the
/// total, and always the terminal 100%. Pure + deterministic (the caller passes
/// elapsed time) so it's unit-testable without a clock.
class DownloadProgressThrottle {
  DownloadProgressThrottle({
    this.minInterval = const Duration(milliseconds: 100),
    this.minFraction = 0.01,
  });

  final Duration minInterval;
  final double minFraction;

  Duration? _lastAt;
  int _lastDone = 0;

  /// Whether a progress update of [done]/[total] bytes at elapsed [now] warrants
  /// a rebuild. The first update and the terminal (done >= total) always emit.
  bool shouldEmit(int done, int total, Duration now) {
    if (total > 0 && done >= total) {
      _lastAt = now;
      _lastDone = done;
      return true;
    }
    final last = _lastAt;
    if (last == null) {
      _lastAt = now;
      _lastDone = done;
      return true;
    }
    final byTime = now - last >= minInterval;
    final byFraction =
        total > 0 && (done - _lastDone) >= (total * minFraction);
    if (byTime || byFraction) {
      _lastAt = now;
      _lastDone = done;
      return true;
    }
    return false;
  }
}

/// Lifecycle of one download (constitution art. 10: one explicit enum).
enum TransferState { running, done, failed }

/// One session's download. [location] is where a done transfer was published
/// (null if publishing failed); [error] is set only when [state] is failed.
@immutable
class DownloadTransfer {
  const DownloadTransfer({
    required this.requestId,
    required this.name,
    required this.remotePath,
    required this.target,
    this.received = 0,
    this.total,
    this.state = TransferState.running,
    this.error,
    this.location,
  });

  final String requestId;
  final String name;
  final String remotePath;
  final FileDownloadTarget target;
  final int received;
  final int? total;
  final TransferState state;
  final String? error;
  final String? location;

  bool get isRunning => state == TransferState.running;

  DownloadTransfer copyWith({
    int? received,
    int? total,
    TransferState? state,
    String? error,
    String? location,
  }) => DownloadTransfer(
    requestId: requestId,
    name: name,
    remotePath: remotePath,
    target: target,
    received: received ?? this.received,
    total: total ?? this.total,
    state: state ?? this.state,
    error: error ?? this.error,
    location: location ?? this.location,
  );
}

class DownloadTransferNotifier extends StateNotifier<DownloadTransfer?> {
  DownloadTransferNotifier(this.sessionId, this._proxyLookup) : super(null);

  final String sessionId;
  final SshSessionProxy? Function() _proxyLookup;

  StreamSubscription<SshTaskEvent>? _sub;

  /// The proxy the running download was started on, kept so [cancel] and
  /// [dispose] can reach the task without a provider read.
  SshSessionProxy? _proxy;
  DownloadProgressThrottle? _throttle;
  Stopwatch? _stopwatch;
  int _seq = 0;

  /// Start streaming [remotePath] task-side into [target] (#976): the file
  /// bytes never cross the isolate, only progress events. Returns false (and
  /// aborts nothing) when a download is already running or the session is gone.
  bool start({
    required String name,
    required String remotePath,
    required FileDownloadTarget target,
    int? total,
  }) {
    if (state?.isRunning ?? false) return false;
    final proxy = _proxyLookup();
    if (proxy == null) return false;
    _sub ??= proxy.sftpEvents.listen(_onEvent);
    _proxy = proxy;
    final reqId = '$sessionId#dl${_seq++}';
    _throttle = DownloadProgressThrottle();
    _stopwatch = Stopwatch()..start();
    state = DownloadTransfer(
      requestId: reqId,
      name: name,
      remotePath: remotePath,
      target: target,
      total: total,
    );
    proxy.sftpDownloadFile(
      requestId: reqId,
      remotePath: remotePath,
      localPath: target.localPath,
    );
    return true;
  }

  /// Cancel the running download (#1346): tell the task to stop reading (it
  /// closes the remote handle, deletes the partial and replies 'Cancelled'),
  /// stop tracking the request and delete the staging file. The task's
  /// cancelled reply no longer matches and is ignored.
  Future<void> cancel() async {
    final t = state;
    if (t == null || !t.isRunning) return;
    _proxy?.sftpCancel(requestId: t.requestId);
    _stopClock();
    state = null;
    await t.target.abort();
  }

  void _onEvent(SshTaskEvent event) {
    final t = state;
    if (t == null || !t.isRunning) return;
    switch (event) {
      case SftpDownloadProgressEvent() when event.requestId == t.requestId:
        final throttle = _throttle;
        final elapsed = _stopwatch?.elapsed ?? Duration.zero;
        if (throttle != null &&
            !throttle.shouldEmit(event.done, event.totalBytes, elapsed)) {
          return;
        }
        state = t.copyWith(
          received: event.done,
          total: event.totalBytes > 0 ? event.totalBytes : null,
        );
      case SftpDownloadDoneEvent() when event.requestId == t.requestId:
        unawaited(_onDone(t, event));
      case SftpErrorEvent() when event.requestId == t.requestId:
        _fail(t, event.message);
      default:
        break;
    }
  }

  Future<void> _onDone(DownloadTransfer t, SftpDownloadDoneEvent event) async {
    // #1225: the task's count must reach the server's size, or this is a
    // failure: abort the staged partial, never publish it as a success.
    final received = event.receivedBytes;
    if (received != null && received != event.totalBytes) {
      _fail(t, DownloadIncompleteException(received, event.totalBytes).toString());
      return;
    }
    _stopClock();
    // The task already wrote the whole file to the staging path; publish it into
    // the user-visible Downloads collection.
    String? location;
    try {
      location = await t.target.publish();
    } catch (_) {
      location = null;
    }
    if (!mounted) return;
    state = t.copyWith(
      received: event.totalBytes,
      total: event.totalBytes,
      state: TransferState.done,
      location: location,
    );
  }

  void _fail(DownloadTransfer t, String message) {
    _stopClock();
    unawaited(t.target.abort());
    state = t.copyWith(state: TransferState.failed, error: message);
  }

  void _stopClock() {
    _throttle = null;
    _stopwatch?.stop();
    _stopwatch = null;
  }

  /// The session closed (see [SessionsNotifier.close]): a running download is
  /// cancelled task-side and its staging file deleted.
  @override
  void dispose() {
    final t = state;
    if (t != null && t.isRunning) {
      _proxy?.sftpCancel(requestId: t.requestId);
      unawaited(t.target.abort());
    }
    _sub?.cancel();
    super.dispose();
  }
}

/// The session's download transfer, keyed by session id. Not auto-disposed: it
/// must outlive the file browser that started it. [SessionsNotifier.close]
/// invalidates it, so a closed session keeps no transfer entry (#1346).
final downloadTransferProvider =
    StateNotifierProvider.family<
      DownloadTransferNotifier,
      DownloadTransfer?,
      String
    >((ref, sessionId) {
      SshSessionProxy? lookup() {
        for (final e in ref.read(sessionsProvider).entries) {
          if (e.id == sessionId) return e.proxy;
        }
        return null;
      }

      return DownloadTransferNotifier(sessionId, lookup);
    });
