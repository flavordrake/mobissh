// #1319: full round trip Android export -> iOS import, headless.
//
// The export runs through the real ExportBackupDialog with the Android seam
// (isIOSProvider false) and a capturing save adapter; the captured file bytes
// are then fed, untouched, to the real ImportProfilesDialog with the iOS seam
// (isIOSProvider true) and a fake file_selector `open`. Everything below the
// picker/saver (payload build, AES-256-GCM/Argon2id envelope, restore, secrets
// store) is platform-agnostic; this test pins that by asserting every exported
// section restores identically. KDF is tiny and decrypt bounds permissive only
// for speed; the golden-file test covers production params.

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mobissh/platform/desktop.dart';
import 'package:mobissh/state/profiles_providers.dart';
import 'package:mobissh/storage/backup.dart';
import 'package:mobissh/storage/backup_payload.dart';
import 'package:mobissh/storage/profiles_store.dart';
import 'package:mobissh/storage/secrets_store.dart';
import 'package:mobissh/ui/export_backup_dialog.dart';
import 'package:mobissh/ui/import_profiles_dialog.dart';

import '../support/backup_fixture.dart';

const _tinyKdf = BackupKdfParams(mKiB: 64, t: 1, p: 1);
const _testBounds = BackupKdfBounds(
  minMKiB: 8,
  maxMKiB: 65536,
  minT: 1,
  maxT: 6,
  maxP: 1,
);

Future<String> _tinyEncryptor(Map<String, Object?> payload, String pass) =>
    encryptBackupEnvelope(payload: payload, passphrase: pass, kdf: _tinyKdf);

Future<Map<String, Object?>> _directDecrypt(String envelope, String pass) =>
    decryptBackupEnvelope(
        envelopeJson: envelope, passphrase: pass, bounds: _testBounds);

class _CapturingSaver implements BackupSaveAdapter {
  Uint8List? bytes;
  String? fileName;
  @override
  Future<bool> createDocument({
    required String fileName,
    required Uint8List bytes,
  }) async {
    this.fileName = fileName;
    this.bytes = bytes;
    return true;
  }
}

Future<void> _settleReal(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

/// Android export of [device]; returns the file bytes the saver received.
Future<Uint8List> _exportOnAndroid(
  WidgetTester tester,
  FixtureDevice device,
) async {
  final saver = _CapturingSaver();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showExportBackupDialog(
              context,
              payloadBuilder: ({bool allowMissing = false}) =>
                  buildFixturePayload(device),
              preflight: () async => const BackupPreflight(
                profileCount: 3,
                keyCount: 1,
                readableSecretCount: 3,
                unreadableLabels: <String>[],
              ),
              encryptor: _tinyEncryptor,
              saveAdapter: saver,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  await tester.enterText(
      find.byKey(const Key('export-backup-passphrase')), kFixturePassphrase);
  await tester.enterText(
      find.byKey(const Key('export-backup-confirm')), kFixturePassphrase);
  await tester.pump();
  await tester.tap(find.byKey(const Key('export-backup-submit')));
  await tester.pump();
  await _settleReal(tester, () => saver.bytes != null);
  expect(saver.bytes, isNotNull);
  return saver.bytes!;
}

/// Opens the import dialog on a fresh iOS device whose file_selector returns
/// [file]; walks pick -> passphrase -> import. Returns the ImportResult (null
/// when the dialog stayed open or was cancelled).
Future<ImportResult?> _importOnIOS(
  WidgetTester tester, {
  required FixtureDevice fresh,
  required Uint8List file,
  required String passphrase,
}) async {
  ImportResult? result;
  final selector = FileSelectorFilePickerAdapter(
    open: (groups) async =>
        XFile.fromData(file, path: '/files/backup.mobissh'),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        isIOSProvider.overrideWithValue(true),
        backupFilePickerProvider.overrideWithValue(selector),
        profilesStoreProvider
            .overrideWithValue(ProfilesStore(prefs: fresh.prefs)),
        secretsStoreProvider.overrideWithValue(fresh.secrets),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showDialog<ImportResult>(
                  context: context,
                  builder: (_) =>
                      const ImportProfilesDialog(backupDecryptor: _directDecrypt),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('import-profiles-pick-file')));
  await tester.pumpAndSettle();
  expect(find.text('Encrypted MobiSSH backup'), findsOneWidget);
  await tester.tap(find.byKey(const Key('import-profiles-submit')));
  await tester.pumpAndSettle();
  // The owner restoring their OWN backup opts into auto-run commands.
  await tester.tap(find.byKey(const Key('import-restore-commands')));
  await tester.pump();
  await tester.enterText(
      find.byKey(const Key('import-profiles-password')), passphrase);
  await tester.pump();
  await tester.tap(find.byKey(const Key('import-profiles-submit')));
  await tester.pump();
  await _settleReal(
      tester,
      () =>
          result != null ||
          find.byKey(const Key('import-profiles-error')).evaluate().isNotEmpty);
  return result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('iOS seam resolves file_selector + share sheet; Android keeps channels',
      () {
    ProviderContainer c(bool ios) => ProviderContainer(
        overrides: [isIOSProvider.overrideWithValue(ios)]);
    final ios = c(true);
    final android = c(false);
    addTearDown(ios.dispose);
    addTearDown(android.dispose);
    expect(ios.read(backupFilePickerProvider),
        isA<FileSelectorFilePickerAdapter>());
    expect(ios.read(backupSaveAdapterProvider),
        isA<ShareSheetBackupSaveAdapter>());
    expect(android.read(backupFilePickerProvider),
        isA<MethodChannelFilePickerAdapter>());
    expect(android.read(backupSaveAdapterProvider),
        isA<MethodChannelBackupSaveAdapter>());
  });

  test('file_selector adapter reads bytes + name; cancel is null', () async {
    final bytes = Uint8List.fromList(utf8.encode('{"a":1}'));
    List<XTypeGroup>? seen;
    final picked = await FileSelectorFilePickerAdapter(open: (g) async {
      seen = g;
      return XFile.fromData(bytes, path: '/files/b.mobissh');
    }).pickJsonFile();
    expect(picked!.name, 'b.mobissh');
    expect(picked.bytes, bytes);
    // iOS needs a UTI to enable any file in the picker; the backup extension
    // is not a registered type.
    expect(seen!.single.uniformTypeIdentifiers, contains('public.data'));
    expect(
        await FileSelectorFilePickerAdapter(open: (_) async => null)
            .pickJsonFile(),
        isNull);
  });

  test('share sheet adapter hands over name + bytes; dismissed is false',
      () async {
    final bytes = Uint8List.fromList([1, 2, 3]);
    String? name;
    Uint8List? got;
    Future<ShareResultStatus> share(String n, Uint8List b) async {
      name = n;
      got = b;
      return ShareResultStatus.success;
    }

    expect(
        await ShareSheetBackupSaveAdapter(share: share)
            .createDocument(fileName: 'x.mobissh', bytes: bytes),
        isTrue);
    expect(name, 'x.mobissh');
    expect(got, bytes);
    expect(
        await ShareSheetBackupSaveAdapter(
                share: (_, _) async => ShareResultStatus.dismissed)
            .createDocument(fileName: 'x', bytes: bytes),
        isFalse);
  });

  testWidgets('Android export -> iOS import restores every exported field',
      (tester) async {
    final android = await seedAndroidDevice();
    final before = await snapshotDevice(android);
    final file = await _exportOnAndroid(tester, android);

    // The file on the wire carries no plaintext.
    final text = utf8.decode(file);
    expect(text, isNot(contains('CANARY')));
    expect(text, isNot(contains('web.example')));

    // Fresh iPhone: empty prefs + empty in-memory (Keychain stand-in) secrets.
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final fresh = FixtureDevice(await SharedPreferences.getInstance(),
        SecretsStore(backend: InMemorySecretsBackend()));
    final result = await _importOnIOS(tester,
        fresh: fresh, file: file, passphrase: kFixturePassphrase);

    expect(result, isNotNull);
    expect(result!.errors, isEmpty);
    expect(result.added, 3);
    expect(result.keysImported, 1);

    final after = await snapshotDevice(fresh);
    // Pins are not seeded in the source prefs; they come from the payload.
    before['hostKeys'] = after['hostKeys'];
    expect(after['hostKeys'], isNotEmpty);
    for (final entry in kFixtureHostKeys.entries) {
      expect(jsonEncode(after['hostKeys']), contains(entry.key));
      expect(jsonEncode(after['hostKeys']), contains(entry.value));
    }
    for (final section in before.keys) {
      expect(after[section], before[section], reason: 'section $section');
    }
    // Secrets really arrived (not just equal-null on both sides).
    final secrets = after['secrets'] as Map;
    expect((secrets['vault-web'] as Map)['password'], kFixturePassword);
    expect((secrets['vault-jump'] as Map)['password'], kFixtureJumpPassword);
    expect((secrets['key-lib1'] as Map)['data'], kFixtureKeyPem);
  });

  testWidgets('wrong passphrase on iOS: generic error, nothing imported',
      (tester) async {
    final android = await seedAndroidDevice();
    final file = await _exportOnAndroid(tester, android);

    SharedPreferences.setMockInitialValues(<String, Object>{});
    final fresh = FixtureDevice(await SharedPreferences.getInstance(),
        SecretsStore(backend: InMemorySecretsBackend()));
    final result = await _importOnIOS(tester,
        fresh: fresh, file: file, passphrase: 'definitely the wrong one');

    expect(result, isNull);
    expect(find.text(kBackupGenericError), findsOneWidget);
    expect(find.byKey(const Key('import-profiles-dialog')), findsOneWidget);
    expect(await ProfilesStore(prefs: fresh.prefs).load(), isEmpty);
    expect(fresh.prefs.getKeys(), isEmpty, reason: 'no partial import');
    expect(await fresh.secrets.read('vault-web'), isNull);
    expect(await fresh.secrets.read('key-lib1'), isNull);
  });
}
