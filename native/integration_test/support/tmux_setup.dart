// Deterministic tmux-with-mouse setup for on-emulator tests (#1352).
//
// The blind `tmux kill-server; tmux set -g mouse on \; new -s X` typed into
// the PTY raced the shell banner and the dying old tmux server, so mouse
// tracking intermittently never engaged (detect_paint_freeze, gutter_copy
// failed this way while gating #1346). golden_flow_tui fixed it in c26e431;
// this is that setup in one place. Each step waits on its own observable:
// old server gone (exec), the PTY shell answers, our client attached (exec),
// then mouse on over exec until the terminal reports tracking.

import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flterm/flterm.dart' hide Key;
import 'package:flutter_test/flutter_test.dart';

/// Run [cmd] on test-sshd over a separate exec channel (the adb-reverse
/// bridge on 127.0.0.1:2222), independent of the PTY under test.
Future<String> tmuxServerExec(String cmd) async {
  final c = SSHClient(
    await SSHSocket.connect('127.0.0.1', 2222),
    username: 'testuser',
    onPasswordRequest: () => 'testpass',
  );
  try {
    return utf8.decode(await c.run(cmd)).trim();
  } finally {
    c.close();
  }
}

/// Start tmux session [session] in the PTY behind [send]/[out] with mouse on,
/// and fail the test unless [mouseTracking] reports tracking.
Future<void> startTmuxWithMouse(
  WidgetTester tester, {
  required void Function(String) send,
  required List<int> out,
  required MouseTracking Function() mouseTracking,
  required String session,
}) async {
  await tmuxServerExec('tmux kill-server 2>/dev/null; true');

  var shellUp = false;
  for (var attempt = 0; attempt < 6 && !shellUp; attempt++) {
    final from = out.length;
    // Only the shell's evaluation prints 42 (the echo reads `$((6*7))`).
    send('echo R=\$((6*7))=\n');
    for (var i = 0; i < 6 && !shellUp; i++) {
      await tester.pump(const Duration(milliseconds: 500));
      shellUp = utf8
          .decode(out.sublist(from), allowMalformed: true)
          .contains('R=42=');
    }
  }
  expect(shellUp, isTrue, reason: 'the PTY shell never answered');

  send('tmux new -s $session\n');
  var attached = false;
  for (var i = 0; i < 30 && !attached; i++) {
    await tester.pump(const Duration(milliseconds: 500));
    attached = (await tmuxServerExec(
            "tmux list-clients -F 'K #{session_name}' 2>/dev/null; true"))
        .contains('K $session');
  }
  expect(attached, isTrue, reason: 'tmux session $session never came up');

  await tmuxServerExec('tmux set -g mouse on');
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 250));
    if (mouseTracking() != MouseTracking.none) break;
  }
  expect(mouseTracking(), isNot(MouseTracking.none),
      reason: 'tmux mouse mode never engaged');
}
