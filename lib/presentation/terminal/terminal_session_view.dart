import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kPrecisePointerPanSlop, kPrimaryMouseButton;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';
import 'package:xterm/xterm.dart';

import '../../application/sessions.dart';
import '../../application/settings.dart';
import '../../application/ssh_terminal_controller.dart';
import '../../data/ssh/port_forwarder.dart' show portForwardingSupported;
import '../../domain/entities/ssh_connection_request.dart';
import 'port_forwards_sheet.dart';
import 'remote_files_sheet.dart';
import 'session_palette.dart';
import 'snippets_sheet.dart';
import 'terminal_clipboard.dart';
import 'terminal_palettes.dart';
import 'terminal_search.dart';
import 'terminal_toolbar.dart';

/// On desktop/web, printable characters arrive as hardware key events; xterm's
/// default text-input path only feeds them via the platform IME (mobile). So
/// desktop uses hardware-keyboard mode; mobile keeps the soft keyboard.
bool get _useHardwareKeyboard =>
    kIsWeb ||
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.macOS ||
    defaultTargetPlatform == TargetPlatform.linux;

/// Renders a single [TerminalSession]: its live terminal, connection status,
/// reconnect banner, and the special-key toolbar.
///
/// The [TerminalView] is built ONCE (outside the status [AnimatedBuilder]) and
/// keeps a dedicated [FocusNode], so status changes during connect don't
/// rebuild it or steal keyboard focus. Focus is (re)requested whenever a
/// connection becomes ready.
/// Whether the platform uses ⌘ (rather than Ctrl) for copy and paste.
bool get _appleKeys =>
    defaultTargetPlatform == TargetPlatform.macOS ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// Copy/paste keys for Windows, Linux and Android hardware keyboards.
///
/// xterm's defaults bind Ctrl+A to select-all, which swallows the shell's
/// "start of line" (^A) — one of the most used readline keys. Terminals use
/// Ctrl+Shift for their own actions, so that is where select-all and copy go.
/// Ctrl+V keeps pasting, as Windows users expect. Apple platforms keep the
/// library defaults (⌘C/⌘V/⌘A), which never collide with the shell.
Map<ShortcutActivator, Intent>? get _terminalShortcuts =>
    _appleKeys
        ? null
        : {
            const SingleActivator(
              LogicalKeyboardKey.keyC,
              control: true,
              shift: true,
            ): CopySelectionTextIntent.copy,
            const SingleActivator(
              LogicalKeyboardKey.keyV,
              control: true,
              shift: true,
            ): const PasteTextIntent(SelectionChangedCause.keyboard),
            const SingleActivator(LogicalKeyboardKey.keyV, control: true):
                const PasteTextIntent(SelectionChangedCause.keyboard),
            const SingleActivator(
              LogicalKeyboardKey.keyA,
              control: true,
              shift: true,
            ): const SelectAllTextIntent(SelectionChangedCause.keyboard),
            // The classic terminal pair (PuTTY, xterm, Windows console).
            const SingleActivator(LogicalKeyboardKey.insert, control: true):
                CopySelectionTextIntent.copy,
            const SingleActivator(LogicalKeyboardKey.insert, shift: true):
                const PasteTextIntent(SelectionChangedCause.keyboard),
          };

const _defaultFontSize = 14.0;

class TerminalSessionView extends ConsumerStatefulWidget {
  const TerminalSessionView({
    required this.session,
    this.accent = Colors.teal,
    this.active = false,
    this.compact = false,
    this.onWorkspaceKey,
    super.key,
  });

  final TerminalSession session;

  /// Per-session accent (matches the tab), used for the target-host header and
  /// terminal border so the active connection is unmistakable.
  final Color accent;

  /// Whether this is the currently selected tab. When it flips to true the
  /// terminal grabs keyboard focus so the user can type immediately.
  final bool active;

  /// Phone/compact workspace layout: uses a slimmer target header and omits the
  /// host name that the active tab directly above already shows.
  final bool compact;

  /// Tab shortcuts (⌘T, ⌘W, ⌘1…9 …) from the workspace. Given first refusal on
  /// every key so the terminal never swallows them.
  final FocusOnKeyEventCallback? onWorkspaceKey;

  @override
  ConsumerState<TerminalSessionView> createState() =>
      _TerminalSessionViewState();
}

class _TerminalSessionViewState extends ConsumerState<TerminalSessionView> {
  final _focusNode = FocusNode(debugLabel: 'terminal');

  /// The terminal's text selection, shared with the toolbar's Copy key and
  /// the desktop right-click menu.
  final _selection = TerminalController();

  SshTerminalController get _controller => widget.session.controller;

  /// Scroll position of the terminal, so a search can bring a hit into view.
  final _scroll = ScrollController();
  final _viewKey = GlobalKey<TerminalViewState>();

  // Scrollback search.
  bool _searchOpen = false;
  final _searchText = TextEditingController();
  late final _searchFocus = FocusNode(
    debugLabel: 'terminal search',
    onKeyEvent: _onSearchKey,
  );
  Timer? _searchDebounce;
  String _lastSearchQuery = '';
  List<SearchMatch> _matches = const [];

  /// One highlight per hit, in the same order. Its anchors move with the text
  /// as new output scrolls in, so a hit stays marked where it really is.
  final _hitMarks = <TerminalHighlight>[];
  TerminalHighlight? _currentMark;
  int _current = -1;

  static const _searchLimit = 1000;
  static const _searchDebounceThreshold = 500;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onStatusChanged);
    _controller.onRemoteCopy = _onRemoteCopy;
  }

  /// tmux or vim on the server copied something into this device's clipboard.
  void _onRemoteCopy(String text) {
    if (!mounted || !widget.active) return;
    final lines = '\n'.allMatches(text.trimRight()).length + 1;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            lines > 1
                ? 'Copied $lines lines from the server'
                : 'Copied from the server',
          ),
        ),
      );
  }

  @override
  void didUpdateWidget(TerminalSessionView old) {
    super.didUpdateWidget(old);
    // Reconnect swaps in a new controller for the same session id.
    if (old.session.controller != _controller) {
      old.session.controller.removeListener(_onStatusChanged);
      old.session.controller.onRemoteCopy = null;
      _controller.addListener(_onStatusChanged);
      _controller.onRemoteCopy = _onRemoteCopy;
    }
    // Became the selected tab → focus so typing goes here right away.
    if (!old.active && widget.active) _focusTerminal();
  }

  /// Ctrl (⌘ on Apple) with = / - / 0 makes the text larger, smaller, or the
  /// default size — the same keys as browsers and editors.
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (widget.onWorkspaceKey?.call(node, event) == KeyEventResult.handled) {
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // Ctrl+C copies when text is selected (as in Windows Terminal) and is the
    // shell's interrupt otherwise. Selecting text first is a clear sign the
    // user wants it copied, not the running command stopped.
    if (!_appleKeys &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyC &&
        HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        _selection.selection != null) {
      copySelection(_controller.terminal, _selection);
      return KeyEventResult.handled;
    }
    // The copy shortcuts (Ctrl+Shift+C, Ctrl+Insert, ⌘C) went to xterm's own
    // copy, which leaves the text selected until something else clears it.
    // Copy here instead, like Ctrl+C and the menu: copied means done.
    if (event is KeyDownEvent && _selection.selection != null) {
      final k = HardwareKeyboard.instance;
      final key = event.logicalKey;
      final copy = _appleKeys
          ? key == LogicalKeyboardKey.keyC &&
              k.isMetaPressed &&
              !k.isControlPressed &&
              !k.isShiftPressed &&
              !k.isAltPressed
          : k.isControlPressed &&
              !k.isAltPressed &&
              !k.isMetaPressed &&
              ((key == LogicalKeyboardKey.keyC && k.isShiftPressed) ||
                  (key == LogicalKeyboardKey.insert && !k.isShiftPressed));
      if (copy) {
        copySelection(_controller.terminal, _selection);
        return KeyEventResult.handled;
      }
    }
    // Find in scrollback: ⌘F on Apple, Ctrl+Shift+F elsewhere (plain Ctrl+F
    // is the shell's cursor-forward).
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.keyF) {
      final k = HardwareKeyboard.instance;
      final find = _appleKeys
          ? k.isMetaPressed && !k.isControlPressed && !k.isShiftPressed
          : k.isControlPressed && k.isShiftPressed && !k.isMetaPressed;
      if (find && !k.isAltPressed) {
        _openSearch();
        return KeyEventResult.handled;
      }
    }
    final keyboard = HardwareKeyboard.instance;
    final modifier = defaultTargetPlatform == TargetPlatform.macOS
        ? keyboard.isMetaPressed
        : keyboard.isControlPressed;
    if (!modifier || keyboard.isAltPressed) return KeyEventResult.ignored;

    final key = event.logicalKey;
    final settings = ref.read(settingsProvider.notifier);
    final size = ref.read(settingsProvider).fontSize;
    if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.add ||
        key == LogicalKeyboardKey.numpadAdd) {
      settings.setFontSize(size + 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.minus ||
        key == LogicalKeyboardKey.numpadSubtract) {
      settings.setFontSize(size - 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
      settings.setFontSize(_defaultFontSize);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Shows or hides the on-screen keyboard. Reading output with half the
  /// screen under the keyboard is the usual phone annoyance.
  void _toggleKeyboard() {
    final keyboardUp = View.of(context).viewInsets.bottom > 0;
    if (keyboardUp) {
      SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    } else {
      _focusNode.requestFocus();
      SystemChannels.textInput.invokeMethod<void>('TextInput.show');
    }
  }

  Future<void> _showTerminalMenu(Offset position) async {
    final terminal = _controller.terminal;
    final hasSelection = _selection.selection != null;
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        PopupMenuItem(
          value: 'copy',
          enabled: hasSelection,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.copy),
            title: const Text('Copy'),
            trailing: _ShortcutHint(_appleKeys ? '⌘C' : 'Ctrl+Shift+C'),
          ),
        ),
        PopupMenuItem(
          value: 'paste',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.content_paste),
            title: const Text('Paste'),
            trailing: _ShortcutHint(_appleKeys ? '⌘V' : 'Ctrl+V'),
          ),
        ),
        PopupMenuItem(
          value: 'all',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.select_all),
            title: const Text('Select all'),
            trailing: _ShortcutHint(_appleKeys ? '⌘A' : 'Ctrl+Shift+A'),
          ),
        ),
      ],
    );
    switch (choice) {
      case 'copy':
        await copySelection(terminal, _selection);
      case 'paste':
        final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        if (text != null && text.isNotEmpty) {
          terminal.paste(text);
          _selection.clearSelection();
        }
      case 'all':
        selectVisible(terminal, _selection);
    }
    if (mounted) _focusNode.requestFocus();
  }

  void _onStatusChanged() {
    // Only the visible tab may claim focus: several sessions can come up at
    // once (e.g. every tab redialling after the app returns from the
    // background), and a hidden one grabbing focus would send typing there.
    if (widget.active && _controller.status == SshConnectionStatus.connected) {
      _focusTerminal();
    }
  }

  void _focusTerminal() {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  // ---- Scrollback search -------------------------------------------------

  void _openSearch() {
    if (_searchOpen) {
      _searchFocus.requestFocus();
      _searchText.selection =
          TextSelection(baseOffset: 0, extentOffset: _searchText.text.length);
      return;
    }
    // Start from the selected text, the way editors do.
    final range = _selection.selection;
    if (range != null) {
      final picked = _controller.terminal.buffer.getText(range).trim();
      if (picked.isNotEmpty && !picked.contains('\n')) {
        _searchText.text = picked;
      }
    }
    setState(() => _searchOpen = true);
    _searchText.selection =
        TextSelection(baseOffset: 0, extentOffset: _searchText.text.length);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchFocus.requestFocus();
      if (_searchText.text.isNotEmpty) _runSearch(_searchText.text);
    });
  }

  void _closeSearch() {
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _lastSearchQuery = '';
    _clearMarks();
    setState(() {
      _searchOpen = false;
      _matches = const [];
      _current = -1;
    });
    // Back to the live end of the output.
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    _focusNode.requestFocus();
  }

  void _clearMarks() {
    for (final mark in _hitMarks) {
      _disposeMark(mark);
    }
    _hitMarks.clear();
    if (_currentMark != null) _disposeMark(_currentMark!);
    _currentMark = null;
  }

  void _disposeMark(TerminalHighlight mark) {
    mark.dispose();
    mark.p1.dispose();
    mark.p2.dispose();
  }

  TerminalHighlight _mark(SearchMatch m, Color color) {
    final buffer = _controller.terminal.buffer;
    return _selection.highlight(
      p1: buffer.createAnchor(m.startCol, m.startRow),
      p2: buffer.createAnchor(m.endCol, m.endRow),
      color: color,
    );
  }

  void _onSearchChanged(String query) {
    _searchDebounce?.cancel();
    if (query.isEmpty ||
        _controller.terminal.buffer.lines.length <= _searchDebounceThreshold) {
      _runSearch(query);
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 120), () {
      _searchDebounce = null;
      if (mounted && _searchOpen) _runSearch(query);
    });
  }

  void _runSearch(String query) {
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _lastSearchQuery = query;
    _clearMarks();
    final buffer = _controller.terminal.buffer;
    final matches = findInBuffer(buffer, query, limit: _searchLimit);
    for (final m in matches) {
      _hitMarks.add(_mark(m, _hitColor));
    }
    setState(() {
      _matches = matches;
      // Newest first: what you are looking for is usually what just scrolled by.
      _current = matches.isEmpty ? -1 : matches.length - 1;
    });
    _showCurrent();
  }

  /// [delta] -1 goes to the older (higher) hit, +1 to the newer; both wrap.
  void _step(int delta) {
    if (_matches.isEmpty) return;
    setState(() {
      _current = (_current + delta) % _matches.length;
      if (_current < 0) _current += _matches.length;
    });
    _showCurrent();
  }

  void _showCurrent() {
    if (_currentMark != null) _disposeMark(_currentMark!);
    _currentMark = null;
    if (_current < 0 || _current >= _matches.length) return;
    final match = _matches[_current];
    // Follow the anchor rather than the row number: output that arrived since
    // the search may have shifted the text.
    final anchor = _hitMarks[_current].p1;
    if (!anchor.attached) return; // Scrolled out of the buffer meanwhile.
    final row = anchor.offset.y;
    final shift = row - match.startRow;
    _currentMark = _mark(
      SearchMatch(
        row,
        match.startCol,
        match.endRow + shift,
        match.endCol,
      ),
      _currentColor,
    );
    _reveal(row);
  }

  /// Scrolls so buffer [row] sits in the middle of the view.
  void _reveal(int row) {
    final view = _viewKey.currentState;
    if (view == null || !_scroll.hasClients) return;
    final lineHeight = view.renderTerminal.lineHeight;
    final position = _scroll.position;
    final target = row * lineHeight -
        position.viewportDimension / 2 +
        lineHeight / 2;
    _scroll.jumpTo(target.clamp(0.0, position.maxScrollExtent));
  }

  KeyEventResult _onSearchKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    if (key == LogicalKeyboardKey.escape) {
      _closeSearch();
      return KeyEventResult.handled;
    }
    // Plain Enter goes through onSubmitted (it also comes from soft keyboards);
    // Shift+Enter and F3 are handled here.
    if (shift &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter)) {
      _step(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f3) {
      _step(shift ? 1 : -1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  static const _hitColor = Color(0x55FFC107);
  static const _currentColor = Color(0x99FF6D00);

  Widget _buildSearchBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final query = _searchText.text;
    final String count;
    if (query.isEmpty) {
      count = '';
    } else if (_matches.isEmpty) {
      count = 'No matches';
    } else {
      final more = _matches.length >= _searchLimit ? '+' : '';
      count = '${_current + 1}/${_matches.length}$more';
    }
    final find = _appleKeys ? '⌘F' : 'Ctrl+Shift+F';
    return Material(
      color: scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
        child: Row(
          children: [
            Icon(Icons.search, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _searchText,
                focusNode: _searchFocus,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: 'Find in output ($find)',
                ),
                onChanged: _onSearchChanged,
                onSubmitted: (_) {
                  _searchDebounce?.cancel();
                  _searchDebounce = null;
                  if (_lastSearchQuery != _searchText.text) {
                    _runSearch(_searchText.text);
                  } else {
                    _step(-1);
                  }
                  _searchFocus.requestFocus();
                },
                // Keep the keyboard up after Enter so the next hit is one
                // more tap away.
                onEditingComplete: () {},
              ),
            ),
            Text(
              count,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: _matches.isEmpty && query.isNotEmpty
                        ? scheme.error
                        : scheme.onSurfaceVariant,
                  ),
            ),
            IconButton(
              tooltip: 'Older match (Enter)',
              icon: const Icon(Icons.keyboard_arrow_up),
              visualDensity: VisualDensity.compact,
              onPressed: _matches.isEmpty ? null : () => _step(-1),
            ),
            IconButton(
              tooltip: 'Newer match (Shift+Enter)',
              icon: const Icon(Icons.keyboard_arrow_down),
              visualDensity: VisualDensity.compact,
              onPressed: _matches.isEmpty ? null : () => _step(1),
            ),
            IconButton(
              tooltip: 'Close (Esc)',
              icon: const Icon(Icons.close),
              visualDensity: VisualDensity.compact,
              onPressed: _closeSearch,
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _controller.removeListener(_onStatusChanged);
    _controller.onRemoteCopy = null;
    _clearMarks();
    _focusNode.dispose();
    _selection.dispose();
    _scroll.dispose();
    _searchText.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final fontSize = ref.watch(settingsProvider.select((s) => s.fontSize));
    final palette = TerminalPalette.byId(
      ref.watch(settingsProvider.select((s) => s.terminalPaletteId)),
    );
    final showDesktopToolbar =
        ref.watch(settingsProvider.select((s) => s.showDesktopToolbar));
    final useHardware = _useHardwareKeyboard;
    final showToolbar = !useHardware || showDesktopToolbar;

    return Column(
      children: [
        _TargetHeader(
          request: widget.session.request,
          accent: widget.accent,
          compact: widget.compact,
          onOpenFiles: _openFiles,
          onSnippets: _openSnippets,
          onSearch: _openSearch,
          searchShortcut: _appleKeys ? '⌘F' : 'Ctrl+Shift+F',
          controller: _controller,
          onForwards: portForwardingSupported
              ? () => showPortForwardsSheet(
                    context,
                    controller: _controller,
                    request: widget.session.request,
                  )
              : null,
          onSaveServer:
              widget.session.request.hostId == null ? _saveQuickConnect : null,
          onSaveOutput: _saveOutput,
          onCopyOutput: _copyAllOutput,
          onClearOutput: _clearOutput,
          onReconnect: _reconnect,
          showToolbarToggle: useHardware,
          toolbarVisible: showDesktopToolbar,
          onToggleToolbar: () => ref
              .read(settingsProvider.notifier)
              .setShowDesktopToolbar(!showDesktopToolbar),
        ),
        // Only the status strip rebuilds on connection-state changes.
        AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            if (_controller.retryPending) {
              return _ReconnectBanner(
                message: 'Connection lost. Reconnecting automatically… '
                    '(attempt ${_controller.retryAttempt} of '
                    '${SshTerminalController.retryDelays.length})',
                onReconnect: _reconnect,
                reconnectLabel: 'Reconnect now',
                onStop: _controller.cancelAutoReconnect,
              );
            }
            switch (_controller.status) {
              case SshConnectionStatus.connecting:
                return const LinearProgressIndicator(minHeight: 2);
              case SshConnectionStatus.failed:
                return _ReconnectBanner(
                  message: _controller.errorMessage ?? 'Connection failed',
                  onReconnect: _reconnect,
                );
              case SshConnectionStatus.closed:
                return _ReconnectBanner(
                  message: 'Disconnected.',
                  onReconnect: _reconnect,
                );
              case SshConnectionStatus.idle:
              case SshConnectionStatus.connected:
                return const SizedBox.shrink();
            }
          },
        ),
        if (_searchOpen) _buildSearchBar(context),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              // Must match the terminal's own background, or the inset padding
              // below shows as a stripe in a different colour.
              color: palette.theme.background,
              border: Border(
                left: BorderSide(color: widget.accent, width: 3),
              ),
            ),
            // Small dark inset (terminal background) so the top row — which
            // xterm renders partially when the height isn't an exact multiple
            // of the line height — doesn't butt up against the header and look
            // like it overlaps it.
            padding: const EdgeInsets.only(top: 6),
            child: _PinchToZoom(
              fontSize: fontSize,
              onChanged: (size) =>
                  ref.read(settingsProvider.notifier).setFontSize(size),
              child: _ClickClearsSelection(
                selection: _selection,
                child: TerminalView(
                  _controller.terminal,
                  key: _viewKey,
                  controller: _selection,
                  scrollController: _scroll,
                  focusNode: _focusNode,
                  // Desktop: right-click for Copy / Paste / Select all. Touch
                  // copies through the toolbar's Copy key instead.
                  onSecondaryTapDown: useHardware
                      ? (details, _) => _showTerminalMenu(details.globalPosition)
                      : null,
                  autofocus: true,
                  hardwareKeyboardOnly: useHardware,
                  theme: palette.viewTheme,
                  textStyle: TerminalStyle(fontSize: fontSize),
                  shortcuts: _terminalShortcuts,
                  onKeyEvent: _onKeyEvent,
                ),
              ),
            ),
          ),
        ),
        // Toolbar sends keys programmatically; exclude it from focus traversal
        // so tapping a key never steals keyboard focus from the terminal.
        if (showToolbar)
          ExcludeFocus(
            child: TerminalToolbar(
              terminal: _controller.terminal,
              selection: _selection,
              production: widget.session.request.production,
              onToggleKeyboard: useHardware ? null : _toggleKeyboard,
            ),
          ),
      ],
    );
  }

  Future<void> _openSnippets() async {
    final text = await showSnippetsSheet(
      context,
      production: widget.session.request.production,
    );
    if (text == null || text.isEmpty || !mounted) return;
    _controller.terminal.onOutput?.call(text);
    _focusTerminal();
  }

  void _reconnect() =>
      ref.read(sessionsProvider.notifier).reconnect(widget.session.id);

  void _saveQuickConnect() {
    context.pushNamed('newHost', extra: widget.session.request);
  }

  Future<void> _copyAllOutput() async {
    final messenger = ScaffoldMessenger.of(context);
    final text = _controller.exportScrollback();
    if (text.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: Text('No terminal output to copy yet.')),
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    messenger.showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 1),
        content: Text('Copied terminal output'),
      ),
    );
  }

  Future<void> _saveOutput() async {
    final messenger = ScaffoldMessenger.of(context);
    final text = _controller.exportScrollback();
    if (text.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: Text('No terminal output to save yet.')),
      );
      return;
    }
    final safeName = widget.session.request.displayName
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final fileName = '${safeName.isEmpty ? 'session' : safeName}.log';
    final bytes = Uint8List.fromList(utf8.encode(text));
    try {
      final isDesktop = !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.macOS ||
              defaultTargetPlatform == TargetPlatform.linux);
      String? savedPath;
      if (isDesktop) {
        final loc = await getSaveLocation(suggestedName: fileName);
        if (loc == null) return;
        await XFile.fromData(bytes, name: fileName).saveTo(loc.path);
        savedPath = loc.path;
      } else {
        final dir = await getApplicationDocumentsDirectory();
        final path = '${dir.path}/$fileName';
        await XFile.fromData(bytes, name: fileName).saveTo(path);
        savedPath = path;
      }
      messenger.showSnackBar(
        SnackBar(content: Text('Saved terminal output to $savedPath')),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not save output: $e')),
      );
    }
  }

  void _clearOutput() {
    _clearMarks();
    _selection.clearSelection();
    // ESC[2J clears visible screen, ESC[3J clears scrollback, ESC[H homes cursor.
    _controller.terminal.write('\x1b[2J\x1b[3J\x1b[H');
    _focusTerminal();
  }

  /// Opens file transfer on this session's live connection.
  Future<void> _openFiles() async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      final sftp = await _controller.openFiles();
      if (sftp == null) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Connect first to browse files.')),
        );
        return;
      }
      try {
        if (!navigator.mounted) return;
        await showRemoteFiles(
          navigator.context,
          sftp: sftp,
          title: widget.session.request.displayName,
        );
      } finally {
        // Release the channel; a failure here only means the link is gone.
        sftp.close().ignore();
      }
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not open files: $e')),
      );
    }
  }
}

/// Always-visible bar naming the host this terminal is connected to, tinted
/// with the session's accent color — so it is clear which host you're typing
/// to when several tabs are open.
class _TargetHeader extends StatelessWidget {
  const _TargetHeader({
    required this.request,
    required this.accent,
    required this.compact,
    required this.onOpenFiles,
    required this.onSnippets,
    required this.onSearch,
    required this.searchShortcut,
    required this.controller,
    required this.onForwards,
    this.onSaveServer,
    required this.onSaveOutput,
    required this.onCopyOutput,
    required this.onClearOutput,
    required this.onReconnect,
    required this.showToolbarToggle,
    required this.toolbarVisible,
    required this.onToggleToolbar,
  });

  final SshTerminalController controller;

  /// Opens the port-forward sheet; null where forwarding is unavailable.
  final VoidCallback? onForwards;

  final SshConnectionRequest request;
  final Color accent;
  final bool compact;

  /// Opens saved command snippets for this session.
  final VoidCallback onSnippets;

  /// Opens find-in-output for this terminal.
  final VoidCallback onSearch;
  final String searchShortcut;

  /// Opens the remote file browser for this connection.
  final VoidCallback onOpenFiles;

  /// Saves an ad-hoc quick-connect session as a permanent server; null when
  /// already backed by a saved host.
  final VoidCallback? onSaveServer;

  final VoidCallback onSaveOutput;
  final VoidCallback onCopyOutput;
  final VoidCallback onClearOutput;
  final VoidCallback onReconnect;

  /// Desktop-only toggle for the on-screen special-key toolbar.
  final bool showToolbarToggle;
  final bool toolbarVisible;
  final VoidCallback onToggleToolbar;

  @override
  Widget build(BuildContext context) {
    final address = request.username.isEmpty
        ? '${request.host}:${request.port}'
        : '${request.username}@${request.host}:${request.port}';
    // Name the bastion too: a failure is often at the jump host, not the
    // server, and the header is where people look first.
    final jump = request.jump;
    final tmux = request.tmuxSession;
    final target = [
      jump == null ? address : '$address  via ${jump.displayName}',
      if (tmux != null) 'tmux $tmux',
    ].join('  ·  ');
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 12,
        vertical: compact ? 2 : 6,
      ),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.16),
        border: Border(
          left: BorderSide(color: accent, width: 4),
          bottom: BorderSide(color: Theme.of(context).dividerColor),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.circle, size: compact ? 8 : 10, color: accent),
          const SizedBox(width: 8),
          if (!compact) ...[
            Text(
              request.displayName,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (request.production) ...[
              const SizedBox(width: 8),
              const ProductionBadge(),
            ],
            const SizedBox(width: 10),
          ] else if (request.production) ...[
            const ProductionBadge(),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: Text(
              target,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 11.5 : 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (onForwards != null)
            ListenableBuilder(
              listenable: controller.forwardsListenable,
              builder: (context, _) {
                final forwards = controller.forwards;
                final open = forwards
                    .where((f) => f.status == ForwardStatus.listening)
                    .length;
                final failed =
                    forwards.any((f) => f.status == ForwardStatus.failed);
                return IconButton(
                  tooltip: forwards.isEmpty
                      ? 'Port forwarding'
                      : 'Port forwarding ($open of ${forwards.length} open)',
                  visualDensity: VisualDensity.compact,
                  padding: compact ? const EdgeInsets.all(4) : null,
                  constraints: compact
                      ? const BoxConstraints(minWidth: 32, minHeight: 32)
                      : null,
                  onPressed: onForwards,
                  icon: Badge(
                    isLabelVisible: forwards.isNotEmpty,
                    backgroundColor: failed
                        ? Theme.of(context).colorScheme.error
                        : (open > 0 ? Colors.green : null),
                    label: Text(failed ? '!' : '$open'),
                    child: const Icon(Icons.swap_horiz, size: 18),
                  ),
                );
              },
            ),
          IconButton(
            tooltip: 'Saved commands',
            icon: const Icon(Icons.bolt_outlined, size: 18),
            visualDensity: VisualDensity.compact,
            padding: compact ? const EdgeInsets.all(4) : null,
            constraints: compact
                ? const BoxConstraints(minWidth: 32, minHeight: 32)
                : null,
            onPressed: onSnippets,
          ),
          IconButton(
            tooltip: 'Find in output ($searchShortcut)',
            icon: const Icon(Icons.search, size: 18),
            visualDensity: VisualDensity.compact,
            padding: compact ? const EdgeInsets.all(4) : null,
            constraints: compact
                ? const BoxConstraints(minWidth: 32, minHeight: 32)
                : null,
            onPressed: onSearch,
          ),
          // Sits in the header rather than the key toolbar: it belongs to the
          // connection, not to typing, and here it is visible without scrolling.
          IconButton(
            tooltip: 'Browse files on this server',
            icon: const Icon(Icons.folder_outlined, size: 18),
            visualDensity: VisualDensity.compact,
            padding: compact ? const EdgeInsets.all(4) : null,
            constraints: compact
                ? const BoxConstraints(minWidth: 32, minHeight: 32)
                : null,
            onPressed: onOpenFiles,
          ),
          PopupMenuButton<String>(
            tooltip: 'Session actions',
            icon: const Icon(Icons.more_vert, size: 18),
            padding: EdgeInsets.zero,
            constraints: compact
                ? const BoxConstraints(minWidth: 32, minHeight: 32)
                : null,
            onSelected: (v) {
              switch (v) {
                case 'save_server':
                  onSaveServer?.call();
                case 'toggle_toolbar':
                  onToggleToolbar();
                case 'save_output':
                  onSaveOutput();
                case 'copy_output':
                  onCopyOutput();
                case 'clear':
                  onClearOutput();
                case 'reconnect':
                  onReconnect();
              }
            },
            itemBuilder: (_) => [
              if (onSaveServer != null)
                const PopupMenuItem(
                  value: 'save_server',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.bookmark_add_outlined),
                    title: Text('Save server…'),
                  ),
                ),
              if (showToolbarToggle)
                PopupMenuItem(
                  value: 'toggle_toolbar',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.keyboard_outlined),
                    title: Text(
                      toolbarVisible ? 'Hide key toolbar' : 'Show key toolbar',
                    ),
                  ),
                ),
              const PopupMenuItem(
                value: 'save_output',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.save_alt),
                  title: Text('Save output…'),
                ),
              ),
              const PopupMenuItem(
                value: 'copy_output',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.copy_all),
                  title: Text('Copy all output'),
                ),
              ),
              const PopupMenuItem(
                value: 'clear',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.cleaning_services_outlined),
                  title: Text('Clear scrollback'),
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem(
                value: 'reconnect',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.refresh),
                  title: Text('Reconnect'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ReconnectBanner extends StatelessWidget {
  const _ReconnectBanner({
    required this.message,
    required this.onReconnect,
    this.reconnectLabel = 'Reconnect',
    this.onStop,
  });

  final String message;
  final VoidCallback onReconnect;
  final String reconnectLabel;

  /// Cancels a scheduled automatic reconnect; the Stop button shows only when
  /// one is pending.
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    // Loud enough to notice at a glance: a dropped session that looks like a
    // quiet one is how commands get typed into nothing.
    final scheme = Theme.of(context).colorScheme;
    return MaterialBanner(
      backgroundColor: scheme.errorContainer,
      leading: Icon(
        onStop != null ? Icons.sync : Icons.link_off,
        color: scheme.onErrorContainer,
      ),
      content: Text(
        '$message  Press Enter or tap $reconnectLabel.',
        style: TextStyle(color: scheme.onErrorContainer),
      ),
      actions: [
        if (onStop != null)
          TextButton(
            onPressed: onStop,
            style: TextButton.styleFrom(
              foregroundColor: scheme.onErrorContainer,
            ),
            child: const Text('Stop'),
          ),
        FilledButton.icon(
          onPressed: onReconnect,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text(reconnectLabel),
        ),
      ],
    );
  }
}

/// A left click in the terminal drops the current selection, as in other
/// terminals.
///
/// xterm clears it only when its tap gesture wins, and a click whose pointer
/// wobbles a couple of pixels is read as a drag instead: it replaced the
/// selection with a one-character block that then stayed until the next
/// keystroke. So the selection is cleared on the press itself, and a "drag"
/// too short to be meant as one is dropped when the button comes up.
///
/// Mouse only: a finger drag scrolls, and scrolling must keep the selection.
/// The right button is left alone so the context menu can still copy.
class _ClickClearsSelection extends StatefulWidget {
  const _ClickClearsSelection({required this.selection, required this.child});

  final TerminalController selection;
  final Widget child;

  /// A drag shorter than this is a click that moved, not a selection.
  static const clickTolerance = 6.0;

  @override
  State<_ClickClearsSelection> createState() => _ClickClearsSelectionState();
}

class _ClickClearsSelectionState extends State<_ClickClearsSelection> {
  Offset? _down;

  void _onDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.mouse || e.buttons != kPrimaryMouseButton) {
      _down = null;
      return;
    }
    _down = e.position;
    if (widget.selection.selection != null) widget.selection.clearSelection();
  }

  void _onUp(PointerUpEvent e) {
    final down = _down;
    _down = null;
    if (down == null) return;
    final moved = (e.position - down).distance;
    // Below the pan slop nothing was dragged (a double-click's word stays).
    if (moved >= kPrecisePointerPanSlop &&
        moved < _ClickClearsSelection.clickTolerance &&
        widget.selection.selection != null) {
      widget.selection.clearSelection();
    }
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: _onDown,
        onPointerUp: _onUp,
        onPointerCancel: (_) => _down = null,
        child: widget.child,
      );
}

/// Two-finger pinch on the terminal changes the text size.
///
/// Listens to raw pointers instead of joining the gesture arena, so the
/// terminal keeps its own scrolling and selection gestures untouched.
class _PinchToZoom extends StatefulWidget {
  const _PinchToZoom({
    required this.fontSize,
    required this.onChanged,
    required this.child,
  });

  final double fontSize;
  final ValueChanged<double> onChanged;
  final Widget child;

  @override
  State<_PinchToZoom> createState() => _PinchToZoomState();
}

class _PinchToZoomState extends State<_PinchToZoom> {
  final Map<int, Offset> _touches = {};
  double? _startDistance;
  double _startSize = _defaultFontSize;

  double _distance() {
    final points = _touches.values.toList();
    return (points[0] - points[1]).distance;
  }

  void _onDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.touch) return;
    _touches[e.pointer] = e.position;
    if (_touches.length == 2) {
      _startDistance = _distance();
      _startSize = widget.fontSize;
    } else {
      _startDistance = null; // Three fingers: not a pinch.
    }
  }

  void _onMove(PointerMoveEvent e) {
    if (!_touches.containsKey(e.pointer)) return;
    _touches[e.pointer] = e.position;
    final start = _startDistance;
    if (_touches.length != 2 || start == null || start < 1) return;
    final size =
        (_startSize * _distance() / start).clamp(8.0, 28.0).roundToDouble();
    if (size != widget.fontSize) widget.onChanged(size);
  }

  void _onEnd(PointerEvent e) {
    _touches.remove(e.pointer);
    if (_touches.length < 2) _startDistance = null;
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerUp: _onEnd,
        onPointerCancel: _onEnd,
        child: widget.child,
      );
}

/// The keyboard shortcut shown beside a menu item, so the menu teaches it.
class _ShortcutHint extends StatelessWidget {
  const _ShortcutHint(this.keys);

  final String keys;

  @override
  Widget build(BuildContext context) => Text(
        keys,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
      );
}
