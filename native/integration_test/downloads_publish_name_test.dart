// Owner, build 0.1.15-dev+219 (2026-12-26): a second download of
// "All I Want for Christmas Is You - Mariah Carey (Jennel Garcia piano cover)
// on Spotify & Apple [SACe88Xc7w0].webm" landed in Downloads as
// "....webm (1)", kind "WEBM (1)", unplayable. MediaStore puts its collision
// suffix after the extension when the MIME type does not match it, and
// guessMimeType sent application/octet-stream because
// MimeTypeMap.getFileExtensionFromUrl returns nothing for a name with spaces,
// brackets or '&'.
//
// Through the real `mobissh/downloads` channel: publish the same such name
// twice; both copies keep the extension last.

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:mobissh/services/downloads_publisher.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a name with spaces, brackets and & keeps its extension on collision',
    (tester) async {
      final tag = Random().nextInt(1 << 30).toRadixString(36);
      final base = 'Song - Artist (piano cover) on Spotify & Apple [$tag]';
      final name = '$base.webm';
      final dir = await Directory.systemTemp.createTemp('publish_name_');
      addTearDown(() => dir.delete(recursive: true));
      final src = File('${dir.path}/staged.bin');
      await src.writeAsBytes(List<int>.filled(64, 1));

      final first = await platformPublishToDownloads(src.path, name, null);
      final second = await platformPublishToDownloads(src.path, name, null);

      expect(first, 'Downloads/$name');
      expect(second, 'Downloads/$base (1).webm',
          reason: 'the collision suffix must go before the extension');
    },
  );
}
