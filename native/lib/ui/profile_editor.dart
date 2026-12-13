// Profile editor (#579).
//
// Opened from a profile row's edit pencil ([ProfileList.onEdit]). Pre-populates
// every editable field of a [SavedProfile] — title, host, port, username,
// authType, initialCommand, theme, color — plus optional credential fields.
//
// Save semantics:
//   - Metadata (everything except credentials) is upserted into the
//     `profiles_store` by identity key (host:port:username). When the user
//     edits host/port/username the old entry is replaced (rename), matching the
//     import upsert behavior.
//   - Credential edits (password / private key / passphrase) NEVER touch the
//     profile JSON — they are written ONLY through the `secrets_store`/vault
//     path (Android-Keystore-backed flutter_secure_storage). A profile that
//     lacks a vault reference gets one minted on first credential save. Secrets
//     are never logged and never stored in shared_preferences (security rule).
//
// The editor is a modal route (full page) so it works on small screens with
// the keyboard up; tests can also pump it directly.
//
// Two tabs (profile-import goal): "Details" is the field form; "SSH config"
// accepts a pasted `~/.ssh/config` Host block, parses it (ssh_config_parser),
// and populates the Details fields — for quickly importing/updating a host. If
// the block names an IdentityFile the Details key area offers a stored key to
// reuse or a pasted secret (the file path itself can't be read from a phone).

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'clearable_text_field.dart';
import 'keyboard_dismiss.dart';
import '../diagnostics/connect_trace.dart';
import '../ssh/jump_host.dart';
import '../ssh/ssh_config_jump_import.dart';
import '../services/clipboard.dart';
import '../ssh/ssh_config_parser.dart';
import '../state/keys_providers.dart';
import '../state/profiles_providers.dart';
import '../state/ui_prefs_providers.dart';
import '../storage/keys_store.dart';
import '../storage/profiles_store.dart';
import 'color_picker_sheet.dart';
import 'keys_screen.dart';
import 'link_browser_picker.dart';
import 'reenter_key_dialog.dart';
import 'revealable_field.dart';
import 'top_toast.dart';

enum _AuthKind { password, key }

/// True when [vaultId] was minted FOR one profile identity rather than being a
/// shareable key (#1138). The editor mints `profile-<host:port:username>` for a
/// password, and older builds minted `profile-key-<identity>` for a per-profile
/// key blob — both live in the `profile-` namespace and mean "this secret
/// belongs to that one server". A LIBRARY key (#1088, `key-<id>`) is reusable
/// across hosts by design and is NOT profile-scoped.
bool isProfileScopedVaultId(String? vaultId) =>
    vaultId != null && vaultId.startsWith('profile-');

/// Where a key-auth profile's private key comes from: a freshly [pasted] PEM,
/// or a [stored] key already in the vault (reused by its keyVaultId, no
/// re-paste). Default [pasted] preserves the pre-import editor behavior.
enum _KeySource { pasted, stored }

/// One selectable entry in the "Key source" dropdown: the vault id to reuse and
/// the display label (`Library: <name>` or `Stored: <profile title>`).
class _KeyOption {
  const _KeyOption({required this.vaultId, required this.label});
  final String vaultId;
  final String label;
}

/// Outcome of the profile editor (#583). The editor is now the SINGLE entry for
/// both editing a saved profile AND creating a new / ad-hoc connection — the
/// inline connect form on the home view was removed. The caller (the profile
/// chooser) inspects the result to decide whether to just refresh the list or
/// to also connect to the saved profile.
class ProfileEditorResult {
  const ProfileEditorResult({required this.saved, this.connect});

  /// True when the store was mutated (save or delete) — caller refreshes list.
  final bool saved;

  /// Non-null when the user chose "Save & connect": the profile to connect to.
  /// The chooser routes this through its shared connect path so the host-key
  /// prompt + initial-command arming run exactly as a profile-row tap does.
  final SavedProfile? connect;
}

/// Push the profile editor as a modal route to EDIT an existing profile.
/// Resolves to a [ProfileEditorResult] (`saved`/`connect`), or `null` when the
/// user backed out without saving.
Future<ProfileEditorResult?> showProfileEditor(
  BuildContext context,
  SavedProfile profile, {
  String? notice,
  bool linkProvenance = false,
}) {
  return Navigator.of(context).push<ProfileEditorResult>(
    MaterialPageRoute<ProfileEditorResult>(
      fullscreenDialog: true,
      builder: (_) => ProfileEditor(
        profile: profile,
        notice: notice,
        linkProvenance: linkProvenance,
      ),
    ),
  );
}

/// A blank profile used to open the editor in CREATE mode (#583). Sensible
/// defaults so the user starts on an empty form (host/username empty, port 22).
SavedProfile blankProfile() =>
    SavedProfile(title: '', host: '', port: 22, username: '');

/// Push the editor in CREATE mode for a brand-new / ad-hoc connection (#583).
/// This is the home view's "New" affordance: the editor IS the new-connection
/// entry now that the inline form is gone. Same return contract as
/// [showProfileEditor].
Future<ProfileEditorResult?> showProfileEditorForNew(BuildContext context) {
  return Navigator.of(context).push<ProfileEditorResult>(
    MaterialPageRoute<ProfileEditorResult>(
      fullscreenDialog: true,
      builder: (_) => ProfileEditor(profile: blankProfile(), isNew: true),
    ),
  );
}

class ProfileEditor extends ConsumerStatefulWidget {
  const ProfileEditor({
    super.key,
    required this.profile,
    this.isNew = false,
    this.notice,
    this.linkProvenance = false,
  });

  final SavedProfile profile;

  /// When true the editor renders in CREATE mode: blank starting fields, no
  /// delete action, "Edit profile" → "New connection" title (#583).
  final bool isNew;

  /// Optional persistent banner shown at the top of the Details tab. Used for
  /// guidance the user must READ and act on — e.g. the #1118 phone-migration
  /// "re-enter the credential" prompt — which a transient toast dropped before
  /// it could be read (owner-reported on rc.2). Dismissible.
  final String? notice;

  /// #1279 G2 / F4: the draft's host came from a link and is not saved.
  /// Shows a banner that cannot be dismissed, above everything on the Details
  /// tab, so it is on screen before the key-library picker can attach a
  /// stored key to that host.
  final bool linkProvenance;

  @override
  ConsumerState<ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends ConsumerState<ProfileEditor>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late final TextEditingController _titleCtrl;
  late final TextEditingController _hostCtrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _initialCommandCtrl;
  late final TextEditingController _defaultPathCtrl;
  late final TextEditingController _colorCtrl;

  /// Links section (#1140): the `mobissh://connect?name=` alias, the
  /// per-profile auto-connect trust switch, and the inline alias error
  /// (duplicate / malformed) surfaced by the last Save attempt.
  late final TextEditingController _linkAliasCtrl;
  late bool _linkAutoConnect;
  String? _linkAliasError;

  /// #1197 R7: the per-profile browser override (a PACKAGE, never a label).
  /// Null = use the global default. Seeded from the profile and written back
  /// verbatim on save, so a package that is no longer installed is never
  /// silently cleared (R12).
  String? _linkBrowserPackage;

  /// Paste buffer for the "SSH config" tab.
  final _sshConfigCtrl = TextEditingController();

  /// Key source for key auth (profile-import goal). [_KeySource.stored] reuses
  /// [_selectedStoredKeyVaultId] without re-pasting; [_KeySource.pasted] uses
  /// the PEM field. Defaults to pasted (unchanged editor behavior).
  _KeySource _keySource = _KeySource.pasted;
  String? _selectedStoredKeyVaultId;

  /// #1138: set once the user actively picks from the key-source dropdown.
  /// initState PRESELECTS the profile's own key (#1121), so the selection
  /// alone cannot tell "I chose this key for the new host" from "I never
  /// touched the picker" — and only the former survives an identity edit.
  bool _keySourceTouched = false;

  /// The IdentityFile path from an imported config, shown as a hint in the key
  /// area (the phone can't read the file — it's guidance for which key to pick
  /// or paste). Null unless a parsed entry referenced one.
  String? _pendingIdentityFile;

  /// Selected theme = a PWA `ThemeName` key from [terminalPalettes] (#613). The
  /// editor shows the palette LABEL but stores the KEY into [SavedProfile.theme]
  /// so connect can map it back via [paletteIndexForThemeName]. Defaults to the
  /// profile's current theme key, falling back to the default palette key.
  late String _themeKey;
  final _passwordCtrl = TextEditingController();
  final _keyCtrl = TextEditingController();
  final _passphraseCtrl = TextEditingController();

  late _AuthKind _authKind;
  bool _busy = false;

  /// Live copy of [ProfileEditor.notice] so the banner can be dismissed.
  String? _notice;

  /// The identity key the editor opened on. Carried so a host/port/username
  /// edit replaces the original entry rather than creating a duplicate.
  late final String _originalIdentityKey;

  /// #1183 R14: the selected jump host's `identityKey`, or null for "None".
  /// Seeded from the profile and written straight back on save.
  String? _jumpIdentityKey;

  /// #1184 R18/R19: what the last pasted config could NOT import — an
  /// unresolved jump host, or a ProxyCommand that is not the legacy
  /// `ssh -W %h:%p` spelling. Rendered as a PERSISTENT panel under the Jump
  /// host picker (guidance the user must act on never goes in a toast,
  /// feedback_actionable_guidance_not_toast); cleared by the next apply.
  List<String> _importNotes = const <String>[];

  /// #1184 R20: intermediate links an imported chain needs (`ProxyJump a,b`
  /// also means "b connects through a"). Written on SAVE, not on apply — the
  /// user may still back out of the editor.
  List<JumpChainLink> _pendingChainLinks = const <JumpChainLink>[];

  @override
  void initState() {
    super.initState();
    _notice = widget.notice;
    _tabs = TabController(length: 2, vsync: this);
    final p = widget.profile;
    _originalIdentityKey = p.identityKey;
    _titleCtrl = TextEditingController(text: p.title);
    _hostCtrl = TextEditingController(text: p.host);
    _portCtrl = TextEditingController(text: p.port.toString());
    _userCtrl = TextEditingController(text: p.username);
    _initialCommandCtrl = TextEditingController(text: p.initialCommand ?? '');
    _defaultPathCtrl = TextEditingController(text: p.defaultPath);
    _colorCtrl = TextEditingController(text: p.color ?? '');
    _linkAliasCtrl = TextEditingController(text: p.linkAlias ?? '');
    _linkAutoConnect = p.linkAutoConnect;
    _linkBrowserPackage = p.linkBrowserPackage;
    _jumpIdentityKey = p.jumpIdentityKey;
    // Seed the picker from the profile's stored theme key when it maps to a
    // known palette; otherwise fall back to the default palette's key.
    final known =
        p.theme != null && terminalPalettes.any((t) => t.key == p.theme);
    _themeKey = known ? p.theme! : terminalPalettes[terminalThemeDefault].key;
    // Prefer the explicit authType; infer `key` when only a keyVaultId is
    // present (mirrors the connect form's inference for older profiles).
    if (p.authType == 'key') {
      _authKind = _AuthKind.key;
    } else if (p.authType == 'password') {
      _authKind = _AuthKind.password;
    } else if (p.keyVaultId != null && p.keyVaultId!.isNotEmpty) {
      _authKind = _AuthKind.key;
    } else {
      _authKind = _AuthKind.password;
    }
    // Preselect the profile's OWN attached key (#1121). Before this the key
    // source always opened on "Paste a new key…" with a blank PEM box, so
    // nothing identified WHICH stored key the profile used — worst during
    // phone-migration recovery, where that identity decides what to re-enter.
    if (_authKind == _AuthKind.key &&
        p.keyVaultId != null &&
        p.keyVaultId!.isNotEmpty) {
      _keySource = _KeySource.stored;
      _selectedStoredKeyVaultId = p.keyVaultId;
    }
    // Unify the key picker with pre-existing per-profile keys (#1088): adopt any
    // profile key not yet in the library so the Library/Stored sources converge
    // (a given vault id appears once, library label). Idempotent; the
    // savedKeysProvider watch in _keySourceOptions rebuilds after it invalidates.
    ref.read(keysManagerProvider).adoptFromProfiles();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _sshConfigCtrl.dispose();
    _titleCtrl.dispose();
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _initialCommandCtrl.dispose();
    _defaultPathCtrl.dispose();
    _colorCtrl.dispose();
    _linkAliasCtrl.dispose();
    _passwordCtrl.dispose();
    _keyCtrl.dispose();
    _passphraseCtrl.dispose();
    super.dispose();
  }

  String? _emptyToNull(String s) {
    final t = s.trim();
    return t.isEmpty ? null : t;
  }

  /// The identity the CURRENT fields describe (`host:port:username`) — the key
  /// `_persist` upserts under, and what the detach predicates compare against.
  String _fieldsIdentityKey() {
    final host = _hostCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim()) ?? 22;
    final username = _userCtrl.text.trim();
    return '$host:$port:$username';
  }

  /// True when this save re-points the profile at a DIFFERENT server. Create
  /// mode has no prior identity to diverge from.
  bool _identityEdited() =>
      !widget.isNew && _fieldsIdentityKey() != _originalIdentityKey;

  /// #1138: the stored password belongs to the host it was entered for, so an
  /// identity edit ALWAYS releases the old handle. A password typed in the same
  /// save then mints a fresh `profile-<new identity>` — the old handle is
  /// never reused for a different server, not even under a new password.
  bool _releasesPasswordHandle() =>
      _identityEdited() && widget.profile.vaultId != null;

  /// #1138: only a profile-scoped key blob is released. A LIBRARY key is
  /// reusable across hosts by design (#1088), so it stays attached.
  bool _releasesKeyHandle() =>
      _identityEdited() && isProfileScopedVaultId(widget.profile.keyVaultId);

  /// The user ENDS UP with no stored password for the new identity: the handle
  /// is released and nothing was entered to replace it. Drives the notice.
  bool _losesStoredPassword() =>
      _releasesPasswordHandle() &&
      !(_authKind == _AuthKind.password && _passwordCtrl.text.isNotEmpty);

  /// Same for the key: re-selecting one in the picker or pasting a PEM in this
  /// save is a deliberate re-attach, so nothing is lost.
  bool _losesStoredKey() =>
      _releasesKeyHandle() && !_keySourceTouched && _keyCtrl.text.isEmpty;

  Future<void> _save() async {
    final saved = await _persist();
    if (saved == null || !mounted) return;
    Navigator.of(context).pop(const ProfileEditorResult(saved: true));
  }

  /// Save & connect (#583): persist the profile then hand it back to the
  /// chooser so it connects via the shared connect path (host-key prompt +
  /// initial-command arming included). The editor is the new-connection entry
  /// now that the inline form is gone.
  Future<void> _saveAndConnect() async {
    final saved = await _persist();
    if (saved == null || !mounted) return;
    Navigator.of(context).pop(ProfileEditorResult(saved: true, connect: saved));
  }

  /// Persist the current fields to the store + vault. Returns the saved
  /// profile on success, or null when validation failed (caller stays open).
  Future<SavedProfile?> _persist() async {
    final host = _hostCtrl.text.trim();
    final username = _userCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim()) ?? 22;
    if (host.isEmpty || username.isEmpty) {
      showTopToast(context, 'Host and username are required');
      return null;
    }

    final store = ref.read(profilesStoreProvider);
    final newIdentity = '$host:$port:$username';

    // #1140: validate the link alias BEFORE any vault write so a refused save
    // leaves both stores untouched. Format per R5; uniqueness per R10 (the
    // upsert re-checks — this is the inline-error path).
    final linkAlias = _emptyToNull(_linkAliasCtrl.text);
    if (linkAlias != null) {
      if (!SavedProfile.linkAliasPattern.hasMatch(linkAlias)) {
        setState(() => _linkAliasError = _linkAliasFormatError);
        return null;
      }
      final holder = (await store.load()).where(
        (p) =>
            p.linkAlias == linkAlias &&
            p.identityKey != _originalIdentityKey &&
            p.identityKey != newIdentity,
      );
      if (holder.isNotEmpty) {
        if (mounted) setState(() => _linkAliasError = _linkAliasTakenError);
        return null;
      }
    }
    if (!mounted) return null;

    setState(() {
      _busy = true;
      _linkAliasError = null;
    });

    final secrets = ref.read(secretsStoreProvider);
    final authType = _authKind == _AuthKind.password ? 'password' : 'key';

    // Resolve vault references. A profile that already has a vaultId/keyVaultId
    // keeps it; one that's about to gain credentials gets a fresh id minted
    // from its identity (stable for the same target so a re-edit overwrites the
    // same secret rather than orphaning blobs).
    var vaultId = widget.profile.vaultId;
    var keyVaultId = widget.profile.keyVaultId;

    // #1138: a vault handle is NOT portable across identities. Editing
    // host/port/username re-points the profile at a DIFFERENT server, so a
    // credential minted for the old one must not follow it there (the handle
    // is even named `profile-<old identity>`). Detach the reference ONLY — the
    // blob stays in the vault under its old id, because the old identity may
    // still be in use and destroying a credential on a rename would be a worse
    // bug than the one this fixes. The user is told via the inline notice.
    final releaseKeyHandle = _releasesKeyHandle();
    if (_releasesPasswordHandle()) vaultId = null;
    if (releaseKeyHandle) keyVaultId = null;

    // Decide which credential fields the user actually entered. We NEVER log
    // the values — only whether each is present (length-free here; the connect
    // form already traces lengths). Writing goes solely through secrets_store.
    final pw = _passwordCtrl.text;
    final key = _keyCtrl.text;
    final passphrase = _passphraseCtrl.text;

    // Reusing an existing stored key (profile-import goal): point this profile
    // at the chosen key's vault id, writing NO new secret. Wins over the paste
    // path so the PEM field being blank doesn't matter.
    // #1138: after an identity edit released a profile-scoped key, only an
    // EXPLICIT pick re-attaches it — the untouched preselection (initState
    // seeds the profile's own key, #1121) must not silently undo the release.
    final reuseStoredKey = _authKind == _AuthKind.key &&
        _keySource == _KeySource.stored &&
        _selectedStoredKeyVaultId != null &&
        (!releaseKeyHandle || _keySourceTouched);
    if (reuseStoredKey) {
      keyVaultId = _selectedStoredKeyVaultId;
    }

    try {
      if (reuseStoredKey) {
        // No secret to write — the stored key already exists in the vault.
      } else if (_authKind == _AuthKind.password && pw.isNotEmpty) {
        vaultId ??= 'profile-$newIdentity';
        await secrets.write(vaultId, <String, Object?>{
          'password': pw,
          if (passphrase.isNotEmpty) 'passphrase': passphrase,
        });
      } else if (_authKind == _AuthKind.key && key.isNotEmpty) {
        // A freshly pasted key becomes a first-class LIBRARY key (#1088) so it's
        // manageable from the Keys screen — not a one-off `profile-key-…` blob.
        // The manager writes the PEM to the vault; we point this profile at the
        // returned library vault id. Named from the profile so it reads well in
        // the Keys screen.
        final libraryKey = await ref.read(keysManagerProvider).importFromPem(
              name: '${_emptyToNull(_titleCtrl.text) ?? host} key',
              pem: key,
              passphrase: passphrase.isEmpty ? null : passphrase,
            );
        keyVaultId = libraryKey.vaultId;
      } else if (_authKind == _AuthKind.key &&
          passphrase.isNotEmpty &&
          keyVaultId != null) {
        // Passphrase-only update on an existing stored key: merge it in without
        // requiring the user to re-paste the PEM.
        final existing = await secrets.read(keyVaultId);
        final merged = <String, Object?>{
          ...?existing,
          'passphrase': passphrase,
        };
        await secrets.write(keyVaultId, merged);
      }

      final updated = SavedProfile(
        title: _emptyToNull(_titleCtrl.text) ?? '$username@$host',
        host: host,
        port: port,
        username: username,
        theme: _themeKey,
        color: _emptyToNull(_colorCtrl.text),
        authType: authType,
        vaultId: vaultId,
        keyVaultId: keyVaultId,
        initialCommand: _emptyToNull(_initialCommandCtrl.text),
        // #891: optional file-browser starting dir. Trim; empty = SFTP home.
        defaultPath: _defaultPathCtrl.text.trim(),
        // upsert() replaces the whole entry: carry the fields this editor does
        // not own (set from the session menu / forwards sheet), or every Save
        // silently wipes them (owner report 2026-09-04: forwards lost).
        fontSize: widget.profile.fontSize,
        fontFamily: widget.profile.fontFamily,
        forwards: widget.profile.forwards,
        linkAlias: linkAlias,
        // #1140 R13: auto-connect is trust in a DESTINATION, so an edit of
        // host/port/username drops it regardless of the switch. Create mode
        // has no prior identity to bind to — the switch value stands.
        linkAutoConnect: _linkAutoConnect &&
            (widget.isNew || newIdentity == _originalIdentityKey),
        // #1183 R14: the picker's selection. Null = "None" — the clear must
        // reach storage, not merely reset the widget.
        jumpIdentityKey: _jumpIdentityKey,
        // #1197 R7/R12: the stored package verbatim. Null = "use the global
        // default"; an UNINSTALLED package is kept (the picker never rewrites
        // it just because it couldn't offer it — the app may be reinstalled).
        linkBrowserPackage: _linkBrowserPackage,
      );

      try {
        await store.upsert(updated, previousIdentityKey: _originalIdentityKey);
      } on LinkAliasConflictException {
        // Raced past the pre-check (another writer) — same inline error.
        if (mounted) setState(() => _linkAliasError = _linkAliasTakenError);
        return null;
      }
      await _writePendingChainLinks(store, updated);
      ctrace(
        'ui.editor',
        'saved profile $newIdentity authType=$authType '
            'hasVaultId=${vaultId != null} hasKeyVaultId=${keyVaultId != null}',
      );
      ref.invalidate(savedProfilesProvider);
      return updated;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// #1184 R20: commit the links BETWEEN imported hops. `ProxyJump a,b` means
  /// the target goes through b and b goes through a — writing only the target's
  /// link would import a route the config never described.
  ///
  /// Re-reads each hop from the store rather than writing the snapshot taken at
  /// apply time, so an unrelated edit made in between is not clobbered.
  Future<void> _writePendingChainLinks(
    ProfilesStore store,
    SavedProfile saved,
  ) async {
    if (_pendingChainLinks.isEmpty) return;
    final links = _pendingChainLinks;
    _pendingChainLinks = const <JumpChainLink>[];
    final current = await store.load();
    for (final link in links) {
      // The profile we just wrote already carries its own selection.
      if (link.hop.identityKey == saved.identityKey) continue;
      final matches = current.where(
        (p) => p.identityKey == link.hop.identityKey,
      );
      if (matches.isEmpty) continue; // hop deleted since the paste
      final hop = matches.first;
      if (hop.jumpIdentityKey == link.jumpIdentityKey) continue;
      await store.upsert(hop.copyWith(jumpIdentityKey: link.jumpIdentityKey));
    }
  }

  Future<void> _delete() async {
    setState(() => _busy = true);
    final store = ref.read(profilesStoreProvider);
    final p = widget.profile;
    await store.remove(host: p.host, port: p.port, username: p.username);
    ref.invalidate(savedProfilesProvider);
    if (!mounted) return;
    Navigator.of(context).pop(const ProfileEditorResult(saved: true));
  }

  @override
  Widget build(BuildContext context) {
    final isKey = _authKind == _AuthKind.key;
    // Keep the library loaded while on Password too, so switching to Key can
    // preselect from it at once (#1259).
    ref.watch(savedKeysProvider);
    // Keyboard height. We size and float the action bar against this ourselves
    // (resizeToAvoidBottomInset:false below) so the buttons stay directly above
    // the soft keyboard and remain hit-testable — the #585 session-menu pattern
    // applied to the editor footer (#594). A device-real keyboard occupies the
    // lower viewport; if the buttons lived at the bottom of the scrolling form
    // they'd sit behind it and ad-hoc connect would be unreachable.
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    return Scaffold(
      key: const Key('profile-editor'),
      // We manage the keyboard inset manually in the footer so the action bar
      // floats above the keyboard without the Scaffold also reserving for it
      // (which would double-count). The scroll body gets bottom padding to clear
      // both the keyboard and the fixed footer.
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        title: Text(widget.isNew ? 'New connection' : 'Edit profile'),
        actions: [
          const HideKeyboardButton(),
          // No delete in create mode — there's nothing persisted yet (#583).
          if (!widget.isNew)
            IconButton(
              key: const Key('profile-editor-delete'),
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Delete profile',
              onPressed: _busy ? null : _delete,
            ),
        ],
        // Two-tab box (profile-import goal): the field form vs a paste-an-ssh-
        // config surface. The shared action footer (Save / Save&connect) lives
        // outside the tabs so it applies to whichever tab filled the fields.
        bottom: TabBar(
          key: const Key('profile-editor-tabs'),
          controller: _tabs,
          tabs: const [
            Tab(key: Key('profile-editor-tab-details'), text: 'Details'),
            Tab(key: Key('profile-editor-tab-sshconfig'), text: 'SSH config'),
          ],
        ),
      ),
      // Fixed action footer (#594). Floats above the keyboard via the
      // viewInsets padding so Save & Save&connect are always reachable with the
      // keyboard up. Mirrors the PWA editor where the connect/save action is
      // always reachable.
      bottomNavigationBar: _ActionBar(
        key: const Key('profile-editor-action-bar'),
        busy: _busy,
        keyboardInset: keyboardInset,
        onConnect: _busy ? null : _saveAndConnect,
        onSave: _busy ? null : _save,
      ),
      body: SafeArea(
        child: DismissKeyboardOnTap(
          child: TabBarView(
            controller: _tabs,
            children: [
              _buildDetailsTab(context, keyboardInset, isKey),
              _buildSshConfigTab(context, keyboardInset),
            ],
          ),
        ),
      ),
    );
  }

  /// Persistent, dismissible banner at the top of the Details form. Replaces
  /// the transient toast for guidance the user must read and act on (#1118
  /// phone-migration re-entry prompt) — the toast vanished before it could be
  /// read (owner-reported on rc.2).
  Widget _buildNotice(
    BuildContext context,
    String text, {
    required Key noticeKey,
    Key? dismissKey,
    VoidCallback? onDismiss,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: noticeKey,
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, size: 20, color: scheme.onErrorContainer),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: scheme.onErrorContainer),
            ),
          ),
          if (onDismiss != null)
            IconButton(
              key: dismissKey,
              icon: const Icon(Icons.close, size: 18),
              color: scheme.onErrorContainer,
              visualDensity: VisualDensity.compact,
              tooltip: 'Dismiss',
              onPressed: onDismiss,
            ),
        ],
      ),
    );
  }

  /// #1138: the inline, PERSISTENT warning that saving this identity edit will
  /// detach a stored credential. It sits directly under the identity fields —
  /// where the action is — so "I moved my server" does not silently become "I
  /// can't log in and don't know why". Not dismissible and not a toast: it
  /// clears itself when the edit is reverted or a credential is re-entered
  /// (feedback_actionable_guidance_not_toast).
  Widget _buildDetachNotice(BuildContext context) {
    final password = _losesStoredPassword();
    final key = _losesStoredKey();
    if (!password && !key) return const SizedBox.shrink();
    final what = password && key
        ? 'password and key'
        : (password ? 'password' : 'key');
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _buildNotice(
        context,
        'The stored $what belongs to $_originalIdentityKey. Saving with this '
        'host, port or username will detach it — it is kept, but it will NOT '
        'be sent to ${_fieldsIdentityKey()}. Re-enter a credential below to '
        'store one for the new server.',
        noticeKey: const Key('profile-editor-detach-notice'),
      ),
    );
  }

  /// The "Details" tab — the field form. Extracted from [build] unchanged so
  /// the two-tab restructure is a wrap, not a rewrite.
  Widget _buildDetailsTab(
    BuildContext context,
    double keyboardInset,
    bool isKey,
  ) {
    return SingleChildScrollView(
          // Bottom padding clears the keyboard AND the fixed action footer so
          // the last field can scroll into the keyboard-free area.
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + keyboardInset + 120),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.linkProvenance) ...[
                _buildNotice(
                  context,
                  'This host came from a link and is not saved. Check the '
                  'host, port and username before you connect or pick a key.',
                  noticeKey: const Key('profile-editor-link-provenance'),
                ),
                const SizedBox(height: 12),
              ],
              if (_notice != null) ...[
                _buildNotice(
                  context,
                  _notice!,
                  noticeKey: const Key('profile-editor-notice'),
                  dismissKey: const Key('profile-editor-notice-dismiss'),
                  onDismiss: () => setState(() => _notice = null),
                ),
                const SizedBox(height: 12),
              ],
              ClearableTextField(
                fieldKey: const Key('profile-editor-title'),
                controller: _titleCtrl,
                decoration: const InputDecoration(
                  labelText: 'Name',
                  hintText: 'Auto: user@host',
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: ClearableTextField(
                      fieldKey: const Key('profile-editor-host'),
                      controller: _hostCtrl,
                      decoration: const InputDecoration(labelText: 'Host'),
                      autocorrect: false,
                      enableSuggestions: false,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 1,
                    child: ClearableTextField(
                      fieldKey: const Key('profile-editor-port'),
                      controller: _portCtrl,
                      decoration: const InputDecoration(labelText: 'Port'),
                      keyboardType: TextInputType.number,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClearableTextField(
                fieldKey: const Key('profile-editor-username'),
                controller: _userCtrl,
                decoration: const InputDecoration(labelText: 'Username'),
                autocorrect: false,
                enableSuggestions: false,
              ),
              // #1138: warn, in place, as soon as the identity fields diverge
              // from the ones the stored credential was entered for. Rebuilt
              // from the identity AND credential controllers so it appears and
              // clears as the user types.
              ListenableBuilder(
                listenable: Listenable.merge(
                  [_hostCtrl, _portCtrl, _userCtrl, _passwordCtrl, _keyCtrl],
                ),
                builder: (context, _) => _buildDetachNotice(context),
              ),
              const SizedBox(height: 12),
              // #1183 R14: connect THROUGH another saved profile (ProxyJump).
              _buildJumpHostPicker(context),
              // #1184 R18/R19: what the pasted config could not import, shown
              // where the fix is — beside the picker.
              _buildImportNotes(context),
              const SizedBox(height: 12),
              SegmentedButton<_AuthKind>(
                segments: const [
                  ButtonSegment(
                    value: _AuthKind.password,
                    label: Text('Password'),
                    icon: Icon(Icons.password),
                  ),
                  ButtonSegment(
                    value: _AuthKind.key,
                    label: Text('Key'),
                    icon: Icon(Icons.vpn_key),
                  ),
                ],
                selected: {_authKind},
                onSelectionChanged: (s) => setState(() {
                  _authKind = s.first;
                  _preselectNewestLibraryKey();
                }),
              ),
              const SizedBox(height: 8),
              if (!isKey)
                RevealableTextField(
                  fieldKeyName: 'profile-editor-password',
                  controller: _passwordCtrl,
                  labelText: 'Password',
                  hintText: '(stored encrypted — leave blank to keep)',
                )
              else
                ..._buildKeyAuthFields(context),
              const SizedBox(height: 12),
              ClearableTextField(
                fieldKey: const Key('profile-editor-initial-command'),
                controller: _initialCommandCtrl,
                decoration: const InputDecoration(
                  labelText: 'Initial command (optional)',
                  hintText: 'e.g. tmux attach || tmux',
                ),
                autocorrect: false,
                enableSuggestions: false,
              ),
              const SizedBox(height: 12),
              // #891: optional file-browser starting directory. Empty = SFTP
              // home (current behaviour). Crucial for VPS/seedbox hosts where
              // the home dir isn't where you work (e.g. `/files`).
              ClearableTextField(
                fieldKey: const Key('profile-editor-default-path'),
                controller: _defaultPathCtrl,
                decoration: const InputDecoration(
                  labelText: 'Default directory (optional)',
                  hintText: 'e.g. /files or ~/downloads',
                  prefixIcon: Icon(Icons.folder_outlined),
                ),
                autocorrect: false,
                enableSuggestions: false,
              ),
              const SizedBox(height: 12),
              // #1197 R13: the per-profile browser for links extracted from
              // THIS host's sessions — with the other behaviour fields
              // (initial command, default directory), not with appearance.
              // Hidden entirely when nothing enumerates (A8), and a profile on
              // the global default shows no extra chrome: the same one-line
              // control, reading 'Use the global default'.
              LinkBrowserPicker(
                pickerKey: const Key('profile-editor-link-browser'),
                label: 'Browser for links',
                defaultLabel: 'Use the global default',
                value: _linkBrowserPackage,
                onChanged: (package) =>
                    setState(() => _linkBrowserPackage = package),
              ),
              const SizedBox(height: 12),
              // #613: theme PICKER over the full ported palette set. Shows the
              // palette label; stores the PWA theme KEY into SavedProfile.theme
              // so connect maps it back via paletteIndexForThemeName.
              InputDecorator(
                decoration: const InputDecoration(
                  labelText: 'Theme',
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: const Key('profile-editor-theme-picker'),
                    isExpanded: true,
                    value: _themeKey,
                    items: [
                      for (final palette in terminalPalettes)
                        DropdownMenuItem<String>(
                          value: palette.key,
                          child: Text(palette.label),
                        ),
                    ],
                    onChanged: (value) {
                      if (value != null) setState(() => _themeKey = value);
                    },
                  ),
                ),
              ),
              const SizedBox(height: 8),
              // #1030: first-class color section. One-tap preset chips + the
              // shared picker sheet for custom colors. The hex field stays the
              // backing value (same key + controller) so the save path and
              // existing tests are unchanged — presets/picker just write it.
              _ColorSection(controller: _colorCtrl),
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 8),
              // #1140: deep-link alias + auto-connect trust + copy-ready link.
              ..._buildLinksSection(context),
            ],
          ),
        );
  }

  /// The "Jump host" picker (#1183, R14/R15): every OTHER saved profile that
  /// would not close a cycle, plus "None". A cycle is rejected at SAVE time
  /// (R4), which means it must not be OFFERABLE in the first place — so the
  /// exclusion is [jumpHostCandidates], not a post-hoc validation.
  ///
  /// A stored reference that is no longer a candidate (its referent was
  /// deleted) shows as "None": R1 already resolves a dangling reference to
  /// "no jump host", and saving then cleans the stale id up.
  Widget _buildJumpHostPicker(BuildContext context) {
    final all = ref.watch(savedProfilesProvider).value ?? const <SavedProfile>[];
    final candidates = jumpHostCandidates(widget.profile, all);
    final values = candidates.map((p) => p.identityKey).toSet();
    final selected = values.contains(_jumpIdentityKey) ? _jumpIdentityKey : null;

    return InputDecorator(
      decoration: const InputDecoration(
        labelText: 'Jump host',
        border: OutlineInputBorder(),
        prefixIcon: Icon(Icons.alt_route),
        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String?>(
          key: const Key('profile-editor-jump-host'),
          isExpanded: true,
          value: selected,
          items: [
            const DropdownMenuItem<String?>(child: Text('None')),
            for (final p in candidates)
              DropdownMenuItem<String?>(
                value: p.identityKey,
                child: Text(p.title, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (value) => setState(() => _jumpIdentityKey = value),
        ),
      ),
    );
  }

  /// #1184 R18/R19: the persistent import-note panel. Empty notes render
  /// nothing at all (and no key), so the Details tab is unchanged for every
  /// profile that was not imported from a config with a jump host.
  Widget _buildImportNotes(BuildContext context) {
    if (_importNotes.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Container(
        key: const Key('profile-editor-import-notes'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: theme.colorScheme.outlineVariant),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.info_outline,
              size: 18,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final note in _importNotes)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(note, style: theme.textTheme.bodySmall),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Sentinel value for the "Paste a new key…" option in the key-source
  /// dropdown (a DropdownButton needs a non-null value per item).
  static const String _pasteKeySentinel = '__paste_new_key__';

  /// Inline alias-field errors (#1140). The duplicate string is pinned by the
  /// editor tests; the format one mirrors R5's grammar in plain words.
  static const String _linkAliasTakenError =
      'Alias already used by another profile';
  static const String _linkAliasFormatError =
      'Use 1–32 letters, digits, - or _';

  /// The profile's own deep link (#1140): the alias form when an alias is
  /// typed, else the identity form built from the current fields.
  String _linkUrl() {
    final alias = _linkAliasCtrl.text.trim();
    if (alias.isNotEmpty) {
      return 'mobissh://connect?name=${Uri.encodeQueryComponent(alias)}';
    }
    final host = Uri.encodeQueryComponent(_hostCtrl.text.trim());
    final port = int.tryParse(_portCtrl.text.trim()) ?? 22;
    final user = Uri.encodeQueryComponent(_userCtrl.text.trim());
    return 'mobissh://connect?host=$host&port=$port&user=$user';
  }

  Future<void> _copyLinkUrl() async {
    await Clipboard.setData(ClipboardData(text: _linkUrl()));
    if (!mounted) return;
    showTopToast(context, 'Copied link');
  }

  /// The Links section on the Details tab (#1140): alias field, the
  /// auto-connect trust switch (R12/R13), and the copy-ready link. The link
  /// text tracks the alias and identity fields live, like the SSH-config
  /// export block.
  List<Widget> _buildLinksSection(BuildContext context) {
    final theme = Theme.of(context);
    return [
      Text(
        'Links',
        key: const Key('profile-editor-links-section'),
        style: theme.textTheme.titleMedium,
      ),
      const SizedBox(height: 8),
      ClearableTextField(
        fieldKey: const Key('profile-editor-link-alias'),
        controller: _linkAliasCtrl,
        decoration: InputDecoration(
          labelText: 'Link alias (optional)',
          hintText: 'e.g. home-box',
          helperText: 'Letters, digits, - and _ only; unique per profile',
          errorText: _linkAliasError,
        ),
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (_) {
          if (_linkAliasError != null) setState(() => _linkAliasError = null);
        },
      ),
      SwitchListTile(
        key: const Key('profile-editor-link-auto-connect'),
        contentPadding: EdgeInsets.zero,
        title: const Text('Always allow links to open this profile'),
        subtitle: const Text(
          'Resets when the host, port or username change',
        ),
        value: _linkAutoConnect,
        onChanged: (v) => setState(() => _linkAutoConnect = v),
      ),
      ListenableBuilder(
        listenable: Listenable.merge(
          [_linkAliasCtrl, _hostCtrl, _portCtrl, _userCtrl],
        ),
        builder: (context, _) => Row(
          children: [
            Expanded(
              child: SelectableText(
                _linkUrl(),
                key: const Key('profile-editor-link-url'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontFamily: 'monospace',
                ),
              ),
            ),
            IconButton(
              key: const Key('profile-editor-link-copy'),
              icon: const Icon(Icons.copy, size: 18),
              tooltip: 'Copy link',
              onPressed: _copyLinkUrl,
            ),
          ],
        ),
      ),
    ];
  }

  /// The key-auth fields: an optional "Key source" dropdown to reuse a stored
  /// key, an IdentityFile hint from an imported config, and either a
  /// stored-key note (reuse) or the PEM + passphrase paste fields.
  List<Widget> _buildKeyAuthFields(BuildContext context) {
    final keyOptions = _keySourceOptions();
    final publicKey = _selectedPublicKey();
    return [
      if (keyOptions.isNotEmpty) ...[
        InputDecorator(
          decoration: const InputDecoration(
            labelText: 'Key source',
            border: OutlineInputBorder(),
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const Key('profile-editor-key-source'),
              isExpanded: true,
              value: _keySource == _KeySource.stored
                  ? _selectedStoredKeyVaultId
                  : _pasteKeySentinel,
              items: [
                const DropdownMenuItem<String>(
                  value: _pasteKeySentinel,
                  child: Text('Paste a new key…'),
                ),
                for (final o in keyOptions)
                  DropdownMenuItem<String>(
                    value: o.vaultId,
                    child: Text(o.label),
                  ),
              ],
              onChanged: (v) => setState(() {
                // #1138: an explicit pick is a deliberate re-attach.
                _keySourceTouched = true;
                if (v == null || v == _pasteKeySentinel) {
                  _keySource = _KeySource.pasted;
                  _selectedStoredKeyVaultId = null;
                } else {
                  _keySource = _KeySource.stored;
                  _selectedStoredKeyVaultId = v;
                }
              }),
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
      // #1259: add a validated library key in place — no detour through
      // Settings → SSH keys and back.
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: const Key('profile-editor-key-add'),
          onPressed: _addLibraryKey,
          icon: const Icon(Icons.add),
          label: const Text('Add key to library'),
        ),
      ),
      if (_pendingIdentityFile != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            'Config referenced key file: $_pendingIdentityFile\n'
            "This device can't read that file — pick a stored key above or "
            'paste its contents below.',
            key: const Key('profile-editor-identityfile-hint'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      if (_keySource == _KeySource.stored)
        ListTile(
          key: const Key('profile-editor-stored-key-note'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.vpn_key),
          title: const Text('Using a stored key'),
          subtitle: Text(_storedKeyLabel(keyOptions, _selectedStoredKeyVaultId)),
          // Fill THIS key's material back in, right here (#1121): the
          // migration banner lands the user in this editor, and without this
          // the stored-key note was a dead end — restoring required knowing
          // to back out to Settings → SSH keys.
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // #1259: the public line for the server's authorized_keys,
              // without a trip to the Keys screen. Non-secret by definition.
              if (publicKey != null && publicKey.isNotEmpty)
                IconButton(
                  key: const Key('profile-editor-stored-key-copy'),
                  icon: const Icon(Icons.copy, size: 18),
                  tooltip: 'Copy public key',
                  onPressed: () async {
                    await copyToClipboard(publicKey);
                    if (mounted) {
                      showTopToast(this.context, 'Public key copied');
                    }
                  },
                ),
              TextButton(
                key: const Key('profile-editor-stored-key-reenter'),
                onPressed: () => _reenterStoredKey(
                  _storedKeyLabel(keyOptions, _selectedStoredKeyVaultId),
                ),
                child: const Text('Re-enter'),
              ),
            ],
          ),
        )
      else ...[
        TextField(
          key: const Key('profile-editor-key'),
          controller: _keyCtrl,
          decoration: const InputDecoration(
            labelText: 'Private key (PEM)',
            hintText: '(stored encrypted — leave blank to keep)',
          ),
          maxLines: 4,
          autocorrect: false,
          enableSuggestions: false,
        ),
        const SizedBox(height: 8),
        RevealableTextField(
          fieldKeyName: 'profile-editor-passphrase',
          controller: _passphraseCtrl,
          labelText: 'Key passphrase (optional)',
        ),
      ],
    ];
  }

  /// The selectable "Key source" entries: the named library keys
  /// ([savedKeysProvider], #1088) plus any keys already attached to other
  /// profiles ([storedKeysProvider]). Deduped by vault id — a library key that a
  /// profile already uses appears once (library label wins) — so picking one
  /// points this profile's `keyVaultId` at that shared vault id, writing no new
  /// secret. The `_persist` reuse path is unchanged.
  List<_KeyOption> _keySourceOptions() {
    final out = <_KeyOption>[];
    final seen = <String>{};
    // valueOrNull keeps the previous list during a refresh, so a selection
    // made from it (#1259 preselect) is never missing from the items.
    final libraryKeys =
        ref.watch(savedKeysProvider).valueOrNull ?? const <SavedKey>[];
    for (final k in libraryKeys) {
      if (seen.add(k.vaultId)) {
        out.add(_KeyOption(vaultId: k.vaultId, label: 'Library: ${k.name}'));
      }
    }
    final storedKeys =
        ref.watch(storedKeysProvider).asData?.value ?? const <StoredKeyRef>[];
    for (final k in storedKeys) {
      if (seen.add(k.keyVaultId)) {
        out.add(_KeyOption(vaultId: k.keyVaultId, label: 'Stored: ${k.label}'));
      }
    }
    // The profile's own attached key is ALWAYS an option (#1121): the dropdown
    // preselects it in initState, and its value must be among the items even
    // before adoptFromProfiles lands it in the library (races the first build).
    final own = widget.profile.keyVaultId;
    if (own != null && own.isNotEmpty && seen.add(own)) {
      out.add(_KeyOption(vaultId: own, label: "This profile's stored key"));
    }
    return out;
  }

  /// Switching to key auth with nothing chosen yet picks the newest library
  /// key (#1259) instead of a blank paste box — the common case right after
  /// adding one. "Paste a new key…" stays one dropdown pick away.
  void _preselectNewestLibraryKey() {
    if (_authKind != _AuthKind.key ||
        _keySource == _KeySource.stored ||
        _keySourceTouched ||
        _keyCtrl.text.isNotEmpty) {
      return;
    }
    final lib = ref.read(savedKeysProvider).valueOrNull ?? const <SavedKey>[];
    if (lib.isEmpty) return;
    final newest = lib.reduce((a, b) => b.createdAtMs > a.createdAtMs ? b : a);
    _keySource = _KeySource.stored;
    _selectedStoredKeyVaultId = newest.vaultId;
  }

  /// Add a key to the library without leaving the editor (#1259): the shared
  /// validating Add dialog, then attach the new key to this profile.
  Future<void> _addLibraryKey() async {
    final key = await showAddKeyDialog(context);
    if (key == null || !mounted) return;
    // The dropdown's items come from savedKeysProvider; wait for the reload
    // so the new value is among them (a missing value is a build assertion).
    await ref.read(savedKeysProvider.future);
    if (!mounted) return;
    setState(() {
      _keySourceTouched = true;
      _keySource = _KeySource.stored;
      _selectedStoredKeyVaultId = key.vaultId;
    });
  }

  /// The selected key's OpenSSH public line, when the library knows it — what
  /// the user pastes into the server's authorized_keys.
  String? _selectedPublicKey() {
    final lib = ref.watch(savedKeysProvider).valueOrNull ?? const <SavedKey>[];
    for (final k in lib) {
      if (k.vaultId == _selectedStoredKeyVaultId) return k.publicKey;
    }
    return null;
  }

  /// Restore the selected stored key's private material in place (#1121):
  /// paste dialog → vault write at the SAME vault id, healing every profile
  /// attached to that key. Uses the vault id directly (not a library id) so it
  /// also works before adoptFromProfiles lands the key in the library.
  Future<void> _reenterStoredKey(String label) async {
    final vaultId = _selectedStoredKeyVaultId;
    if (vaultId == null) return;
    final input = await showReenterKeyDialog(context, name: label);
    if (input == null || !mounted) return;
    await ref.read(keysManagerProvider).restorePemAt(
          vaultId,
          pem: input.pem,
          passphrase: input.passphrase,
        );
    if (mounted) showTopToast(context, 'Key restored');
  }

  String _storedKeyLabel(List<_KeyOption> options, String? id) {
    for (final o in options) {
      if (o.vaultId == id) return o.label;
    }
    return id ?? '';
  }

  /// The "SSH config" tab — two directions. Top: the CURRENT profile rendered
  /// as a copy-ready `~/.ssh/config` Host block (export). Bottom: paste a block
  /// to fill the Details fields (import).
  Widget _buildSshConfigTab(BuildContext context, double keyboardInset) {
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + keyboardInset + 120),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'This profile as an SSH config entry',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          // Live: rebuild the block as the Details fields change so the export
          // always reflects the current settings. authType/IdentityFile changes
          // arrive via parent setState (which recreates this builder).
          ListenableBuilder(
            listenable: Listenable.merge(
              [_titleCtrl, _hostCtrl, _portCtrl, _userCtrl],
            ),
            builder: (context, _) => _buildSshConfigExport(context),
          ),
          const SizedBox(height: 24),
          const Divider(),
          const SizedBox(height: 16),
          Text(
            'Paste an entry from ~/.ssh/config to fill the Details fields '
            '(host, port, user). If it names an IdentityFile you can reuse a '
            'stored key or paste the secret on the Details tab.',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('profile-editor-sshconfig-input'),
            controller: _sshConfigCtrl,
            decoration: const InputDecoration(
              labelText: 'SSH config entry',
              hintText: 'Host prod\n'
                  '  HostName prod.example.com\n'
                  '  User deploy\n'
                  '  IdentityFile ~/.ssh/id_ed25519',
              border: OutlineInputBorder(),
              alignLabelWithHint: true,
            ),
            maxLines: 8,
            minLines: 5,
            autocorrect: false,
            enableSuggestions: false,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            key: const Key('profile-editor-sshconfig-apply'),
            onPressed: _applySshConfig,
            icon: const Icon(Icons.download_done),
            label: const Text('Parse & fill Details'),
          ),
        ],
      ),
    );
  }

  /// The export block: the current Details fields as a copy-ready ssh-config
  /// Host stanza, plus a Copy button. Empty until a host is entered (an empty
  /// host makes the block useless — round-trips to nothing).
  Widget _buildSshConfigExport(BuildContext context) {
    final host = _hostCtrl.text.trim();
    if (host.isEmpty) {
      return Text(
        'Add a host on the Details tab to generate a config entry.',
        key: const Key('profile-editor-sshconfig-export-empty'),
        style: Theme.of(context).textTheme.bodyMedium,
      );
    }
    final port = int.tryParse(_portCtrl.text.trim()) ?? 22;
    // IdentityFile is a hint only — emit it when key auth and a config named a
    // path (the phone never stores a file path; keys live in the vault).
    final identityFile =
        _authKind == _AuthKind.key ? _pendingIdentityFile : null;
    final block = formatSshConfig(
      alias: _configAlias(_titleCtrl.text, host),
      host: host,
      port: port,
      user: _userCtrl.text,
      identityFile: identityFile,
    );
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: SelectableText(
            block,
            key: const Key('profile-editor-sshconfig-export'),
            style: theme.textTheme.bodyMedium?.copyWith(
              fontFamily: 'monospace',
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerRight,
          child: OutlinedButton.icon(
            key: const Key('profile-editor-sshconfig-copy'),
            onPressed: () => _copySshConfig(block),
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('Copy'),
          ),
        ),
      ],
    );
  }

  /// The `Host` alias for the generated config: the profile Name when it's a
  /// single clean token (usable as `ssh <alias>`), else the hostname. A name
  /// like `deploy@prod` or one with spaces isn't a valid alias, so fall back.
  String _configAlias(String title, String host) {
    final t = title.trim();
    if (t.isNotEmpty && !t.contains(RegExp(r'\s')) && !t.contains('@')) {
      return t;
    }
    return host;
  }

  Future<void> _copySshConfig(String block) async {
    await Clipboard.setData(ClipboardData(text: block));
    if (!mounted) return;
    showTopToast(context, 'Copied SSH config entry');
  }

  /// Parse the pasted config and fill Details. One concrete host → apply it;
  /// several → let the user choose; none → toast.
  void _applySshConfig() {
    final entries =
        parseSshConfig(_sshConfigCtrl.text).where((e) => !e.isWildcard).toList();
    if (entries.isEmpty) {
      showTopToast(context, 'No host entry found in that config');
      return;
    }
    if (entries.length == 1) {
      _applyEntry(entries.single, entries);
      return;
    }
    _chooseAndApplyEntry(entries);
  }

  Future<void> _chooseAndApplyEntry(List<SshConfigEntry> entries) async {
    final chosen = await showModalBottomSheet<SshConfigEntry>(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('Choose a host to import'),
            ),
            for (final e in entries)
              ListTile(
                key: Key('profile-editor-sshconfig-choice-${e.alias}'),
                leading: const Icon(Icons.dns_outlined),
                title: Text(e.alias),
                subtitle: Text(e.effectiveHost),
                onTap: () => Navigator.of(sheetCtx).pop(e),
              ),
          ],
        ),
      ),
    );
    if (chosen != null) _applyEntry(chosen, entries);
  }

  /// Fill the Details controllers from a parsed entry, then jump to Details so
  /// the user can review and save. Only overwrites fields the entry provides;
  /// an empty Name is auto-filled `user@host`.
  ///
  /// [all] are the other stanzas from the same paste — a `ProxyJump` alias can
  /// name one of them (#1184 R18).
  void _applyEntry(SshConfigEntry e, List<SshConfigEntry> all) {
    setState(() {
      _hostCtrl.text = e.effectiveHost;
      if (e.port != null) _portCtrl.text = e.port.toString();
      if (e.user != null && e.user!.isNotEmpty) _userCtrl.text = e.user!;
      if (_titleCtrl.text.trim().isEmpty) {
        final u = _userCtrl.text.trim();
        _titleCtrl.text = u.isNotEmpty ? '$u@${e.effectiveHost}' : e.alias;
      }
      if (e.identityFile != null) {
        _authKind = _AuthKind.key;
        _pendingIdentityFile = e.identityFile;
      }
      _applyJumpHosts(e, all);
    });
    _tabs.animateTo(0);
    showTopToast(context, 'Filled from "${e.alias}" — review and save');
  }

  /// #1184 R18-R20: turn the entry's parsed hops into a jump-host selection.
  /// Called from inside [_applyEntry]'s setState.
  ///
  /// A resolvable chain selects the innermost hop in the picker and queues the
  /// links between hops for save. Anything that cannot be imported — an
  /// unresolved hop, a too-deep chain, a ProxyCommand we do not speak — leaves
  /// the picker ALONE (never a dangling reference) and lands in
  /// [_importNotes], which the Details tab shows beside the picker.
  void _applyJumpHosts(SshConfigEntry e, List<SshConfigEntry> all) {
    final notes = <String>[];
    if (e.proxyCommandNote != null) notes.add(e.proxyCommandNote!);

    if (e.proxyJump.isNotEmpty) {
      final profiles =
          ref.read(savedProfilesProvider).value ?? const <SavedProfile>[];
      final outcome = resolveImportedJumpHops(
        // The identity the import is ABOUT — the fields just applied, not the
        // profile the editor opened on (create mode has no identity yet).
        target: SavedProfile(
          title: '',
          host: _hostCtrl.text.trim(),
          port: int.tryParse(_portCtrl.text.trim()) ?? 22,
          username: _userCtrl.text.trim(),
        ),
        hops: e.proxyJump,
        profiles: profiles,
        entries: all,
      );
      notes.addAll(outcome.notes);
      _pendingChainLinks = outcome.chainLinks;
      if (outcome.jumpIdentityKey != null) {
        _jumpIdentityKey = outcome.jumpIdentityKey;
      }
    }
    _importNotes = notes;
  }
}

/// Color section (#1030): swatch button (opens the shared picker), the hex
/// TextField (backing value — `SavedProfile.color` persists exactly this
/// text), and the shared preset chips for one-tap selection. Stateful only to
/// repaint the swatch/selection ring as the controller text changes.
class _ColorSection extends StatefulWidget {
  const _ColorSection({required this.controller});

  final TextEditingController controller;

  @override
  State<_ColorSection> createState() => _ColorSectionState();
}

class _ColorSectionState extends State<_ColorSection> {
  Color? get _current => colorFromHex(widget.controller.text);

  void _setHex(String hex) {
    setState(() => widget.controller.text = hex);
  }

  Future<void> _openPicker() async {
    final result = await showColorPickerSheet(
      context,
      initial: _current,
      title: 'Profile color',
      // Short label: the sheet's action row is three-up on a 360dp phone and a
      // longer label ellipsized on the emulator shot.
      clearLabel: 'No color',
      previewLabel: 'session row',
    );
    if (result == null) return; // cancelled — keep as-is
    _setHex(result.color == null ? '' : hexFromColor(result.color!));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = _current;
    final currentHex = current == null ? null : hexFromColor(current);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            // Custom-color affordance: current swatch (or a neutral palette
            // glyph when colorless) opening the shared picker sheet.
            InkResponse(
              key: const Key('profile-editor-color-custom'),
              onTap: _openPicker,
              radius: 28,
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: current,
                  shape: BoxShape.circle,
                  border: Border.all(color: theme.colorScheme.outlineVariant),
                ),
                child: current == null
                    ? Icon(
                        Icons.palette_outlined,
                        color: theme.colorScheme.onSurfaceVariant,
                      )
                    : null,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ClearableTextField(
                fieldKey: const Key('profile-editor-color'),
                controller: widget.controller,
                decoration: const InputDecoration(
                  labelText: 'Color (optional)',
                  hintText: '#ff8800',
                ),
                autocorrect: false,
                enableSuggestions: false,
                // Repaint the swatch + selection ring on manual hex edits.
                onChanged: (_) => setState(() {}),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // One-tap quick swatches — the shared preset set the picker also
        // offers, kept inline so the common case stays a single tap.
        Wrap(
          key: const Key('profile-editor-color-presets'),
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final preset in colorPickerPresets)
              _PresetSwatch(
                key: Key(
                  'profile-editor-color-preset-${hexFromColor(preset)}',
                ),
                color: preset,
                selected: hexFromColor(preset) == currentHex,
                onTap: () => _setHex(hexFromColor(preset)),
              ),
          ],
        ),
      ],
    );
  }
}

/// Round one-tap swatch chip (44dp) with a selection ring — the editor-side
/// twin of the picker's preset chip.
class _PresetSwatch extends StatelessWidget {
  const _PresetSwatch({
    super.key,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkResponse(
      onTap: onTap,
      radius: 26,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(
            color: selected
                ? theme.colorScheme.onSurface
                : theme.colorScheme.outlineVariant,
            width: selected ? 3 : 1,
          ),
        ),
        child: selected
            ? Icon(
                Icons.check,
                size: 22,
                color: color.computeLuminance() > 0.5
                    ? Colors.black
                    : Colors.white,
              )
            : null,
      ),
    );
  }
}

/// Fixed action footer for the editor (#594). Holds the two actions
/// (`connect-submit` = Save & connect, `profile-editor-save` = Save) and floats
/// directly above the soft keyboard by padding itself with the current
/// keyboard inset. Because the parent Scaffold uses
/// `resizeToAvoidBottomInset:false`, this widget owns the inset entirely, so the
/// buttons stay on-screen and hit-testable with the keyboard up — mirroring the
/// #585 session-menu overlay pattern and the always-reachable PWA editor action.
class _ActionBar extends StatelessWidget {
  const _ActionBar({
    super.key,
    required this.busy,
    required this.keyboardInset,
    required this.onConnect,
    required this.onSave,
  });

  final bool busy;
  final double keyboardInset;
  final VoidCallback? onConnect;
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) {
    return Material(
      // Opaque surface so the floating bar reads as a footer, not transparent
      // over the scrolling fields beneath it.
      color: Theme.of(context).colorScheme.surface,
      elevation: 8,
      child: Padding(
        // bottom: keyboardInset floats the bar above the keyboard; when the
        // keyboard is down it falls back to the safe-area inset.
        padding: EdgeInsets.fromLTRB(
          16,
          12,
          16,
          12 +
              (keyboardInset > 0
                  ? keyboardInset
                  : MediaQuery.paddingOf(context).bottom),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Save & connect (#583): the editor is the new-connection entry now
            // that the inline form is gone. `connect-submit` key keeps the
            // emulator connect smokes addressable. Connects via the chooser's
            // shared path (host-key prompt + initial-command arming).
            FilledButton.icon(
              key: const Key('connect-submit'),
              onPressed: onConnect,
              icon: const Icon(Icons.power_settings_new),
              label: Text(busy ? 'Connecting…' : 'Save & connect'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('profile-editor-save'),
              onPressed: onSave,
              icon: const Icon(Icons.save),
              label: Text(busy ? 'Saving…' : 'Save'),
            ),
          ],
        ),
      ),
    );
  }
}
