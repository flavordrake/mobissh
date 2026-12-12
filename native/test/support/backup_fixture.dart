// A rich "Android device" state for backup round-trip and golden-file tests
// (#1319). Every value is a TEST-ONLY canary: no real secrets, no real hosts.
//
// [seedAndroidDevice] fills real stores (mock prefs + in-memory secrets) with
// every section the export covers; [buildFixturePayload] runs the real
// `buildBackupPayload` over them; [snapshotDevice] reads the same sections
// back as plain data so a restored device can be compared field for field.

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:mobissh/ssh/host_key_store.dart';
import 'package:mobissh/state/detection_providers.dart';
import 'package:mobissh/state/files_sort_providers.dart';
import 'package:mobissh/state/keepalive_providers.dart';
import 'package:mobissh/state/profile_order_providers.dart';
import 'package:mobissh/state/recent_sessions.dart';
import 'package:mobissh/state/ui_prefs_providers.dart';
import 'package:mobissh/storage/backup_payload.dart';
import 'package:mobissh/storage/custom_patterns_store.dart';
import 'package:mobissh/storage/detection_exceptions_store.dart';
import 'package:mobissh/storage/detection_styles_store.dart';
import 'package:mobissh/storage/favorites_store.dart';
import 'package:mobissh/storage/keys_store.dart';
import 'package:mobissh/storage/profiles_store.dart';
import 'package:mobissh/storage/secrets_store.dart';

const String kFixturePassphrase = 'golden test passphrase 1319';
const String kFixturePassword = 'CANARY-password-not-real';
const String kFixtureKeyPem =
    '-----BEGIN OPENSSH PRIVATE KEY-----CANARY-NOT-A-KEY-----END-----';
const String kFixtureJumpPassword = 'CANARY-jump-password-not-real';

const Map<String, String> kFixtureHostKeys = {
  'web.example:22': 'SHA256:fixturefingerprintweb',
  'jump.example:2200': 'SHA256:fixturefingerprintjump',
};

class FixtureDevice {
  FixtureDevice(this.prefs, this.secrets);
  final SharedPreferences prefs;
  final SecretsStore secrets;
}

Future<FixtureDevice> seedAndroidDevice() async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    fontSizePrefKey: 15.0,
    fontFamilyPrefKey: 'FiraCode',
    terminalThemePrefKey: 2,
    composeBarVisiblePrefKey: true,
    keepaliveEnabledPrefKey: false,
    filesSortPrefKey: jsonEncode(<String, Object?>{'v': 1}),
    detectionSettingsPrefKey: jsonEncode(<String, Object?>{
      'linkBrowserPackage': 'org.mozilla.firefox',
    }),
    profileOrderPrefKey: encodeProfileOrder(<String>[
      'jump.example:2200:hop',
      'web.example:22:alice',
      'db.example:22:bob',
    ]),
  });
  final prefs = await SharedPreferences.getInstance();
  final secrets = SecretsStore(backend: InMemorySecretsBackend());

  await ProfilesStore(prefs: prefs).save(<SavedProfile>[
    SavedProfile(
      title: 'Jump',
      host: 'jump.example',
      port: 2200,
      username: 'hop',
      authType: 'password',
      vaultId: 'vault-jump',
      color: '#cc3366',
    ),
    SavedProfile(
      title: 'Web',
      host: 'web.example',
      port: 22,
      username: 'alice',
      authType: 'password',
      vaultId: 'vault-web',
      initialCommand: 'tmux new -A -s main',
      defaultPath: '/srv/www',
      color: '#3366cc',
      theme: 'dracula',
      fontSize: 13.0,
      fontFamily: 'JetBrainsMono',
      jumpIdentityKey: 'jump.example:2200:hop',
      linkAlias: 'web-prod',
      linkBrowserPackage: 'org.mozilla.firefox',
      forwards: const [
        ProfileForward(
            localPort: 8080, remoteHost: '127.0.0.1', remotePort: 80),
      ],
    ),
    SavedProfile(
      title: 'DB',
      host: 'db.example',
      port: 22,
      username: 'bob',
      authType: 'key',
      keyVaultId: 'key-lib1',
      color: '#33cc66',
    ),
  ]);
  await KeysStore(prefs: prefs).save(<SavedKey>[
    const SavedKey(
      id: 'lib1',
      name: 'laptop key',
      algorithm: 'ed25519',
      publicKey: 'ssh-ed25519 AAAAFIXTURE laptop',
      fingerprint: 'SHA256:fixturekeyfingerprint',
      createdAtMs: 1700000000000,
    ),
  ]);
  await secrets.write('vault-web', {'password': kFixturePassword});
  await secrets.write('vault-jump', {'password': kFixtureJumpPassword});
  await secrets.write('key-lib1', {'data': kFixtureKeyPem});

  await RecentSessionsStore(prefs: prefs).add(RecentSessionEntry(
      title: 'Web', host: 'web.example', port: 22, username: 'alice'));
  final favorites = FavoritesStore(prefs: prefs);
  await favorites.add('web.example:22:alice', '/srv/www/media');
  await DetectionExceptionsStore(prefs: prefs).add(
      const DetectionException(matchedText: 'not.a.url', patternId: 'url'));
  await CustomPatternsStore(prefs: prefs).saveAll(<CustomPattern>[
    const CustomPattern(
      id: 'custom.p1',
      name: 'issue refs',
      source: r'#\d+',
      enabled: true,
      createdTs: 1234,
    ),
  ]);
  await DetectionStylesStore(prefs: prefs).setPatternStyle(
      'url', const DetectionPatternStyle(colorHex: '#112233'));
  return FixtureDevice(prefs, secrets);
}

Future<BackupPayloadResult> buildFixturePayload(FixtureDevice d) {
  final prefs = d.prefs;
  return buildBackupPayload(
    profiles: ProfilesStore(prefs: prefs),
    keys: KeysStore(prefs: prefs),
    secrets: d.secrets,
    hostKeys: InMemoryHostKeyBackend({...kFixtureHostKeys}),
    recents: RecentSessionsStore(prefs: prefs),
    favorites: FavoritesStore(prefs: prefs),
    detectionExceptions: DetectionExceptionsStore(prefs: prefs),
    customPatterns: CustomPatternsStore(prefs: prefs),
    detectionStyles: DetectionStylesStore(prefs: prefs),
    prefs: prefs,
    appVersion: 'fixture+1',
    now: () => DateTime.utc(2026, 12, 12),
  );
}

/// Everything the export covers, as plain comparable data. [hostKeysPrefsKey]
/// is the TOFU pin store's prefs key; the pins are read back from it.
Future<Map<String, Object?>> snapshotDevice(FixtureDevice d) async {
  final prefs = d.prefs;
  final profiles = await ProfilesStore(prefs: prefs).load();
  final keys = await KeysStore(prefs: prefs).load();
  final secretIds = <String>{
    for (final p in profiles) ...[?p.vaultId, ?p.keyVaultId],
    for (final k in keys) k.vaultId,
  };
  return <String, Object?>{
    'profiles': {for (final p in profiles) p.identityKey: p.toJson()},
    'keys': [for (final k in keys) k.toJson()],
    'secrets': {
      for (final id in secretIds.toList()..sort()) id: await d.secrets.read(id),
    },
    'hostKeys': jsonDecode(prefs.getString(hostKeysPrefsKey) ?? '{}'),
    'recents': jsonDecode(prefs.getString(recentSessionsPrefsKey) ?? '[]'),
    'profileOrder': prefs.getString(profileOrderPrefKey),
    'favorites': jsonDecode(prefs.getString(favoritesPrefsKey) ?? '{}'),
    'detectionExceptions':
        jsonDecode(prefs.getString(detectionExceptionsPrefsKey) ?? '[]'),
    'customPatterns':
        jsonDecode(prefs.getString(customPatternsPrefsKey) ?? '[]'),
    'detectionStyles':
        jsonDecode(prefs.getString(detectionStylesPrefsKey) ?? '{}'),
    'settings': {
      for (final k in kBackupSettingsAllowlist) k: prefs.get(k),
    },
  };
}
