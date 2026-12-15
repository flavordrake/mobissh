// #1317 I1 — iOS "App Review safe". One seam, `isIOSProvider`:
//   - self-update is absent on iOS (App Review 2.5.2): no check, no request, no UI;
//   - the Android-only background settings (keep-alive toggle, Doze exemption)
//     do not render;
//   - the tmux attach is re-sent after a resume reconnect (iOS only).
// Android behaviour is pinned alongside each case.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobissh/platform/desktop.dart';
import 'package:mobissh/services/link_verb.dart';
import 'package:mobissh/services/self_update.dart';
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/services/task_ssh_gateway.dart';
import 'package:mobissh/ssh/ssh_session.dart';
import 'package:mobissh/ssh/ssh_session_proxy.dart';
import 'package:mobissh/state/sessions.dart';
import 'package:mobissh/state/update_providers.dart';
import 'package:mobissh/ui/settings_panel.dart';
import 'package:mobissh/ui/update_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SupportedPlatform implements UpdatePlatform {
  int capabilityCalls = 0;
  @override
  Future<UpdateCapabilities> capabilities() async {
    capabilityCalls++;
    return const UpdateCapabilities(supported: true, abi: 'arm64-v8a');
  }

  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('$i');
}

void main() {
  group('self-update on iOS', () {
    late int requests;
    late _SupportedPlatform platform;

    ProviderContainer make({required bool ios}) {
      requests = 0;
      platform = _SupportedPlatform();
      final c = ProviderContainer(
        overrides: [
          isIOSProvider.overrideWithValue(ios),
          updatePlatformProvider.overrideWithValue(platform),
          runningBuildProvider.overrideWithValue(100),
          updateHttpClientProvider.overrideWithValue(
            MockClient((_) async {
              requests++;
              return http.Response('{}', 404);
            }),
          ),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    test('iOS: no capability probe, no manifest request, unsupported', () async {
      final c = make(ios: true);
      final r = await c.read(updateCheckProvider.future);
      expect(r.kind, UpdateCheckKind.unsupported);
      expect(requests, 0);
      expect(platform.capabilityCalls, 0);
      expect(c.read(selfUpdateEnabledProvider), isFalse);
    });

    test('Android: the check still runs and reaches the manifest', () async {
      final c = make(ios: false);
      final r = await c.read(updateCheckProvider.future);
      expect(r.kind, isNot(UpdateCheckKind.unsupported));
      expect(requests, 1);
      expect(platform.capabilityCalls, 1);
    });

    testWidgets('iOS: banner and Settings Updates section render nothing',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            isIOSProvider.overrideWithValue(true),
            updatePlatformProvider.overrideWithValue(_SupportedPlatform()),
            runningBuildProvider.overrideWithValue(100),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: Column(
                children: [UpdateBanner(), UpdateSettingsSection()],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const Key('update-settings-section')), findsNothing);
      expect(find.textContaining('Update'), findsNothing);
    });
  });

  group('Settings background rows', () {
    Future<void> pump(WidgetTester tester, {required bool ios}) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isIOSProvider.overrideWithValue(ios)],
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: SettingsPanel(versionResolver: () async => 'test+0'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('iOS: no keep-alive toggle', (tester) async {
      await pump(tester, ios: true);
      expect(find.byKey(const ValueKey('keepalive-toggle')), findsNothing);
    });

    testWidgets('Android: keep-alive toggle present', (tester) async {
      await pump(tester, ios: false);
      expect(find.byKey(const ValueKey('keepalive-toggle')), findsOneWidget);
    });
  });

  group('iOS seam wiring', () {
    test('isIOSProvider drives usesInProcessHostProvider and the runner', () {
      final c = ProviderContainer(
        overrides: [
          isIOSProvider.overrideWithValue(true),
          isDesktopProvider.overrideWithValue(false), // host runs on linux
        ],
      );
      addTearDown(c.dispose);
      expect(c.read(usesInProcessHostProvider), isTrue);
      expect(c.read(initialCommandRunnerProvider).reattachOnReconnect, isTrue);
    });

    test('off iOS the runner does not re-attach', () {
      final c = ProviderContainer(
        overrides: [
          isIOSProvider.overrideWithValue(false),
          isDesktopProvider.overrideWithValue(false),
        ],
      );
      addTearDown(c.dispose);
      expect(c.read(initialCommandRunnerProvider).reattachOnReconnect, isFalse);
    });
  });

  group('isTmuxAttachCommand', () {
    test('recognises attach forms only', () {
      for (final ok in [
        'tmux attach',
        'tmux a',
        'tmux attach -t main',
        'exec tmux attach-session -t x',
        'tmux new -A -s main',
        'tmux new-session -A -s main',
      ]) {
        expect(isTmuxAttachCommand(ok), isTrue, reason: ok);
      }
      for (final no in ['echo hi', 'tmux ls', 'tmux new -s x', 'tmuxinator']) {
        expect(isTmuxAttachCommand(no), isFalse, reason: no);
      }
    });
  });

  group('tmux re-attach after suspend → reconnect (headless transition)', () {
    const sid = 'h:22:u:1';
    late InMemoryGatewayPair pair;
    late SshSessionProxy proxy;
    late List<String> sent;
    late StreamSubscription<Map<String, dynamic>> taskSub;

    setUp(() {
      pair = InMemoryGatewayPair();
      proxy = SshSessionProxy(sessionId: sid, gateway: pair.uiSide);
      sent = [];
      taskSub = pair.taskSide.incoming.listen((p) {
        if (p['kind'] == SshTaskCommandKind.input.name &&
            p['sessionId'] == sid) {
          sent.add(utf8.decode(base64Decode(p['bytes'] as String)));
        }
      });
    });

    tearDown(() async {
      await taskSub.cancel();
      await proxy.dispose();
      await pair.dispose();
    });

    Future<void> settle() async {
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }

    Future<void> state(SshSessionState s) async {
      pair.taskSide.send(SshStateEvent(sessionId: sid, state: s.name).toJson());
      await settle();
    }

    Future<void> shellReady() async {
      pair.taskSide.send(SshShellReadyEvent(sessionId: sid).toJson());
      await settle();
    }

    // app paused → socket dropped → resumed → reconnect → new shell.
    Future<void> suspendAndReconnect() async {
      await state(SshSessionState.softDisconnected);
      await state(SshSessionState.reconnecting);
      await state(SshSessionState.connected);
      await shellReady();
    }

    test('iOS: profile initial command tmux attach is re-sent', () async {
      final r = InitialCommandRunner(reattachOnReconnect: true);
      addTearDown(r.dispose);
      r.arm(sessionId: sid, proxy: proxy, command: 'tmux attach');
      await state(SshSessionState.connected);
      await shellReady();
      expect(sent, ['tmux attach\n']);
      await suspendAndReconnect();
      expect(sent, ['tmux attach\n', 'tmux attach\n']);
      await suspendAndReconnect();
      expect(sent.length, 3, reason: 'every reconnect re-attaches');
    });

    test('iOS: a link tmux attach sent to a live session is re-sent', () async {
      final r = InitialCommandRunner(reattachOnReconnect: true);
      addTearDown(r.dispose);
      await state(SshSessionState.connected);
      await shellReady();
      r.sendNow(sessionId: sid, proxy: proxy, command: TmuxAttach('work'));
      await settle();
      expect(sent, ['tmux new-session -A -s work\n']);
      await suspendAndReconnect();
      expect(sent, [
        'tmux new-session -A -s work\n',
        'tmux new-session -A -s work\n',
      ]);
    });

    test('iOS: a non-tmux initial command is NOT repeated', () async {
      final r = InitialCommandRunner(reattachOnReconnect: true);
      addTearDown(r.dispose);
      r.arm(sessionId: sid, proxy: proxy, command: 'echo hi');
      await state(SshSessionState.connected);
      await shellReady();
      await suspendAndReconnect();
      expect(sent, ['echo hi\n']);
    });

    for (final cmd in [
      'tmux a; echo x',
      'tmux a && x',
      'tmux a | cat',
      'tmux a `id`',
      'tmux a \$(id)',
      'tmux a > /tmp/x',
      'tmux new -A -s main && make release',
    ]) {
      test('iOS: compound initial command is NOT re-sent: $cmd', () async {
        final r = InitialCommandRunner(reattachOnReconnect: true);
        addTearDown(r.dispose);
        r.arm(sessionId: sid, proxy: proxy, command: cmd);
        await state(SshSessionState.connected);
        await shellReady();
        await suspendAndReconnect();
        expect(sent, ['$cmd\n'], reason: 'sent once, never replayed');
      });
    }

    test('single-attach check rejects trailing commands', () {
      expect(isSingleTmuxAttachCommand('tmux attach -t main'), isTrue);
      expect(isSingleTmuxAttachCommand('exec tmux new -A -s main'), isTrue);
      expect(isSingleTmuxAttachCommand('tmux a; echo x'), isFalse);
      expect(isSingleTmuxAttachCommand('tmux a\nrm x'), isFalse);
    });

    test('default (Android): tmux attach is not re-sent', () async {
      final r = InitialCommandRunner();
      addTearDown(r.dispose);
      r.arm(sessionId: sid, proxy: proxy, command: 'tmux attach');
      await state(SshSessionState.connected);
      await shellReady();
      await suspendAndReconnect();
      expect(sent, ['tmux attach\n']);
    });

    test('cancel() drops the re-attach', () async {
      final r = InitialCommandRunner(reattachOnReconnect: true);
      addTearDown(r.dispose);
      r.arm(sessionId: sid, proxy: proxy, command: 'tmux attach');
      await state(SshSessionState.connected);
      await shellReady();
      r.cancel(sid);
      await suspendAndReconnect();
      expect(sent, ['tmux attach\n']);
    });
  });
}
