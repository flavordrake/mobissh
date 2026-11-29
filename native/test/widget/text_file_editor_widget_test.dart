// Widget tests for EDITING in the generic text viewer (#1301).
//
// JSON / CSV / YAML / conf and friends route to [TextFileViewerScreen]; it now
// has the markdown viewer's Edit / Save / Discard flow through the SAME shared
// code ([TextEditorStateMixin]) and the SAME write seam ([TextFileWriter]).
//
// Assert:
//   - .json / .csv / .yaml / .conf open with Edit ENABLED,
//   - edit + Save hands the writer the exact edited text for the original path
//     (byte-exact once UTF-8 encoded, including multibyte, CRLF and a BOM, and
//     across sizes),
//   - non-UTF-8 content stays read-only: Edit disabled, persistent banner,
//   - leaving with unsaved edits prompts instead of dropping the buffer.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobissh/services/session_messages.dart';
import 'package:mobissh/services/text_file_fetcher.dart';
import 'package:mobissh/services/text_file_writer.dart';
import 'package:mobissh/ui/text_file_viewer.dart';

class _CannedFetcher extends TextFileFetcher {
  _CannedFetcher(this.content);
  final TextFileContent content;

  @override
  Future<String> fetch(
    String sessionId,
    SftpEntry entry, {
    int maxBytes = 2 * 1024 * 1024,
    void Function(int received, int? total)? onProgress,
  }) async => content.text;

  @override
  Future<TextFileContent> fetchContent(
    String sessionId,
    SftpEntry entry, {
    int maxBytes = 2 * 1024 * 1024,
    void Function(int received, int? total)? onProgress,
  }) async => content;
}

/// Records the exact bytes each write would put on the wire.
class _ByteWriter implements TextFileWriter {
  final calls = <({String path, List<int> bytes})>[];

  @override
  Future<int> write(String sessionId, String path, String content) async {
    final bytes = utf8.encode(content);
    calls.add((path: path, bytes: bytes));
    return bytes.length;
  }
}

Future<void> _pump(WidgetTester tester, {int count = 12}) async {
  for (var i = 0; i < count; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 30));
  }
}

Future<_ByteWriter> _open(
  WidgetTester tester,
  String name,
  TextFileContent content,
) async {
  final writer = _ByteWriter();
  final navKey = GlobalKey<NavigatorState>();
  final container = ProviderContainer(
    overrides: [
      textFileFetcherProvider.overrideWithValue(_CannedFetcher(content)),
      textFileWriterProvider.overrideWithValue(writer),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        navigatorKey: navKey,
        home: const Scaffold(body: Center(child: Text('browser-root'))),
      ),
    ),
  );
  await _pump(tester);
  navKey.currentState!.push(
    MaterialPageRoute<void>(
      builder: (_) => TextFileViewerScreen(
        sessionId: 's1',
        entry: SftpEntry(name: name, path: '/data/$name', isDirectory: false),
      ),
    ),
  );
  await _pump(tester);
  return writer;
}

Future<void> _editAndSave(WidgetTester tester, String edited) async {
  await tester.tap(find.byKey(const Key('text-edit-toggle')));
  await _pump(tester);
  await tester.enterText(find.byKey(const Key('text-viewer-editor')), edited);
  await _pump(tester);
  await tester.tap(find.byKey(const Key('text-viewer-save')));
  await _pump(tester);
  // Let the "Saved" toast finish.
  await tester.pump(const Duration(seconds: 3));
  await _pump(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const cases = {
    'config.json': '{"a": 1}\n',
    'data.csv': 'a,b\n1,2\n',
    'values.yaml': 'k: v\n',
    'nginx.conf': 'worker_processes 1;\n',
    '.env.local': 'KEY=1\n',
  };

  for (final c in cases.entries) {
    testWidgets('${c.key} opens editable and Save writes exact bytes', (
      tester,
    ) async {
      final writer = await _open(tester, c.key, TextFileContent(text: c.value));
      final toggle = tester.widget<IconButton>(
        find.byKey(const Key('text-edit-toggle')),
      );
      expect(toggle.onPressed, isNotNull, reason: 'Edit enabled');
      expect(find.byKey(const Key('text-viewer-edit-disabled')), findsNothing);

      const edited = 'café ✓ "x": [1,2]\r\nline2\n';
      await _editAndSave(tester, edited);

      expect(writer.calls.length, 1);
      expect(writer.calls.single.path, '/data/${c.key}');
      expect(writer.calls.single.bytes, utf8.encode(edited));
      expect(find.byKey(const Key('text-viewer-editor')), findsNothing);
      expect(find.byKey(const Key('text-viewer-content')), findsOneWidget);
    });
  }

  for (final size in [1, 4095, 4096, 65536, 70001]) {
    testWidgets('Save is byte-exact at $size bytes', (tester) async {
      final writer = await _open(
        tester,
        'big.json',
        const TextFileContent(text: 'x'),
      );
      final edited = List.generate(size, (i) => i % 61 == 60 ? '\n' : 'a')
          .join();
      await _editAndSave(tester, edited);
      expect(writer.calls.single.bytes.length, size);
      expect(writer.calls.single.bytes, utf8.encode(edited));
    });
  }

  testWidgets('a BOM the file arrived with is written back', (tester) async {
    final writer = await _open(
      tester,
      'bom.json',
      const TextFileContent(text: '{}\n', hasBom: true),
    );
    await _editAndSave(tester, '{"a":1}\n');
    expect(writer.calls.single.bytes, [0xEF, 0xBB, 0xBF, ...utf8.encode('{"a":1}\n')]);
  });

  testWidgets('non-UTF-8 content stays read-only with the banner', (
    tester,
  ) async {
    final writer = await _open(
      tester,
      'latin1.csv',
      const TextFileContent(
        text: 'caf�\n',
        readOnlyReason: notUtf8ReadOnlyMessage,
      ),
    );
    final toggle = tester.widget<IconButton>(
      find.byKey(const Key('text-edit-toggle')),
    );
    expect(toggle.onPressed, isNull, reason: 'Edit disabled');
    expect(find.byKey(const Key('text-viewer-edit-disabled')), findsOneWidget);
    expect(find.text(notUtf8ReadOnlyMessage), findsOneWidget);
    expect(find.byKey(const Key('text-viewer-content')), findsOneWidget);
    expect(writer.calls, isEmpty);
  });

  testWidgets('back with unsaved edits prompts; Keep editing keeps buffer', (
    tester,
  ) async {
    final writer = await _open(
      tester,
      'a.json',
      const TextFileContent(text: '{}\n'),
    );
    await tester.tap(find.byKey(const Key('text-edit-toggle')));
    await _pump(tester);
    await tester.enterText(find.byKey(const Key('text-viewer-editor')), '{1}');
    await _pump(tester);

    await tester.binding.handlePopRoute();
    await _pump(tester);
    expect(find.byKey(const Key('text-viewer-unsaved-dialog')), findsOneWidget);

    await tester.tap(find.text('Keep editing'));
    await _pump(tester);
    expect(find.byKey(const Key('text-viewer-editor')), findsOneWidget);
    expect(writer.calls, isEmpty);
  });
}
