// Shared edit/save flow for the in-app file viewers (#859, #1227, #1301).
//
// The markdown viewer (#859) and the generic text viewer (#1301) edit through
// ONE implementation: this state mixin (edit buffer, dirty check, discard
// prompt, Save through the shared [TextFileWriter] seam with the #1227 BOM
// rule), plus the edit field and the persistent banners. Each viewer supplies
// only its widget key prefix and its fetch.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/session_messages.dart';
import '../services/text_file_writer.dart';
import 'top_toast.dart';

/// Edit state + actions for a viewer `State`. The viewer sets [content],
/// [readOnlyReason] and [hasBom] from its fetch, and calls
/// `super.dispose()` through the normal chain.
mixin TextEditorStateMixin<T extends ConsumerStatefulWidget>
    on ConsumerState<T> {
  String get editSessionId;
  SftpEntry get editEntry;

  /// Widget key prefix, e.g. `markdown-viewer` or `text-viewer`.
  String get editKeyPrefix;

  /// Last fetched or saved document text (without a BOM).
  String? content;

  /// #1227: non-null when the bytes don't round-trip through strict UTF-8 —
  /// the file is viewable but Edit is disabled, with this text as the banner.
  String? readOnlyReason;

  /// #1227: the file began with a UTF-8 BOM. It is not in [content]; Save
  /// writes it back so the bytes stay exact.
  bool hasBom = false;

  /// The controller owns the edit buffer, so keystrokes rebuild only the Save
  /// button (via a [ValueListenableBuilder]), never the whole document.
  bool editing = false;
  TextEditingController? editController;
  bool saving = false;

  /// Last save failure. Non-null renders the PERSISTENT inline error + Retry;
  /// a vanishing toast is not acceptable for an action the user must re-take.
  String? saveError;

  @override
  void dispose() {
    editController?.dispose();
    super.dispose();
  }

  /// True while the edit buffer differs from the last saved/fetched content.
  bool get editDirty =>
      editing && (editController?.text ?? '') != (content ?? '');

  /// Enter edit mode (seeding the buffer from the fetched source) or leave it —
  /// leaving with unsaved edits goes through the same confirm prompt as a pop.
  void toggleEdit() {
    if (editing) {
      unawaited(leaveEditor(pop: false));
      return;
    }
    setState(() {
      (editController ??= TextEditingController()).text = content ?? '';
      saveError = null;
      editing = true;
    });
  }

  /// Writes the buffer back to the ORIGINAL path through the shared SFTP write
  /// seam. No-op when nothing changed. Success adopts the saved text as the
  /// document and leaves edit mode; failure keeps the buffer and surfaces the
  /// persistent inline error.
  Future<void> saveEdit() async {
    final controller = editController;
    if (controller == null || saving) return;
    final text = controller.text;
    if (text == (content ?? '')) return; // nothing changed → inert
    setState(() {
      saving = true;
      saveError = null;
    });
    try {
      // #1227: U+FEFF encodes to EF BB BF — the BOM the file arrived with.
      await ref
          .read(textFileWriterProvider)
          .write(editSessionId, editEntry.path, hasBom ? '﻿$text' : text);
      if (!mounted) return;
      setState(() {
        content = text;
        saving = false;
        editing = false;
      });
      showTopToast(context, 'Saved');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        saving = false;
        saveError = e.toString();
      });
    }
  }

  /// #842 capture-before-clear: never drop an unsaved buffer silently. Returns
  /// after the editor has been left (or the user chose to keep editing); when
  /// [pop] the route itself is popped on discard.
  Future<void> leaveEditor({required bool pop}) async {
    final navigator = Navigator.of(context);
    if (editDirty) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: Key('$editKeyPrefix-unsaved-dialog'),
          title: const Text('Unsaved changes'),
          content: Text('Discard your edits to ${editEntry.name}?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Keep editing'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Discard'),
            ),
          ],
        ),
      );
      if (discard != true) return; // buffer survives untouched
    }
    if (!mounted) return;
    setState(() {
      editing = false;
      saveError = null;
      editController?.text = content ?? '';
    });
    if (pop) navigator.pop();
  }

  /// While editing, the route never pops straight out — the pop is intercepted
  /// so an unsaved buffer can be confirmed away first. `canPop` deliberately
  /// tracks edit MODE, not dirtiness, so a keystroke doesn't rebuild the screen.
  Widget wrapEditPop(Widget child) => PopScope(
    canPop: !editing,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) return;
      unawaited(leaveEditor(pop: true));
    },
    child: child,
  );

  /// The Save action, rebuilt per keystroke from the controller's listenable.
  Widget buildSaveAction() => ValueListenableBuilder<TextEditingValue>(
    valueListenable: editController!,
    builder: (context, value, _) => IconButton(
      key: Key('$editKeyPrefix-save'),
      tooltip: 'Save',
      icon: const Icon(Icons.save_outlined),
      onPressed: (saving || value.text == (content ?? ''))
          ? null
          : () => unawaited(saveEdit()),
    ),
  );

  /// The Edit / Stop-editing action; disabled when the file is read-only.
  Widget buildEditToggle(Key key) => IconButton(
    key: key,
    icon: Icon(editing ? Icons.edit_off_outlined : Icons.edit_outlined),
    tooltip: editing ? 'Stop editing' : 'Edit',
    onPressed: readOnlyReason == null ? toggleEdit : null,
  );

  Widget buildEditField({required bool autocorrect}) => TextEditContent(
    keyPrefix: editKeyPrefix,
    controller: editController!,
    saving: saving,
    error: saveError,
    onRetry: () => unawaited(saveEdit()),
    autocorrect: autocorrect,
  );

  /// Wraps [document] with the persistent #1227 banner when read-only.
  Widget withReadOnlyBanner(Widget document) {
    final reason = readOnlyReason;
    if (reason == null) return document;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ReadOnlyBanner(keyPrefix: editKeyPrefix, reason: reason),
        Expanded(child: document),
      ],
    );
  }
}

/// Persistent "why can't I edit this" banner (#1227), pinned under the AppBar
/// where the disabled Edit action is.
class ReadOnlyBanner extends StatelessWidget {
  const ReadOnlyBanner({
    super.key,
    required this.keyPrefix,
    required this.reason,
  });

  final String keyPrefix;
  final String reason;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      key: Key('$keyPrefix-edit-disabled'),
      color: theme.colorScheme.secondaryContainer,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Row(
        children: [
          Icon(
            Icons.edit_off_outlined,
            size: 18,
            color: theme.colorScheme.onSecondaryContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              reason,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Edit mode (#859): the source in a soft-wrapping monospace field that fills
/// the viewport, plus — when the last save failed — a PERSISTENT inline error
/// with Retry pinned right where the action is (a toast would vanish before the
/// user could act on it).
///
/// The field SOFT-WRAPS: there is no horizontal scroll view, so a long line
/// folds rather than forcing a sideways pan while typing.
class TextEditContent extends StatelessWidget {
  const TextEditContent({
    super.key,
    required this.keyPrefix,
    required this.controller,
    required this.saving,
    required this.error,
    required this.onRetry,
    required this.autocorrect,
  });

  final String keyPrefix;
  final TextEditingController controller;
  final bool saving;
  final String? error;
  final VoidCallback onRetry;

  /// Prose (markdown) keeps autocorrect; config/code must not have the IME
  /// rewrite what the user typed (#1301).
  final bool autocorrect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style =
        theme.textTheme.bodyMedium?.copyWith(
          fontFamily: 'monospace',
          fontFamilyFallback: const ['RobotoMono', 'monospace'],
        ) ??
        const TextStyle(fontFamily: 'monospace');
    final message = error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (message != null)
          Container(
            key: Key('$keyPrefix-save-error'),
            color: theme.colorScheme.errorContainer,
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
            child: Row(
              children: [
                Icon(
                  Icons.error_outline,
                  size: 18,
                  color: theme.colorScheme.onErrorContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Save failed: $message',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: Key('$keyPrefix-save-retry'),
                  onPressed: saving ? null : onRetry,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              key: Key('$keyPrefix-editor'),
              controller: controller,
              // null maxLines + expands: the field grows to the viewport and
              // scrolls VERTICALLY only — lines soft-wrap, never scroll sideways.
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              keyboardType: TextInputType.multiline,
              // #1221: the FULL keyboard — glide typing, suggestions, voice.
              // `enableSuggestions: false` set Android's NO_SUGGESTIONS flag,
              // which made Gboard drop swipe typing and the voice key.
              autocorrect: autocorrect,
              enableSuggestions: true,
              style: style,
              decoration: const InputDecoration(
                border: InputBorder.none,
                isCollapsed: true,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
