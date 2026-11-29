// In-app markdown viewer (#854) — PWA parity.
//
// Opened from the SFTP file browser when a `.md` / `.markdown` file is tapped
// (via the [fileViewerRegistryProvider], which routes markdown here BEFORE the
// generic monospace [TextFileViewerScreen]). On mount it streams the remote file
// into memory through the shared [TextFileFetcher] (the same SFTP download seam
// the text/code viewer uses), then renders it.
//
// Two view modes, mirroring the PWA's markdown viewer:
//   - RENDERED (default): markdown formatted to headings / bold / italic /
//     lists / links / code blocks / tables, via `flutter_markdown_plus`. Links
//     open in the system browser through url_launcher (externalApplication —
//     the same idiom as the terminal URL handler).
//   - RAW: the monospace source (identical to the text/code viewer), reachable
//     via a single chrome toggle in the AppBar (a monochrome Material glyph, no
//     emoji).
//
//   - EDIT (#859): the source in a soft-wrapping monospace text field, saved
//     back to the SAME path through the shared [TextFileWriter] seam (the SFTP
//     write chain from #892). A failed save leaves a PERSISTENT inline error
//     with Retry (never a vanishing toast) and keeps the buffer; leaving the
//     route with unsaved edits prompts first (#842 capture-before-clear).
//     #1227: a file whose bytes don't survive a strict UTF-8 round-trip opens
//     READ-ONLY — Edit is disabled and a persistent banner says why, because a
//     Save would rewrite bytes the user never touched. A leading BOM is kept
//     out of the buffer and written back on Save; CRLF passes through as is.
//
// State is per-route (sessionId + entry) — no global viewer state, so multiple
// sessions don't share preview state.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:markdown/markdown.dart' as md;

import '../services/clipboard.dart';
import '../services/link_browser_router.dart';
import '../services/session_messages.dart';
import '../services/text_file_fetcher.dart';
import '../services/viewer_file_actions.dart';
import 'file_browser_screen.dart';
import 'file_viewer_actions.dart';
import 'mermaid_diagram_view.dart';
import 'sftp_markdown_image.dart';
import 'text_edit_support.dart';
import 'top_toast.dart';
import 'url_action_overlay.dart';

/// Opens a markdown link [href]. Injected as a typedef so widget tests can spy
/// on launches without a platform channel; when it is null the link routes
/// through the shared open path for the session the file was opened over
/// (#1197 R10) — the SAME browser a link extracted from that session's
/// terminal would use.
typedef MarkdownLinkOpener = Future<void> Function(String href);

/// Full-screen markdown preview route for a single remote [entry] on
/// [sessionId]. Rendered by default; toggle to raw source.
class MarkdownFileViewerScreen extends ConsumerStatefulWidget {
  const MarkdownFileViewerScreen({
    super.key,
    required this.sessionId,
    required this.entry,
    this.openLink,
  });

  final String sessionId;
  final SftpEntry entry;

  /// Seam for opening tapped links — null routes through the session's chosen
  /// browser (#1197 R10); tests inject a spy.
  final MarkdownLinkOpener? openLink;

  @override
  ConsumerState<MarkdownFileViewerScreen> createState() =>
      _MarkdownFileViewerScreenState();
}

enum _Phase { fetching, ready, error }

class _MarkdownFileViewerScreenState
    extends ConsumerState<MarkdownFileViewerScreen>
    with TextEditorStateMixin<MarkdownFileViewerScreen> {
  @override
  String get editSessionId => widget.sessionId;
  @override
  SftpEntry get editEntry => widget.entry;
  @override
  String get editKeyPrefix => 'markdown-viewer';

  _Phase _phase = _Phase.fetching;
  String? _errorMessage;
  int _received = 0;
  int? _total;
  bool _started = false;

  /// View mode: rendered (default) vs raw source. Per-route — no global state.
  bool _raw = false;

  /// #1197 R10: a link inside a viewed file opens in the browser chosen for
  /// the session the file was opened over — same rule, same seam as a link
  /// extracted from that session's terminal. An injected [openLink] (tests)
  /// still wins.
  Future<void> _openLink(String href) async {
    final injected = widget.openLink;
    if (injected != null) return injected(href);
    await openDetectedUrlReporting(
      Overlay.maybeOf(context, rootOverlay: true),
      href,
      browser: LinkBrowserContext(
        ref.read(linkBrowserRouterProvider),
        sessionId: widget.sessionId,
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    unawaited(_fetch());
  }

  Future<void> _fetch() async {
    final fetcher = ref.read(textFileFetcherProvider);
    try {
      final loaded = await fetcher.fetchContent(
        widget.sessionId,
        widget.entry,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            _total = total;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        content = loaded.text;
        readOnlyReason = loaded.readOnlyReason;
        hasBom = loaded.hasBom;
        _phase = _Phase.ready;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.error;
        _errorMessage = e.toString();
      });
    }
  }

  void _toggleRaw() {
    setState(() => _raw = !_raw);
  }

  /// #460: copy the WHOLE raw markdown source to the clipboard in one tap
  /// (independent of rendered/raw view mode). Routes through the hardened
  /// labeled-clip helper (#845) and toasts on success.
  Future<void> _copyAll() async {
    final text = content;
    if (text == null || text.isEmpty) return;
    final ok = await copyToClipboard(text);
    if (ok && mounted) showTopToast(context, 'Copied');
  }

  @override
  Widget build(BuildContext context) {
    return wrapEditPop(_buildScaffold(context));
  }

  Widget _buildScaffold(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.entry.name, overflow: TextOverflow.ellipsis),
        actions: [
          // #460: one-tap "Copy all" of the whole raw source (only once loaded).
          if (_phase == _Phase.ready && !editing)
            IconButton(
              key: const Key('markdown-viewer-copy-all'),
              tooltip: 'Copy all',
              icon: const Icon(Icons.copy_all),
              onPressed: () => unawaited(_copyAll()),
            ),
          // #859: Save the edit buffer (shared flow, text_edit_support.dart).
          if (_phase == _Phase.ready && editing && editController != null)
            buildSaveAction(),
          // #1038: Download + Share from any open preview.
          FileViewerActions(
            source: RemoteFileSource(
              sessionId: widget.sessionId,
              entry: widget.entry,
            ),
          ),
          if (_phase == _Phase.ready && !editing)
            IconButton(
              key: const Key('markdown-raw-toggle'),
              // Monochrome Material glyph (no emoji): show the "code" glyph to
              // switch INTO raw source, the "article" glyph to switch back to
              // the rendered document.
              icon: Icon(_raw ? Icons.article_outlined : Icons.code),
              tooltip: _raw ? 'Show rendered' : 'Show raw source',
              onPressed: _toggleRaw,
            ),
          // #859: the third view mode — edit the source in place. #1227:
          // disabled (the banner below the bar says why) when the bytes
          // would not survive a round-trip through the editor.
          if (_phase == _Phase.ready)
            buildEditToggle(const Key('markdown-edit-toggle')),
          // #855: one-tap return to the terminal (collapses the whole
          // browser/viewer stack) — conventional top-right close, rightmost.
          IconButton(
            key: const Key('markdown-viewer-close-to-terminal'),
            tooltip: 'Close — back to terminal',
            icon: const Icon(Icons.close),
            onPressed: () => dismissFileBrowserStack(context),
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    switch (_phase) {
      case _Phase.fetching:
        return _Fetching(received: _received, total: _total);
      case _Phase.error:
        return _ErrorView(message: _errorMessage);
      case _Phase.ready:
        final text = content ?? '';
        if (editing && editController != null) {
          // Prose: the IME keeps autocorrect (#1221).
          return buildEditField(autocorrect: true);
        }
        final document = _raw
            ? _RawContent(text: text)
            : _RenderedContent(
                text: text,
                openLink: _openLink,
                sessionId: widget.sessionId,
                mdPath: widget.entry.path,
              );
        return withReadOnlyBanner(document);
    }
  }
}

/// Rendered markdown. `flutter_markdown_plus` does its own scrolling +
/// selection; links route through [openLink].
class _RenderedContent extends StatelessWidget {
  const _RenderedContent({
    required this.text,
    required this.openLink,
    required this.sessionId,
    required this.mdPath,
  });

  final String text;
  final MarkdownLinkOpener openLink;

  /// Session + .md path threaded to the [imageBuilder] so inline images fetch
  /// over the SAME SFTP connection and resolve relative paths (#946).
  final String sessionId;
  final String mdPath;

  @override
  Widget build(BuildContext context) {
    if (text.isEmpty) {
      return const Center(
        key: Key('markdown-viewer-empty'),
        child: Text('(empty file)'),
      );
    }
    return Markdown(
      key: const Key('markdown-viewer-rendered'),
      data: text,
      selectable: true,
      padding: const EdgeInsets.all(12),
      // `Markdown` defaults extensionSet to gitHubFlavored — tables,
      // strikethrough, fenced code blocks, etc. (PWA-parity feature set).
      // #942/#944: route ```mermaid fenced blocks to an offline-WebView diagram
      // renderer; every other fenced block falls through to the normal code box.
      builders: {'code': MermaidElementBuilder()},
      // #946: inline images render at a bounded size over SFTP and are
      // tap-to-fill (the shared zoomable viewer). Broken/network handled inside.
      imageBuilder: (uri, title, alt) => SftpMarkdownImage(
        sessionId: sessionId,
        mdPath: mdPath,
        uri: uri,
        alt: alt,
      ),
      onTapLink: (txt, href, title) {
        if (href != null && href.isNotEmpty) {
          unawaited(openLink(href));
        }
      },
    );
  }
}

/// Routes ```mermaid fenced code blocks to the offline-WebView diagram renderer
/// (#942, #944), leaving every other fenced block to render as a normal code
/// box.
///
/// Keyed on `code` (not `pre`): a fenced block parses to `<pre><code
/// class="language-…">…</code></pre>`, and a `code` builder leaves the `pre`
/// block's own text path untouched, so non-mermaid code blocks (and inline
/// code) still render their source verbatim. We return the diagram only when the
/// `code` element carries the `language-mermaid` class; returning null otherwise
/// falls through to the default code-block rendering.
class MermaidElementBuilder extends MarkdownElementBuilder {
  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final classes = (element.attributes['class'] ?? '').split(RegExp(r'\s+'));
    if (!classes.contains('language-mermaid')) {
      return null; // not a mermaid fence → default code rendering
    }
    return MermaidDiagramView(source: element.textContent);
  }
}

/// Raw monospace source — the read-only fallback.
///
/// Soft-wraps to the viewport (#1177): markdown source is PROSE, so a single
/// long paragraph line must fold rather than force a sideways pan. This is the
/// one deliberate divergence from the text/code viewer, which keeps its
/// horizontal scroll because code and logs are column-significant.
class _RawContent extends StatelessWidget {
  const _RawContent({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final style =
        Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontFamily: 'monospace',
          fontFamilyFallback: const ['RobotoMono', 'monospace'],
        ) ??
        const TextStyle(fontFamily: 'monospace');
    return Scrollbar(
      child: SingleChildScrollView(
        primary: true,
        padding: const EdgeInsets.all(12),
        child: SelectableText(
          text.isEmpty ? '(empty file)' : text,
          key: const Key('markdown-viewer-raw'),
          style: style,
        ),
      ),
    );
  }
}

class _Fetching extends StatelessWidget {
  const _Fetching({required this.received, this.total});

  final int received;
  final int? total;

  @override
  Widget build(BuildContext context) {
    final t = total;
    final value = (t != null && t > 0) ? (received / t).clamp(0.0, 1.0) : null;
    return Center(
      key: const Key('markdown-viewer-loading'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(width: 160, child: LinearProgressIndicator(value: value)),
          const SizedBox(height: 16),
          Text('Loading…', style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({this.message});

  final String? message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      key: const Key('markdown-viewer-error'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.broken_image_outlined, size: 48, color: scheme.error),
            const SizedBox(height: 12),
            Text(
              message?.isNotEmpty == true
                  ? message!
                  : 'Could not open this file',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ],
        ),
      ),
    );
  }
}
