// Multi-session collection (#511).
//
// Each connection lives in its own [SessionEntry] (proxy + terminal +
// metadata). [SessionsNotifier] owns the map keyed by session id and tracks
// the active session.
//
// #533: the per-session `SshSessionController` instance was removed from
// SessionEntry. Sessions are now driven through [SshSessionProxy], which
// forwards commands across [TaskSshGateway] to a task-isolate-hosted
// `SessionHost`. The proxy's `output` stream is subscribed to each entry's
// `Terminal.write(...)` so PTY bytes flow UI-side without an in-UI
// `SSHClient`.
//
// Session id format matches the PWA convention:
//   `${host}:${port}:${username}:${createdAtMs}`
// — see `src/modules/connection.ts` (line ~602). The `createdAtMs` suffix
// lets us differentiate two attempts to the same target across time while the
// `host:port:username` prefix powers dedup (issue #511 acceptance bullet 1).

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../diagnostics/connect_trace.dart';
import '../services/link_verb.dart';
import '../platform/desktop.dart';
import '../ssh/jump_host.dart';
import '../ssh/ssh_connect_params.dart';
import '../ssh/ssh_session.dart';
import '../ssh/ssh_session_proxy.dart';
import '../storage/profiles_store.dart';
import 'keepalive_providers.dart';
import 'profiles_providers.dart';
import 'recent_sessions.dart';
import 'session_host_providers.dart';
import 'transfer_providers.dart';

/// One row in the session collection.
///
/// Holds the per-session proxy + terminal model. Hidden sessions stay
/// alive in the widget tree (rendered through `IndexedStack`) so their
/// scrollback continues to fill in the background.
class SessionEntry {
  SessionEntry({
    required this.id,
    required this.host,
    required this.port,
    required this.username,
    required this.proxy,
    required this.terminal,
    this.title,
    this.jumpHops = const [],
  });

  final String id;
  final String host;
  final int port;
  final String username;

  /// UI-side proxy. Forwards commands (`connect`, `disconnect`, `sendInput`,
  /// `sendResize`) across [TaskSshGateway] and exposes a [data] snapshot +
  /// state [stream] mirrored from the task isolate's controller.
  final SshSessionProxy proxy;

  final Terminal terminal;

  /// Subscription bridging proxy PTY output → terminal write. Cancelled on
  /// close.
  StreamSubscription<Uint8List>? outputSub;

  /// Optional human-friendly title from the saved profile (PWA `profile.title`
  /// mirror). When set, it's preferred over `username@host:port` for display
  /// in the AppBar and session menu (#518).
  final String? title;

  /// Jump hops the LIVE transport was built from, OUTERMOST-FIRST (#1183 R7,
  /// surfaced by #1189). Copied off the [SshConnectParams] this session was
  /// connected with — NOT re-read from the profile, whose `jumpIdentityKey`
  /// may have been edited since. Empty = a direct connection. Mutable so a
  /// revive that re-resolves the chain ([_reviveFromProfile]) keeps the
  /// displayed route honest about the transport that is actually up.
  List<SshConnectParams> jumpHops;

  /// Dedup key — matches the prefix of [id] before `createdAt`.
  String get profileKey => '$host:$port:$username';

  /// Human label shown in the AppBar / session menu. Prefer the saved
  /// profile title when present; fall back to `username@host:port` so
  /// ad-hoc connects still get a meaningful label (#518).
  String get label {
    final t = title;
    if (t != null && t.isNotEmpty) return t;
    return '$username@$host:$port';
  }
}

/// Immutable snapshot of the session collection. The notifier emits a fresh
/// copy on each mutation so Riverpod consumers re-render.
class SessionsState {
  const SessionsState({this.entries = const [], this.activeId});

  /// Insertion-ordered list of entries (tab strip renders in this order).
  final List<SessionEntry> entries;

  /// Currently focused session id, or null when the collection is empty.
  final String? activeId;

  SessionEntry? get active {
    if (activeId == null) return null;
    for (final e in entries) {
      if (e.id == activeId) return e;
    }
    return null;
  }

  /// The front-most session ENTRY — the one the user is looking at. Resolves
  /// [active] first; falls back to the first entry when [activeId] is null or
  /// references an entry that no longer exists. Unlike [active] this returns a
  /// tab whenever ANY exists, regardless of connection state, so callers can
  /// always recover the front-most session's id + HOST during a disconnect /
  /// transition (#936). Null only when the collection is empty.
  SessionEntry? get frontEntry {
    final a = active;
    if (a != null) return a;
    return entries.isEmpty ? null : entries.first;
  }

  /// Front-most session id (null only when the collection is empty). Used to
  /// propagate active-session state to the task isolate even while the
  /// front-most session is disconnected/transitioning (#936).
  String? get frontActiveId => frontEntry?.id;

  /// Front-most session HOST (null only when the collection is empty). Always
  /// derivable from the front-most entry regardless of connection state — a
  /// disconnect never clears [SessionEntry.host] (#936).
  String? get frontActiveHost => frontEntry?.host;

  bool get isEmpty => entries.isEmpty;
  int get length => entries.length;

  SessionsState copyWith({
    List<SessionEntry>? entries,
    String? activeId,
    bool clearActiveId = false,
  }) {
    return SessionsState(
      entries: entries ?? this.entries,
      activeId: clearActiveId ? null : (activeId ?? this.activeId),
    );
  }
}

/// Outcome of one "Reconnect all" batch (#959).
///
/// Both lists hold session ids. Membership is decided by the session's own
/// state TRANSITION after the reconnect was dispatched — not by whether the
/// dispatch returned — so a session that started reconnecting and then died is
/// correctly reported as failed. See [SessionsNotifier.reconnectAll].
class ReconnectAllResult {
  const ReconnectAllResult({required this.reconnected, required this.failed});

  /// Sessions that reached `connected`.
  final List<String> reconnected;

  /// Sessions that ended in a terminal drop, never settled, or could not be
  /// dispatched at all.
  final List<String> failed;

  int get total => reconnected.length + failed.length;
}

/// Owns the multi-session collection. Mutations are synchronous; SSH connect
/// runs against the per-entry proxy after `addOrActivate` returns.
class SessionsNotifier extends Notifier<SessionsState> {
  @override
  SessionsState build() => const SessionsState();

  /// Find an existing entry matching `host:port:username`.
  SessionEntry? findByProfile({
    required String host,
    required int port,
    required String username,
  }) {
    final key = '$host:$port:$username';
    for (final e in state.entries) {
      if (e.profileKey == key) return e;
    }
    return null;
  }

  /// Add a session for [params] or activate the existing entry that matches
  /// `host:port:username`. Returns the entry the caller should drive
  /// (`proxy.connect(...)` for a fresh entry; no-op for an existing one).
  ///
  /// The optional [title] carries the saved profile's display title (#518).
  /// When supplied, it becomes the entry's `label` (AppBar + session menu).
  ///
  /// The caller invokes connect explicitly — keeping connect out of this
  /// method means the notifier stays pure-state and easy to test.
  SessionEntry addOrActivate(SshConnectParams params, {String? title}) {
    final existing = findByProfile(
      host: params.host,
      port: params.port,
      username: params.username,
    );
    if (existing != null) {
      // Re-activating an existing entry: make sure the foreground task isolate
      // is running before the caller re-drives `proxy.connect`. If the entry
      // lingered after a disconnect that stopped the service (last session
      // gone), the re-connect command would otherwise hit a dead isolate and
      // stick at idle (#564). ensureStarted is idempotent.
      unawaited(ref.read(keepaliveServiceStarterProvider)());
      state = state.copyWith(activeId: existing.id);
      return existing;
    }
    // #539: start the foreground task isolate NOW, before the caller dispatches
    // `proxy.connect(...)`. The task isolate is where the `SessionHost` turns
    // the connect command into a real `SSHClient.connect`; if it isn't running,
    // `sendDataToTask` drops the command and the session deadlocks at `idle`.
    // The UI-side gateway buffers commands until the task signals readiness, so
    // it's safe to start the service and connect without awaiting startup here.
    ctrace('ui.sessions', 'addOrActivate: new session → ensureStarted()');
    unawaited(ref.read(keepaliveServiceStarterProvider)());
    final id =
        '${params.host}:${params.port}:${params.username}:${DateTime.now().millisecondsSinceEpoch}';
    final gateway = ref.read(taskSshGatewayProvider);
    final proxy = SshSessionProxy(sessionId: id, gateway: gateway);
    ctrace('ui.sessions', 'created proxy + gateway for id=$id');
    final terminal = Terminal(maxLines: 5000);
    final entry = SessionEntry(
      id: id,
      host: params.host,
      port: params.port,
      username: params.username,
      proxy: proxy,
      terminal: terminal,
      title: title,
      jumpHops: params.jumpHops,
    );
    // Bridge proxy PTY output bytes → terminal.write. The subscription lives
    // on the entry so close() can cancel it. Malformed UTF-8 is replaced
    // rather than thrown (same policy as `SshShell.attach`).
    entry.outputSub = proxy.output.listen((bytes) {
      try {
        terminal.write(utf8.decode(bytes, allowMalformed: true));
      } catch (_) {
        // Defensive — Terminal.write should not throw on valid UTF-8, but
        // we never want a PTY byte to crash the session.
      }
    });
    // Wire terminal keystrokes back through the proxy to the task isolate.
    //
    // #624: gate forwarding on a LIVE session. xterm's WheelFixMouseHandler
    // (#617) emits mouse-wheel SGR reports (`ESC[<64;x;yM`) through this same
    // `onOutput` path on a scroll gesture. When the PTY is dead
    // (soft_disconnected / reconnecting / failed / disconnected / idle /
    // connecting), there is no live shell consuming mouse mode, so those SGR
    // bodies would land at the (re-opened plain) shell as literal `64;x;yM`
    // text — exactly the garbage in the bug report. Dropping ALL terminal
    // output unless `connected` kills this regardless of any stale mouse-mode
    // on the xterm side, and typing into a dead PTY was never useful anyway.
    terminal.onOutput = (data) {
      if (proxy.data.state != SshSessionState.connected) return;
      proxy.sendInput(Uint8List.fromList(utf8.encode(data)));
    };
    terminal.onResize = (width, height, pixelWidth, pixelHeight) {
      proxy.sendResize(
        width,
        height,
        pixelWidth: pixelWidth,
        pixelHeight: pixelHeight,
      );
    };
    state = state.copyWith(entries: [...state.entries, entry], activeId: id);
    return entry;
  }

  /// Make [id] the active session. No-op if not present.
  void setActive(String id) {
    for (final e in state.entries) {
      if (e.id == id) {
        state = state.copyWith(activeId: id);
        return;
      }
    }
  }

  /// User-initiated FORCE reconnect of a dropped session (#817, Active Sessions
  /// UI Reconnect button). No-op when [id] is unknown.
  ///
  /// Two things must happen for a dropped session to genuinely revive on device:
  ///
  /// 1. RESTART the foreground task isolate. Disconnecting the LAST live session
  ///    drives the keepalive connected-count to 0, which STOPS the foreground
  ///    service — tearing down the task isolate (and its `SessionHost`, with the
  ///    controller's held params + creds). The UI↔task gateway goes not-ready, so
  ///    a bare command would BUFFER against a dead isolate forever (the device
  ///    bug the emulator gate caught). `ensureStarted()` respawns the isolate;
  ///    the gateway re-handshakes to ready and flushes buffered commands. It is
  ///    idempotent, so when the service is still up this is a harmless no-op.
  ///
  /// 2. Re-establish the SSH session. When the isolate was torn down, the fresh
  ///    `SessionHost` has NO record of the session — `SshReconnectCommand` would
  ///    no-op (`_sessions[id]` is null) because the held params died with it. So
  ///    we re-resolve credentials from the matching saved profile's vault entry
  ///    (silent — no user prompt, mirroring the PWA `reconnect-recent` path) and
  ///    re-issue a full `connect` on the SAME proxy/session id. The task-side
  ///    `_handleConnect` rehosts + connects when the session is gone, or routes
  ///    the connect to `reconnectNow()` when the session survived but dropped.
  ///    Falls back to the bare `proxy.reconnect()` (held-params fast path) for an
  ///    ad-hoc session with no resolvable saved creds.
  void reconnect(String id) {
    SessionEntry? entry;
    for (final e in state.entries) {
      if (e.id == id) {
        entry = e;
        break;
      }
    }
    final e = entry;
    if (e == null) return;
    // #959: the keepalive start is the one place `reconnect` could throw
    // SYNCHRONOUSLY (a provider build / starter that blows up). Unguarded, that
    // throw escaped this method AND the caller's "Reconnect all" for-loop, so
    // every session after the failing one was silently skipped. It is a
    // best-effort prelude — the revive below is what actually matters.
    try {
      unawaited(ref.read(keepaliveServiceStarterProvider)());
    } catch (_) {
      // Service start failed; the revive still runs (and reports its own state).
    }
    unawaited(_reviveFromProfile(e));
  }

  /// #1235: step one of re-trusting a CHANGED host key — forget the stored key
  /// behind session [id]'s mismatch, then reconnect. The reconnect meets the
  /// ordinary first-contact prompt, so the new key still needs an explicit
  /// accept. No-op when the session has no mismatch.
  Future<void> forgetHostKeyAndReconnect(String id) async {
    for (final e in state.entries) {
      if (e.id != id) continue;
      if (e.proxy.data.hostKeyMismatch == null) return;
      // Start the service FIRST. A failed first connect stops it, and the dying
      // isolate's last `closed` event can flip the gateway back to ready, so a
      // forget sent before the restart goes to a dead transport (seen on the
      // fleet emulator). After the start it rides the same live channel as the
      // reconnect's connect, ahead of it.
      try {
        await ref.read(keepaliveServiceStarterProvider)();
      } catch (_) {
        // Same best-effort prelude as [reconnect]; the forget still goes out.
      }
      if (e.proxy.forgetHostKey()) reconnect(id);
      return;
    }
  }

  /// Reconnect every session in [ids] INDEPENDENTLY and report what actually
  /// happened (#959).
  ///
  /// The plain fire-and-forget loop the "Reconnect all" affordances used had two
  /// defects: one session's throw aborted the rest, and nothing observed the
  /// outcome, so a batch where one machine refused to come back looked exactly
  /// like a batch where every machine came back.
  ///
  /// This is an ADDITIVE seam over [reconnect] — the single-session callers keep
  /// the unchanged fire-and-forget `void` contract. Per session it:
  ///   1. subscribes to the proxy's state stream BEFORE dispatching, so a fast
  ///      settle can't be missed;
  ///   2. dispatches through [reconnect] inside a try/catch (isolation);
  ///   3. resolves on the next TERMINAL TRANSITION — `connected` is a success,
  ///      `failed`/`disconnected` is a failure. A reconnect that merely STARTS
  ///      is not a reconnect that succeeded, so the outcome is read off the
  ///      state stream, never off the return of the call.
  /// A session that never settles within [settleTimeout] counts as failed —
  /// that is the "one machine hangs the whole set" case the owner reported.
  /// Unknown ids count as failed (the session vanished mid-batch).
  Future<ReconnectAllResult> reconnectAll(
    Iterable<String> ids, {
    Duration settleTimeout = const Duration(seconds: 45),
  }) async {
    // Dispatch every session first (each `_reconnectAndSettle` runs
    // synchronously up to its first await), THEN await the outcomes — so the
    // batch is genuinely concurrent, not a serial chain.
    final pending = <String, Future<bool>>{
      for (final id in ids) id: _reconnectAndSettle(id, settleTimeout),
    };
    final reconnected = <String>[];
    final failed = <String>[];
    for (final entry in pending.entries) {
      if (await entry.value) {
        reconnected.add(entry.key);
      } else {
        failed.add(entry.key);
      }
    }
    return ReconnectAllResult(reconnected: reconnected, failed: failed);
  }

  /// Reconnect [id] and resolve true once it reaches `connected`, false on a
  /// terminal drop or [timeout]. See [reconnectAll].
  Future<bool> _reconnectAndSettle(String id, Duration timeout) async {
    SessionEntry? entry;
    for (final e in state.entries) {
      if (e.id == id) {
        entry = e;
        break;
      }
    }
    final target = entry;
    if (target == null) return false;
    final settled = Completer<bool>();
    void resolve(bool ok) {
      if (!settled.isCompleted) settled.complete(ok);
    }

    // Consumer before the signal: subscribe BEFORE dispatching so a session that
    // settles immediately still reports its outcome.
    final sub = target.proxy.stream.listen((data) {
      if (data.state == SshSessionState.connected) {
        resolve(true);
      } else if (data.state == SshSessionState.failed ||
          data.state == SshSessionState.disconnected) {
        resolve(false);
      }
      // connecting / authenticating / awaitingHostKey / softDisconnected /
      // reconnecting / idle are in-flight — keep waiting.
    });
    try {
      reconnect(id);
    } catch (_) {
      // ISOLATION: one session's dispatch failure is that session's failure,
      // never the batch's.
      resolve(false);
    }
    try {
      return await settled.future.timeout(timeout, onTimeout: () => false);
    } finally {
      await sub.cancel();
    }
  }

  /// Re-resolve [entry]'s credentials from its saved profile and re-issue a full
  /// connect, so a session whose task-side host was torn down (last-session drop
  /// stopped the foreground service) can be rebuilt without prompting the user
  /// (#817). Falls back to the held-params `proxy.reconnect()` when no matching
  /// profile / stored credentials exist. Guarded + fire-and-forget: any failure
  /// degrades to the bare reconnect rather than wedging the UI.
  Future<void> _reviveFromProfile(SessionEntry entry) async {
    try {
      final profiles = await ref.read(profilesStoreProvider).load();
      SavedProfile? match;
      for (final p in profiles) {
        if (p.identityKey == entry.profileKey) {
          match = p;
          break;
        }
      }
      if (match == null) {
        entry.proxy.reconnect();
        return;
      }
      final secrets = ref.read(secretsStoreProvider);
      final creds = await loadProfileCredentials(secrets, match);
      final wantsKey =
          match.authType == 'key' ||
          (match.authType == null &&
              (creds.privateKey != null && creds.privateKey!.isNotEmpty));
      final SshAuth? auth;
      if (wantsKey &&
          creds.privateKey != null &&
          creds.privateKey!.isNotEmpty) {
        auth = SshAuth.key(
          Uint8List.fromList(utf8.encode(creds.privateKey!)),
          passphrase: (creds.passphrase == null || creds.passphrase!.isEmpty)
              ? null
              : creds.passphrase,
        );
      } else if (!wantsKey &&
          creds.password != null &&
          creds.password!.isNotEmpty) {
        auth = SshAuth.password(creds.password!);
      } else {
        auth = null;
      }
      if (auth == null) {
        // No stored secret to re-supply — fall back to held-params reconnect
        // (works when the task-side session survived the drop).
        entry.proxy.reconnect();
        return;
      }
      // #1136: force — this is the user's Reconnect and may target a session
      // that is still CONNECTED; without
      // the bit the host dedups the connect into a state sync and nothing
      // happens.
      // #1183: a revived session must re-dial its jump chain too — connecting
      // DIRECT would route it somewhere the profile never asked for. A chain
      // that can't be resolved throws into the catch below, which degrades to
      // the held-params reconnect rather than a wrong-route connect.
      final revivedHops = await resolveJumpHopParams(
        profile: match,
        all: profiles,
        secrets: secrets,
      );
      // #1189: the route the session is ACTUALLY on is what the route icon
      // shows, so a revive that re-dials a re-pointed chain updates it too.
      entry.jumpHops = revivedHops;
      entry.proxy.connect(
        SshConnectParams(
          host: entry.host,
          port: entry.port,
          username: entry.username,
          auth: auth,
          jumpHops: revivedHops,
        ),
        title: entry.title,
        force: true,
      );
      // #1047: re-arm the profile's default port forwards. When the foreground
      // isolate was torn down (last-session drop) the fresh SessionHost has no
      // forward config, so the reconnect must re-send it. Idempotent when the
      // hosted session survived (keyed by localPort).
      for (final fwd in match.forwards) {
        entry.proxy.forwardAdd(
          localPort: fwd.localPort,
          remoteHost: fwd.remoteHost,
          remotePort: fwd.remotePort,
        );
      }
    } catch (_) {
      // Best-effort: degrade to the bare held-params reconnect.
      entry.proxy.reconnect();
    }
  }

  /// Remove an entry and dispose its proxy + terminal. If the active
  /// session was removed, pick the next remaining entry (or null) as active.
  void close(String id) {
    final remaining = <SessionEntry>[];
    SessionEntry? removed;
    for (final e in state.entries) {
      if (e.id == id) {
        removed = e;
      } else {
        remaining.add(e);
      }
    }
    if (removed == null) return;
    // Recent Sessions parity (#796, PWA #385): closing a session removes its
    // identity from the recents list, mirroring the PWA `state.ts` close
    // effect. Fully guarded + fire-and-forget: recents are a convenience and
    // must never wedge teardown. Any failure (e.g. SharedPreferences binding
    // not initialized in a pure-notifier unit test) is swallowed rather than
    // surfaced as an unhandled async error.
    _removeFromRecents(removed.host, removed.port, removed.username);
    // Dispose async work (proxy.disconnect/close) without blocking the
    // state update. Errors during teardown shouldn't wedge the UI.
    removed.outputSub?.cancel();
    removed.outputSub = null;
    // #1346: the session's download dies with it. Invalidate disposes the
    // notifier, which cancels a running transfer task-side before the
    // disconnect below; a later read for this id starts empty.
    ref.invalidate(downloadTransferProvider(id));
    removed.proxy.disconnect();
    unawaited(removed.proxy.dispose());
    removed.terminal.onOutput = null;
    removed.terminal.onResize = null;

    String? newActive = state.activeId;
    if (state.activeId == id) {
      newActive = remaining.isEmpty ? null : remaining.first.id;
    }
    state = SessionsState(entries: remaining, activeId: newActive);
  }

  /// Drop a closed session's identity from the recent-sessions list (#796).
  /// Wrapped in a guarded async closure with a swallowing `catchError` so the
  /// pure-state `close` contract holds even in unit tests that never init the
  /// SharedPreferences binding — the recents removal is best-effort.
  void _removeFromRecents(String host, int port, String username) {
    Future<void>(() async {
      final store = ref.read(recentSessionsStoreProvider);
      await store.remove(host: host, port: port, username: username);
      ref.invalidate(recentSessionsProvider);
    }).catchError((Object _) {
      // Best-effort only — recents are a convenience, never a teardown blocker.
    });
  }
}

/// Fires a profile's "initial command" (#558) exactly once per session, when
/// the PTY shell first becomes ready — NOT on the bare `connected` STATE.
///
/// #619: gating on `connected` raced the shell open. The task-side shell
/// (`session_host.dart` `_ensureShell`) opens ASYNCHRONOUSLY after `connected`;
/// on a slow host (the owner's "ra-server") the command's `sendInput` reached
/// the task before `hosted.shell` was wired, so `_handleInput` dropped the
/// bytes into scrollback instead of the live shell — the command silently
/// vanished. Fast hosts opened the shell in time and the command landed,
/// explaining the per-host inconsistency. We now wait for the task's explicit
/// shell-ready signal ([SshSessionProxy.shellReady]) so stdin is provably
/// writable before we send.
///
/// The command is sent UI-side through the existing PTY input path
/// (`proxy.sendInput(utf8.encode(cmd + "\n"))`) — deliberately NOT through
/// `session_host.dart` / `ssh_session.dart`, which are owned by the parallel
/// SFTP work. Sending via the proxy is equivalent to the user typing the
/// command into the terminal and pressing Enter.
///
/// The once-only guard is the crux: the merged reconnect work (#551) re-opens
/// the shell on resume, which RE-EMITS shell-ready. Without a guard the command
/// would re-run on every background→resume / reconnect. We track which session
/// ids have already fired in [_fired]; a fired id never fires again for the
/// life of the runner, regardless of how many shell-ready ticks arrive.
class InitialCommandRunner {
  /// [reattachOnReconnect] (#1317 I1, iOS): the app is suspended in the
  /// background, the socket dies, and a resume reconnect opens a FRESH login
  /// shell that is no longer inside tmux. When true, a tmux attach this runner
  /// sent (profile initial command or link verb) is re-sent on every later
  /// shell-ready for that session. Off elsewhere: Android keeps the task
  /// isolate's connection alive, so behaviour there is unchanged.
  InitialCommandRunner({this.reattachOnReconnect = false});

  final bool reattachOnReconnect;

  /// Live re-attach listeners, keyed by session id (see [_rememberAttach]).
  final Map<String, StreamSubscription<void>> _reattachSubs = {};

  /// Session ids whose initial command has already been sent. Keyed by the
  /// full session id (`host:port:user:createdAtMs`) so two distinct connects
  /// to the same target each get their own one-shot.
  final Set<String> _fired = <String>{};

  /// Still-armed shell-ready listeners, keyed by session id so [cancel] can
  /// drop every outstanding arm for ONE session (R25, #1149).
  final Map<String, List<StreamSubscription<void>>> _subs = {};

  /// Times [sendNow] ran per session id. Test seam (#1149 A11).
  final Map<String, int> _sendNowCounts = {};

  /// True once the initial command has fired for [sessionId]. Test seam.
  bool hasFired(String sessionId) => _fired.contains(sessionId);

  /// How many times [sendNow] sent to [sessionId]. Test seam.
  int sendNowCount(String sessionId) => _sendNowCounts[sessionId] ?? 0;

  /// Arm a one-shot: when [proxy] reports the PTY shell is ready (#619), send
  /// `command + "\n"` through its input path. No-op when [command] is empty
  /// or the session has already fired.
  ///
  /// Gating on shell-ready (not the bare `connected` state) is the fix for the
  /// slow-host drop: the task-side shell opens asynchronously after `connected`
  /// and `_handleInput` discards input that arrives before the shell is wired.
  ///
  /// If the proxy is ALREADY `connected` at arm time (e.g. a dedup re-activate
  /// of a live session whose shell is long since open), this does NOT arm — the
  /// command applies to a fresh connect only, matching the PWA's "run after the
  /// shell opens" behavior and the acceptance bullet "does not re-run on
  /// resume". A live session won't re-tick shell-ready unless it reconnects, and
  /// the one-shot guard would suppress that anyway, but skipping the arm keeps
  /// the intent explicit.
  ///
  /// [onSent] (#1211) runs right after the command went into the PTY, inside
  /// the same shell-ready tick — the link's tmux window select hangs off it so
  /// it is ordered after the attach line, never on a timer.
  void arm({
    required String sessionId,
    required SshSessionProxy proxy,
    required String? command,
    void Function()? onSent,
  }) {
    final cmd = command?.trim() ?? '';
    if (cmd.isEmpty) return;
    if (_fired.contains(sessionId)) return;
    // Already connected when armed → this is a re-activate of a live session,
    // not a fresh connect. Don't fire (and don't arm a listener that would
    // fire on a future reconnect's shell re-open).
    if (proxy.data.state == SshSessionState.connected) return;

    late final StreamSubscription<void> sub;
    sub = proxy.shellReady.listen((_) {
      if (_fired.contains(sessionId)) return;
      _fired.add(sessionId);
      ctrace('ui.initcmd', 'firing initial command for sid=$sessionId');
      proxy.sendInput(Uint8List.fromList(utf8.encode('$cmd\n')));
      // One-shot: stop listening so a later reconnect shell re-open (#551)
      // can't re-trigger.
      sub.cancel();
      _subs[sessionId]?.remove(sub);
      _rememberAttach(sessionId, proxy, cmd);
      onSent?.call();
    });
    _subs.putIfAbsent(sessionId, () => []).add(sub);
  }

  /// R25 (#1149): drop every still-armed listener for [sessionId] so a link
  /// verb armed next is the ONE command that connect runs — otherwise a
  /// connect that never reached shell-ready would leave the profile's
  /// `initialCommand` arm behind and a later shell-ready would run both.
  void cancel(String sessionId) {
    _reattachSubs.remove(sessionId)?.cancel();
    final subs = _subs.remove(sessionId);
    if (subs == null) return;
    for (final s in subs) {
      s.cancel();
    }
  }

  /// R23(b) (#1149): send a link verb into an ALREADY-LIVE session, once per
  /// call, immediately — no shell-ready arm, and deliberately NOT gated by
  /// [_fired]: the one-shot guard exists to stop the SAME arm re-firing on a
  /// reconnect re-open, whereas each call here is a separate link the user
  /// just confirmed in the terminal (`link-verb-run`), and a live session may
  /// legitimately receive another link later. The guard is the tap.
  ///
  /// Takes the typed [LinkVerbCommand] only — never a String — so the raw
  /// link value has no path into the PTY (R22).
  void sendNow({
    required String sessionId,
    required SshSessionProxy proxy,
    required LinkVerbCommand command,
  }) {
    _sendNowCounts[sessionId] = sendNowCount(sessionId) + 1;
    ctrace('ui.initcmd', 'sendNow link verb for sid=$sessionId');
    proxy.sendInput(Uint8List.fromList(utf8.encode('${command.commandLine}\n')));
    if (command is TmuxAttach) {
      markTmuxAttached(sessionId, command.name, proxy);
      // Canonical form built from the validated name, never the sent text.
      _rememberAttach(
          sessionId, proxy, 'tmux new-session -A -s ${command.name}');
    }
  }

  /// A tmux-attach command that was just sent; re-send it on each LATER
  /// shell-ready (a reconnect re-opened the shell) when [reattachOnReconnect].
  /// Only a single attach command is repeated (never `tmux a; ./deploy.sh`):
  /// a profile's raw text must pass [isSingleTmuxAttachCommand].
  void _rememberAttach(String sessionId, SshSessionProxy proxy, String cmd) {
    if (!reattachOnReconnect || !isSingleTmuxAttachCommand(cmd)) return;
    _reattachSubs.remove(sessionId)?.cancel();
    // Added while the current shell-ready is being delivered: a broadcast
    // stream does not deliver that in-flight event to it, so it only sees
    // the NEXT (reconnect) one.
    _reattachSubs[sessionId] = proxy.shellReady.listen((_) {
      ctrace('ui.initcmd', 're-attaching tmux after reconnect sid=$sessionId');
      proxy.sendInput(Uint8List.fromList(utf8.encode('$cmd\n')));
    });
  }

  /// #1211: the tmux session a link verb attached [sessionId]'s CURRENT shell
  /// to, so a later `window=` link for the same tmux session selects without
  /// re-attaching (and without the R23 confirm — nothing is typed). Only
  /// link-sent attaches are known; anything else takes the R23 path.
  final Map<String, String> _tmuxAttached = {};
  final Map<String, StreamSubscription<void>> _tmuxAttachedSubs = {};

  /// The tmux session a link attached [sessionId]'s current shell to, or null.
  String? tmuxAttachedTo(String sessionId) => _tmuxAttached[sessionId];

  /// Record that [sessionId]'s shell was just told to attach to tmux session
  /// [name]. The NEXT shell-ready drops it: a reconnect opens a fresh login
  /// shell that is no longer inside tmux. (A broadcast stream does not
  /// deliver the in-flight event to a listener added during it, so calling
  /// this from [arm]'s `onSent` is safe.)
  void markTmuxAttached(
      String sessionId, String name, SshSessionProxy proxy) {
    _tmuxAttached[sessionId] = name;
    _tmuxAttachedSubs.remove(sessionId)?.cancel();
    _tmuxAttachedSubs[sessionId] = proxy.shellReady.listen((_) {
      _tmuxAttached.remove(sessionId);
      _tmuxAttachedSubs.remove(sessionId)?.cancel();
    });
  }

  /// Cancel any still-armed listeners. Fired runners have already self-
  /// cancelled; this cleans up sessions whose shell never opened.
  void dispose() {
    for (final s in _reattachSubs.values) {
      s.cancel();
    }
    _reattachSubs.clear();
    for (final s in _tmuxAttachedSubs.values) {
      s.cancel();
    }
    _tmuxAttachedSubs.clear();
    for (final subs in _subs.values) {
      for (final s in subs) {
        s.cancel();
      }
    }
    _subs.clear();
  }
}

/// True when [cmd] attaches to (or creates and attaches) a tmux session:
/// `tmux attach|a|at|attach-session ...` or `tmux new[-session] ... -A ...`,
/// optionally behind `exec`. Anything else is not repeated on reconnect.
bool isTmuxAttachCommand(String cmd) => RegExp(
      r'^\s*(exec\s+)?tmux\s+(?:(?:a|at|attach|attach-session)(?:\s|$)|new(?:-session)?\s(?:.*\s)?-A\b)',
    ).hasMatch(cmd);

/// [isTmuxAttachCommand] AND nothing else: every token is a plain word, so no
/// `;`, `&`, `|`, backtick, `$(`, redirect or newline can ride along and be
/// replayed on each resume (0.1.14 audit).
bool isSingleTmuxAttachCommand(String cmd) =>
    isTmuxAttachCommand(cmd) &&
    RegExp(r'^[ \t]*(exec[ \t]+)?tmux([ \t]+[A-Za-z0-9_.:@%=+-]+)*[ \t]*$').hasMatch(cmd);

/// App-wide [InitialCommandRunner]. A single instance so the once-only guard
/// survives form rebuilds and the "New session" push/pop lifecycle — a new
/// `ConnectForm` state must not get a fresh guard set and re-fire.
final initialCommandRunnerProvider = Provider<InitialCommandRunner>((ref) {
  final runner = InitialCommandRunner(
    reattachOnReconnect: ref.watch(isIOSProvider),
  );
  ref.onDispose(runner.dispose);
  return runner;
});

/// Top-level provider for the session collection.
final sessionsProvider = NotifierProvider<SessionsNotifier, SessionsState>(
  SessionsNotifier.new,
);

/// Active session id (null when no sessions exist).
final activeSessionIdProvider = Provider<String?>((ref) {
  return ref.watch(sessionsProvider).activeId;
});

/// Active [SessionEntry] (null when no sessions exist).
final activeSessionEntryProvider = Provider<SessionEntry?>((ref) {
  return ref.watch(sessionsProvider).active;
});

/// #741: whether the soft keyboard was UP at the moment the active session last
/// changed (an app-level session-bar swipe-switch).
///
/// A session-bar swipe-switch must leave the keyboard state UNCHANGED — if it
/// was up it must stay up so the bar doesn't jump down out from under the
/// swiping finger. But the terminal's keyboard state lives in the flterm
/// `TerminalController` inside each per-session [GhosttyTerminalView] (created in
/// initState), which the session bar / [SessionsNotifier] cannot reach. So the
/// OUTGOING view (the one losing active status) writes its keyboard-up state
/// here as it stops being active, and the INCOMING view (the one becoming
/// active) reads it to decide whether to re-show the keyboard on the
/// newly-active terminal. Defaults false (keyboard down) so a cold first
/// activation never auto-pops the IME.
final sessionSwitchKeyboardWasUpProvider = StateProvider<bool>((ref) => false);
