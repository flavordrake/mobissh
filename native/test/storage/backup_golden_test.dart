// #1319: a committed backup file pins the on-disk format. If a change to the
// envelope, the payload schema or the restore breaks reading backups people
// already made, this test fails the gate.
//
// native/test/fixtures/backup/golden_v2.mobissh was produced by the real export
// path (default Argon2id params, so production KDF bounds apply) over
// `seedAndroidDevice()` with the TEST-ONLY passphrase [kFixturePassphrase]. All
// secrets in it are canaries. To regenerate after an INTENTIONAL format break
// (and a migration for old files): run with MOBISSH_REGEN_GOLDEN=1.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mobissh/storage/backup.dart';
import 'package:mobissh/storage/backup_restore.dart';
import 'package:mobissh/storage/profiles_store.dart';
import 'package:mobissh/storage/secrets_store.dart';

import '../support/backup_fixture.dart';

const _goldenPath = 'test/fixtures/backup/golden_v2.mobissh';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('regenerate golden (only with MOBISSH_REGEN_GOLDEN=1)', () async {
    final device = await seedAndroidDevice();
    final built = await buildFixturePayload(device);
    final envelope = await encryptBackupEnvelope(
      payload: built.payload!,
      passphrase: kFixturePassphrase,
    );
    File(_goldenPath)
      ..createSync(recursive: true)
      ..writeAsStringSync(envelope);
  }, skip: Platform.environment['MOBISSH_REGEN_GOLDEN'] != '1'
      ? 'set MOBISSH_REGEN_GOLDEN=1 to rewrite the fixture'
      : false);

  test('golden backup decrypts under production bounds and restores in full',
      () async {
    final envelope = File(_goldenPath).readAsStringSync();
    final payload = await decryptBackupEnvelope(
      envelopeJson: envelope,
      passphrase: kFixturePassphrase,
    );
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final secrets = SecretsStore(backend: InMemorySecretsBackend());
    final result = await applyBackupPayload(
      payload,
      secrets: secrets,
      prefs: prefs,
      restoreCommands: true,
    );
    expect(result.errors, isEmpty);
    expect(result.added, 3);
    expect(result.keysImported, 1);

    final profiles = await ProfilesStore(prefs: prefs).load();
    final web = profiles.firstWhere((p) => p.host == 'web.example');
    expect(web.username, 'alice');
    expect(web.initialCommand, 'tmux new -A -s main');
    expect(web.defaultPath, '/srv/www');
    expect(web.jumpIdentityKey, 'jump.example:2200:hop');
    expect(web.linkAlias, 'web-prod');
    expect(web.linkBrowserPackage, 'org.mozilla.firefox');
    expect(web.color, '#3366cc');
    expect(web.forwards.single.localPort, 8080);
    final db = profiles.firstWhere((p) => p.host == 'db.example');
    expect(db.authType, 'key');
    expect((await loadProfileCredentials(secrets, web)).password,
        kFixturePassword);
    expect((await loadProfileCredentials(secrets, db)).privateKey,
        kFixtureKeyPem);
    expect(prefs.getDouble('mobissh.ui.fontSize'), 15.0);
    expect(prefs.getString('mobissh.ui.fontFamily'), 'FiraCode');
  });

  test('golden backup rejects a wrong passphrase with the generic error',
      () async {
    final envelope = File(_goldenPath).readAsStringSync();
    expect(
      () => decryptBackupEnvelope(
          envelopeJson: envelope, passphrase: 'not the golden passphrase'),
      throwsA(isA<BackupException>()
          .having((e) => e.message, 'message', kBackupGenericError)),
    );
  });
}
