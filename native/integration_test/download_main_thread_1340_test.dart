// On-emulator: a large download must not run on Android's main thread (#1340).
//
// Setup (run FIRST): scripts/download-main-thread-1340-setup.sh
// Teardown (always): scripts/download-main-thread-1340-teardown.sh
//
// #1340 (owner, 2026-12-22): "mobissh isn't responding" (Close app / Wait)
// during a 105 MB file-browser download. The browser already streams the file
// to disk inside the task isolate (#976), so the bytes never cross to the UI.
// But Flutter 3.29+ runs Dart on the platform thread by default, and Flutter
// 3.44 ignores the DisableMergedPlatformUIThread opt-out in release builds. If
// the foreground-task engine's isolate shares Android's main thread, its
// pure-Dart SSH decryption of the whole file competes with input dispatch,
// which is exactly an ANR.
//
// The observable: the app reads its own /proc while it downloads 100 MiB
// through the real app, task isolate and test-sshd, and compares the CPU
// time of the MAIN thread (tid == pid) with the whole process. Most of the
// process CPU during a download is SSH work; the main thread's share must
// stay small.
//
// Network: scripts/native-connect-test.sh sets up
//   emulator 127.0.0.1:2222 → (adb reverse → socat) → test-sshd:22
@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:mobissh/main.dart' show MobisshApp;
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/ssh/ssh_session.dart' show SshSessionState;
import 'package:mobissh/state/sessions.dart';

import 'support/connect_helpers.dart';

const _slice = Duration(milliseconds: 500);
const _remote = '/home/testuser/big_1340.bin';
const _size = 104857600;

/// Maximum share of the process CPU the main thread may spend during the
/// download. Rendering a progress bar and pumping the test cost little; the
/// SSH work must be elsewhere.
const _maxMainShare = 0.25;

/// utime + stime (clock ticks) from a /proc stat line.
int _cpuTicks(String stat) {
  final rest = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
  // rest[0] is field 3 (state); utime is field 14, stime field 15.
  return int.parse(rest[11]) + int.parse(rest[12]);
}

int _mainTicks() => _cpuTicks(File('/proc/self/task/$pid/stat').readAsStringSync());
int _processTicks() => _cpuTicks(File('/proc/self/stat').readAsStringSync());

/// "tid:name" for every thread in this process, for the evidence log.
String _threads() {
  final out = <String>[];
  for (final d in Directory('/proc/self/task').listSync()) {
    final tid = d.path.split('/').last;
    try {
      out.add('$tid:${File('${d.path}/comm').readAsStringSync().trim()}');
    } on FileSystemException {
      // The thread exited between the listing and the read.
    }
  }
  return out.join(' ');
}

Future<bool> _pumpUntil(
  WidgetTester tester,
  bool Function() test, {
  int maxSlices = 80,
}) async {
  for (var i = 0; i < maxSlices; i++) {
    await tester.pump(_slice);
    final trust = find.text('Trust + connect');
    if (trust.evaluate().isNotEmpty) {
      await tester.tap(trust.first);
      await tester.pump(const Duration(milliseconds: 300));
    }
    if (test()) return true;
  }
  return false;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a 100 MiB download keeps SSH work off the main thread (#1340)',
    timeout: const Timeout(Duration(minutes: 15)),
    (tester) async {
      FlutterForegroundTask.initCommunicationPort();
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MobisshApp(),
        ),
      );
      await tester.pump(const Duration(seconds: 1));

      await adhocPasswordConnect(
        tester,
        host: '127.0.0.1',
        port: '2222',
        user: 'testuser',
        pass: 'testpass',
      );
      expect(
        await _pumpUntil(
          tester,
          () => find
              .byKey(const Key('session-menu-button'))
              .evaluate()
              .isNotEmpty,
        ),
        isTrue,
        reason: 'never reached the terminal screen',
      );
      final entry = container.read(sessionsProvider).active;
      expect(entry, isNotNull, reason: 'no active session after connect');
      expect(entry!.proxy.data.state, SshSessionState.connected);

      final local = await Directory.systemTemp.createTemp('big_1340_');
      addTearDown(() async {
        if (await local.exists()) await local.delete(recursive: true);
      });
      final file = File('${local.path}/big_1340.bin');

      debugPrint('MAIN1340 threads before: ${_threads()}');
      const id = 'it1340#dl';
      SftpDownloadDoneEvent? done;
      SftpErrorEvent? err;
      final sub = entry.proxy.sftpEvents.listen((e) {
        if (e is SftpDownloadDoneEvent && e.requestId == id) done = e;
        if (e is SftpErrorEvent && e.requestId == id) err = e;
      });
      final main0 = _mainTicks();
      final proc0 = _processTicks();
      final t0 = DateTime.now();
      // Owner, build 217 (2026-12-24): during a large download the terminal
      // took no input and the browser's listing spun forever. Both must still
      // answer while the download runs.
      final out = <int>[];
      final outSub = entry.proxy.output.listen(out.addAll);
      SftpListingEvent? listing;
      final listSub = entry.proxy.sftpEvents.listen((e) {
        if (e is SftpListingEvent && e.requestId == 'it1340#ls') listing = e;
      });
      entry.proxy.sftpDownloadFile(
        requestId: id,
        remotePath: _remote,
        localPath: file.path,
      );
      await _pumpUntil(tester, () => false, maxSlices: 10);
      const marker = 'MARK1340ECHO';
      final echoT0 = DateTime.now();
      entry.proxy.sendInput(Uint8List.fromList(utf8.encode('echo $marker\n')));
      final echoed = await _pumpUntil(
        tester,
        () => utf8.decode(out, allowMalformed: true).contains(marker),
        maxSlices: 6,
      );
      final echoMs = DateTime.now().difference(echoT0).inMilliseconds;
      final listT0 = DateTime.now();
      entry.proxy.sftpList(requestId: 'it1340#ls', path: '/home/testuser');
      final listed = await _pumpUntil(tester, () => listing != null, maxSlices: 10);
      final listMs = DateTime.now().difference(listT0).inMilliseconds;
      final midDownload = done == null && err == null;
      debugPrint('MAIN1340 mid-download: echoed=$echoed in ${echoMs}ms, '
          'listed=$listed in ${listMs}ms, download still running=$midDownload');
      await outSub.cancel();
      await listSub.cancel();
      final settled = await _pumpUntil(
        tester,
        () => done != null || err != null,
        maxSlices: 1200,
      );
      final mainD = _mainTicks() - main0;
      final procD = _processTicks() - proc0;
      final secs = DateTime.now().difference(t0).inMilliseconds / 1000;
      await sub.cancel();
      debugPrint('MAIN1340 threads during: ${_threads()}');

      expect(echoed, isTrue,
          reason: 'terminal input got no echo within 3 s during the download '
              '(build 217: 4.7 s with 128 reads in flight)');
      expect(listed, isTrue,
          reason: 'a directory listing got no answer within 5 s during the '
              'download (build 217: none within 10 s)');
      expect(midDownload, isTrue,
          reason: 'download finished before the checks: they proved nothing');
      expect(settled, isTrue, reason: 'download never settled');
      expect(err, isNull, reason: 'download errored: ${err?.message}');
      expect(await file.length(), _size, reason: 'short download');

      final share = procD == 0 ? 0.0 : mainD / procD;
      debugPrint(
        'MAIN1340 download ${secs.toStringAsFixed(1)}s; process cpu '
        '$procD ticks, main thread $mainD ticks, '
        'main share ${(share * 100).toStringAsFixed(1)}%',
      );
      expect(
        share,
        lessThan(_maxMainShare),
        reason: 'the main thread spent ${(share * 100).toStringAsFixed(1)}% '
            'of the process CPU during the download ($mainD of $procD '
            'ticks): SSH work is running on the thread that dispatches input',
      );
    },
  );
}
