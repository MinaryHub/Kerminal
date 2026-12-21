import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../application/known_hosts.dart';
import '../../application/sessions.dart';
import '../../application/settings.dart';
import '../../application/ssh_terminal_controller.dart';
import '../hosts/host_list_view.dart';
import 'host_key_prompt.dart';
import 'session_palette.dart';
import 'terminal_session_view.dart';
import 'user_info_prompt.dart';
import 'workspace_shortcuts.dart';

final bool _applePlatform = defaultTargetPlatform == TargetPlatform.macOS ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// Below this width the workspace switches to the phone layout: the host list
/// becomes a drawer (a 300px sidebar would swallow the screen) and the tabs get
/// their own full-width row under the app bar instead of the app bar title.
const double _kCompactWidth = 700;

/// On touch platforms an immediate [Draggable] swallows the horizontal pan that
/// scrolls the tab strip, which makes every tab past the first unreachable.
/// There, reordering starts from a long-press instead.
final bool _touchReorder = !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Terminal workspace: the host list as a collapsible left sidebar (a drawer on
/// phones), connection tabs at the top, and the active terminal filling the
/// rest. Sessions are kept alive in an [IndexedStack] so switching tabs
/// preserves scrollback.
class TerminalTabsPage extends ConsumerStatefulWidget {
  const TerminalTabsPage({super.key});

  @override
  ConsumerState<TerminalTabsPage> createState() => _TerminalTabsPageState();
}

class _TerminalTabsPageState extends ConsumerState<TerminalTabsPage> {
  final _scaffoldKey = GlobalKey<ScaffoldState>();

  /// Preserves the live terminal stack (and its controllers/scroll state) when
  /// the window crosses the compact/wide responsive breakpoint.
  final _stackKey = GlobalKey();

  /// Per-session keys on the tab widgets, used to scroll the active tab into
  /// view. Pruned in [build] as sessions close.
  final _tabKeys = <String, GlobalKey>{};

  int _index = 0;
  bool _sidebarVisible = true;

  /// Sidebar width while its border is being dragged; null otherwise (the
  /// saved width from settings is used). Held in a [ValueNotifier] so dragging
  /// never rebuilds the entire workspace or inactive terminals.
  final _draggingWidth = ValueNotifier<double?>(null);

  /// The host list's search box, focused by ⌘T / Ctrl+Shift+T.
  final _searchFocus = FocusNode(debugLabel: 'host search');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _consumePendingActiveSession(ref.read(activeSessionIdProvider));
    });
  }

  @override
  void dispose() {
    _draggingWidth.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _consumePendingActiveSession(String? id) {
    if (id == null) return;
    final sessions = ref.read(sessionsProvider);
    final idx = sessions.indexWhere((s) => s.id == id);
    ref.read(activeSessionIdProvider.notifier).set(null);
    if (idx >= 0) _select(idx);
  }

  GlobalKey _tabKey(String id) => _tabKeys.putIfAbsent(id, () => GlobalKey());

  void _select(int i) {
    setState(() => _index = i);
    _revealActiveTab();
  }

  /// Scrolls the strip so the active tab is on screen — on a phone only one or
  /// two tabs fit, so a selection change would otherwise happen off-screen.
  void _revealActiveTab() {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final sessions = ref.read(sessionsProvider);
      if (sessions.isEmpty) return;
      final id = sessions[_index.clamp(0, sessions.length - 1)].id;
      final tabContext = _tabKeys[id]?.currentContext;
      if (tabContext == null) return;
      Scrollable.ensureVisible(
        tabContext,
        alignment: 0.5,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(activeSessionIdProvider, (_, next) {
      if (next != null) {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (mounted) _consumePendingActiveSession(next);
        });
      }
    });

    final sessions = ref.watch(sessionsProvider);

    if (sessions.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('Terminal')),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.terminal, size: 48),
              const SizedBox(height: 12),
              const Text('No open connections'),
              const SizedBox(height: 20),
              // Name the destination rather than the direction — "Back" says
              // where you came from, not what you get.
              FilledButton.icon(
                onPressed: () => context.goNamed('hosts'),
                icon: const Icon(Icons.dns_outlined),
                label: const Text('Choose a server'),
              ),
            ],
          ),
        ),
      );
    }

    _tabKeys.removeWhere(
      (id, _) => !sessions.any((s) => s.id == id),
    );

    final index = _index.clamp(0, sessions.length - 1);
    final compact = MediaQuery.sizeOf(context).width < _kCompactWidth;

    // Catches the tab shortcuts while focus is outside a terminal (sidebar,
    // tab strip). Inside one, the terminal forwards them via onWorkspaceKey
    // before it can turn them into input.
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onWorkspaceKey,
      child: compact
          ? _compactLayout(sessions, index)
          : _wideLayout(sessions, index),
    );
  }

  // ---------------------------------------------------------------- layouts

  /// Phone layout: host list in a drawer, single compact app bar carrying the
  /// tab strip and primary actions to maximize vertical terminal space.
  Widget _compactLayout(List<TerminalSession> sessions, int index) {
    return Scaffold(
      key: _scaffoldKey,
      drawer: Drawer(
        child: SafeArea(
          child: HostListView(
            navigateAfterConnect: false,
            searchFocusNode: _searchFocus,
            onConnected: () {
              _scaffoldKey.currentState?.closeDrawer();
              _select(ref.read(sessionsProvider).length - 1);
            },
            onSelectSession: (i) {
              _scaffoldKey.currentState?.closeDrawer();
              _select(i);
            },
          ),
        ),
      ),
      appBar: AppBar(
        toolbarHeight: 48,
        titleSpacing: 0,
        title: SizedBox(
          height: 44,
          child: Align(
            alignment: Alignment.centerLeft,
            child: _tabStrip(sessions, index, compact: true),
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Add server',
            icon: const Icon(Icons.add, size: 20),
            visualDensity: VisualDensity.compact,
            onPressed: () => context.pushNamed('newHost'),
          ),
          IconButton(
            tooltip: 'Sessions (${index + 1}/${sessions.length})',
            icon: Badge(
              label: Text('${sessions.length}'),
              isLabelVisible: sessions.length > 1,
              child: const Icon(Icons.tab_outlined, size: 20),
            ),
            visualDensity: VisualDensity.compact,
            onPressed: () => _showSessionPicker(index),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined, size: 20),
            visualDensity: VisualDensity.compact,
            onPressed: () => context.pushNamed('settings'),
          ),
        ],
      ),
      // A quick sideways swipe across the terminal switches tabs.
      body: _SwipeToSwitch(
        onNext: () => _cycle(1),
        onPrevious: () => _cycle(-1),
        child: _terminalStack(sessions, index, compact: true),
      ),
    );
  }

  /// Desktop/tablet layout: inline sidebar, tabs in the app bar title.
  Widget _wideLayout(List<TerminalSession> sessions, int index) {
    final stack = _terminalStack(sessions, index, compact: false);
    final sidebar = HostListView(
      navigateAfterConnect: false,
      searchFocusNode: _searchFocus,
      onConnected: () => _select(ref.read(sessionsProvider).length - 1),
      onSelectSession: _select,
    );
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          tooltip: _sidebarVisible ? 'Hide host list' : 'Show host list',
          icon: Icon(_sidebarVisible ? Icons.menu_open : Icons.menu),
          onPressed: () => setState(() => _sidebarVisible = !_sidebarVisible),
        ),
        titleSpacing: 0,
        // Connection tabs, laid out from the left (scroll right on overflow).
        title: SizedBox(
          height: 46,
          child: Align(
            alignment: Alignment.centerLeft,
            child: _tabStrip(sessions, index, compact: false),
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Add host',
            icon: const Icon(Icons.add),
            onPressed: () => context.pushNamed('newHost'),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => context.pushNamed('settings'),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          // Never let the list take more than half the window: the terminal is
          // what the screen is for.
          final maxWidth = (constraints.maxWidth / 2).clamp(
            AppSettings.minSidebarWidth,
            AppSettings.maxSidebarWidth,
          );
          final saved =
              ref.watch(settingsProvider.select((s) => s.sidebarWidth));
          return ValueListenableBuilder<double?>(
            valueListenable: _draggingWidth,
            child: stack,
            builder: (context, dragging, terminalChild) {
              final width = (dragging ?? saved)
                  .clamp(AppSettings.minSidebarWidth, maxWidth);
              return Row(
                children: [
                  if (_sidebarVisible) ...[
                    SizedBox(width: width, child: sidebar),
                    _SidebarResizeHandle(
                      onDrag: (dx) {
                        _draggingWidth.value =
                            ((_draggingWidth.value ?? width) + dx)
                                .clamp(AppSettings.minSidebarWidth, maxWidth);
                      },
                      onDragEnd: () {
                        final w = _draggingWidth.value;
                        if (w != null) {
                          ref
                              .read(settingsProvider.notifier)
                              .setSidebarWidth(w);
                        }
                        _draggingWidth.value = null;
                      },
                      onReset: () => ref
                          .read(settingsProvider.notifier)
                          .setSidebarWidth(AppSettings.defaultSidebarWidth),
                    ),
                  ],
                  Expanded(child: terminalChild!),
                ],
              );
            },
          );
        },
      ),
    );
  }

  Widget _terminalStack(
    List<TerminalSession> sessions,
    int index, {
    required bool compact,
  }) {
    return IndexedStack(
      key: _stackKey,
      index: index,
      children: [
        for (var i = 0; i < sessions.length; i++)
          TerminalSessionView(
            key: ValueKey(sessions[i].id),
            session: sessions[i],
            accent: sessionAccentFor(sessions[i].request, i),
            active: i == index,
            compact: compact,
            onWorkspaceKey: _onWorkspaceKey,
          ),
      ],
    );
  }

  /// Moves [step] tabs along, wrapping around (swipe, Ctrl+Tab, ⌘⇧]).
  void _cycle(int step) {
    final n = ref.read(sessionsProvider).length;
    if (n < 2) return;
    _select((_index.clamp(0, n - 1) + step) % n);
  }

  // ------------------------------------------------------------------- tabs

  Widget _tabStrip(
    List<TerminalSession> sessions,
    int index, {
    required bool compact,
  }) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      // Swipeable even when the tabs don't overflow, so the gesture is never
      // "dead" on touch.
      physics: const AlwaysScrollableScrollPhysics(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < sessions.length; i++)
            _reorderableTab(i, sessions, index, compact),
        ],
      ),
    );
  }

  /// A connection tab that can be dragged left/right to reorder (long-press
  /// first on touch). Dropping it onto another tab moves it to that position.
  Widget _reorderableTab(
    int i,
    List<TerminalSession> sessions,
    int index,
    bool compact,
  ) {
    final session = sessions[i];
    final tab = _Tab(
      session: session,
      accent: sessionAccentFor(session.request, i),
      selected: i == index,
      compact: compact,
      hasOthers: sessions.length > 1,
      onTap: () => _select(i),
      onClose: () => _close(session.id, sessions.length),
      onCloseOthers: () => _closeOthers(session.id),
      onDuplicate: () => _duplicate(session),
      onReconnect: () =>
          ref.read(sessionsProvider.notifier).reconnect(session.id),
    );

    final feedback = Material(
      color: Colors.transparent,
      child: Opacity(opacity: 0.9, child: tab),
    );
    final ghost = Opacity(opacity: 0.3, child: tab);

    return DragTarget<int>(
      // The key rides on the DragTarget (mounted exactly once) so the strip can
      // scroll this tab into view; `tab` itself is reused for the drag feedback.
      key: _tabKey(session.id),
      onWillAcceptWithDetails: (details) => details.data != i,
      onAcceptWithDetails: (details) => _reorder(details.data, i),
      builder: (context, candidate, rejected) {
        // Highlight the left edge while another tab hovers as a drop hint.
        final child = AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                width: 3,
                color: candidate.isNotEmpty
                    ? Theme.of(context).colorScheme.primary
                    : Colors.transparent,
              ),
            ),
          ),
          child: tab,
        );
        return _touchReorder
            ? LongPressDraggable<int>(
                data: i,
                axis: Axis.horizontal,
                feedback: feedback,
                childWhenDragging: ghost,
                child: child,
              )
            : Draggable<int>(
                data: i,
                axis: Axis.horizontal,
                feedback: feedback,
                childWhenDragging: ghost,
                child: child,
              );
      },
    );
  }

  /// Full session list as a bottom sheet — the phone-friendly tab switcher.
  Future<void> _showSessionPicker(int index) async {
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final sessions = ref.read(sessionsProvider);
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (var i = 0; i < sessions.length; i++)
                _SessionTile(
                  session: sessions[i],
                  accent: sessionAccentFor(sessions[i].request, i),
                  selected: i == index,
                  onTap: () => Navigator.pop(sheetContext, i),
                  onClose: () {
                    Navigator.pop(sheetContext);
                    _close(sessions[i].id, sessions.length);
                  },
                ),
            ],
          ),
        );
      },
    );
    if (picked != null && mounted) _select(picked);
  }

  // ----------------------------------------------------------------- actions

  /// Tab shortcuts: new connection, close, next/previous, jump to 1…9.
  KeyEventResult _onWorkspaceKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    final command = resolveWorkspaceShortcut(
      event.logicalKey,
      apple: _applePlatform,
      meta: keyboard.isMetaPressed,
      control: keyboard.isControlPressed,
      shift: keyboard.isShiftPressed,
      alt: keyboard.isAltPressed,
    );
    if (command == null) return KeyEventResult.ignored;
    final sessions = ref.read(sessionsProvider);
    if (sessions.isEmpty) return KeyEventResult.ignored;

    // Only cycling repeats while held: a held ⌘W must not close tab after tab.
    if (event is KeyRepeatEvent && command is! CycleTab) {
      return KeyEventResult.handled;
    }
    final index = _index.clamp(0, sessions.length - 1);
    switch (command) {
      case NewConnection():
        _focusHostSearch();
      case CloseTab():
        _close(sessions[index].id, sessions.length);
      case CycleTab(:final step):
        _cycle(step);
      case DuplicateTab():
        _duplicate(sessions[index]);
      case SelectTab(index: final target):
        final i = target ?? sessions.length - 1;
        if (i < sessions.length) _select(i);
    }
    return KeyEventResult.handled;
  }

  /// Brings up the host list (sidebar or drawer) with the cursor in its search
  /// box: type a few letters, Enter, and the server opens in a new tab.
  void _focusHostSearch() {
    final compact = MediaQuery.sizeOf(context).width < _kCompactWidth;
    if (compact) {
      _scaffoldKey.currentState?.openDrawer();
    } else if (!_sidebarVisible) {
      setState(() => _sidebarVisible = true);
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  /// Reorders tabs while keeping the currently selected session selected.
  void _reorder(int from, int to) {
    final sessions = ref.read(sessionsProvider);
    if (from < 0 || from >= sessions.length) return;
    final selectedId = sessions[_index.clamp(0, sessions.length - 1)].id;
    ref.read(sessionsProvider.notifier).reorder(from, to);
    final now = ref.read(sessionsProvider);
    final newIdx = now.indexWhere((s) => s.id == selectedId);
    setState(() => _index = newIdx < 0 ? 0 : newIdx);
  }

  /// Opens another session to the same host as [s] (right-click "duplicate").
  void _duplicate(TerminalSession s) {
    final verifier = buildHostKeyVerifier(ref.read(knownHostsProvider));
    ref.read(sessionsProvider.notifier).open(
          s.request,
          verifyHostKey: verifier,
          respondToPrompts: s.respondToPrompts ?? buildUserInfoResponder(),
        );
    _select(ref.read(sessionsProvider).length - 1);
  }

  /// Closes a tab. A live connection asks first: the close button sits next to
  /// the tab you tap to switch, and one slip used to drop a running session.
  Future<void> _close(String id, int count) async {
    final session = ref
        .read(sessionsProvider)
        .where((s) => s.id == id)
        .firstOrNull;
    if (session != null && session.controller.isConnected) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Close ${session.request.displayName}?'),
          content: Text(
            session.request.tmuxSession == null
                ? 'This ends the connection.'
                : 'The shell keeps running in tmux on the server '
                    '(session "${session.request.tmuxSession}"). Connecting '
                    'again picks it up; type exit in it to end it for good.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              // Focused, so ⌘W then Enter closes; Esc still cancels.
              autofocus: true,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Close'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      count = ref.read(sessionsProvider).length;
    }
    ref.read(sessionsProvider.notifier).close(id);
    if (count <= 1) {
      context.goNamed('hosts');
    } else {
      _select(_index.clamp(0, count - 2));
    }
  }

  Future<void> _closeOthers(String keepId) async {
    final others = ref
        .read(sessionsProvider)
        .where((s) => s.id != keepId)
        .toList();
    if (others.isEmpty) return;
    final connectedOthers =
        others.where((s) => s.controller.isConnected).length;
    if (connectedOthers > 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Close ${others.length} other tab(s)?'),
          content: Text(
            '$connectedOthers active connection${connectedOthers == 1 ? '' : 's'} '
            'will be closed (tmux sessions keep running on their servers).',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Close others'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final notifier = ref.read(sessionsProvider.notifier);
    for (final s in others) {
      notifier.close(s.id);
    }
    _select(0);
  }
}

class _Tab extends StatelessWidget {
  const _Tab({
    required this.session,
    required this.accent,
    required this.selected,
    required this.onTap,
    required this.onClose,
    required this.onCloseOthers,
    required this.onDuplicate,
    required this.onReconnect,
    this.hasOthers = false,
    this.compact = false,
  });

  final TerminalSession session;
  final Color accent;
  final bool selected;
  final bool compact;
  final bool hasOthers;
  final VoidCallback onTap;
  final VoidCallback onClose;
  final VoidCallback onCloseOthers;
  final VoidCallback onDuplicate;
  final VoidCallback onReconnect;

  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        const PopupMenuItem(
          value: 'reconnect',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.refresh),
            title: Text('Reconnect'),
          ),
        ),
        const PopupMenuItem(
          value: 'duplicate',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.copy_all_outlined),
            title: Text('Duplicate'),
          ),
        ),
        if (hasOthers)
          const PopupMenuItem(
            value: 'close_others',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.tab_unselected),
              title: Text('Close other tabs'),
            ),
          ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'close',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.close),
            title: Text('Close'),
          ),
        ),
      ],
    );
    switch (choice) {
      case 'reconnect':
        onReconnect();
      case 'duplicate':
        onDuplicate();
      case 'close_others':
        onCloseOthers();
      case 'close':
        onClose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: compact ? 4 : 6, horizontal: 4),
      child: Material(
        // Selected tab is strongly tinted with its accent so the active target
        // is obvious; the same accent marks the terminal header/border.
        color: selected
            ? accent.withValues(alpha: 0.30)
            : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        // Right-click opens a context menu (Duplicate / Close).
        child: GestureDetector(
          onSecondaryTapUp: (details) =>
              _showContextMenu(context, details.globalPosition),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.only(left: 8, right: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 4,
                    height: 18,
                    margin: const EdgeInsets.only(right: 8),
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  AnimatedBuilder(
                    animation: session.controller,
                    builder: (context, _) =>
                        _StatusDot(status: session.controller.status),
                  ),
                  const SizedBox(width: 6),
                  if (session.request.production) ...[
                    const ProductionBadge(),
                    const SizedBox(width: 6),
                  ],
                  // Long host labels must not push the neighbouring tabs off
                  // the strip on a phone.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: compact ? 120 : 220),
                    child: Text(
                      session.request.displayName,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: TextStyle(
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.normal,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 16),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    visualDensity: VisualDensity.compact,
                    tooltip: 'Close',
                    onPressed: onClose,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One row of the bottom-sheet session picker.
class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.session,
    required this.accent,
    required this.selected,
    required this.onTap,
    required this.onClose,
  });

  final TerminalSession session;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final request = session.request;
    final target = request.username.isEmpty
        ? '${request.host}:${request.port}'
        : '${request.username}@${request.host}:${request.port}';
    return ListTile(
      selected: selected,
      leading: Container(
        width: 6,
        height: 32,
        decoration: BoxDecoration(
          color: accent,
          borderRadius: BorderRadius.circular(3),
        ),
      ),
      title: Row(
        children: [
          AnimatedBuilder(
            animation: session.controller,
            builder: (context, _) =>
                _StatusDot(status: session.controller.status),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(request.displayName, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      subtitle: Text(target, overflow: TextOverflow.ellipsis),
      trailing: IconButton(
        tooltip: 'Close',
        icon: const Icon(Icons.close),
        onPressed: onClose,
      ),
      onTap: onTap,
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.status});

  final SshConnectionStatus status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      SshConnectionStatus.connected => Colors.green,
      SshConnectionStatus.connecting => Colors.orange,
      SshConnectionStatus.failed => Colors.red,
      _ => Colors.grey,
    };
    // A dropped connection shows a broken-link icon, not just a grey dot:
    // colour alone is easy to miss on a small tab.
    if (status == SshConnectionStatus.failed ||
        status == SshConnectionStatus.closed) {
      return Icon(
        Icons.link_off,
        size: 14,
        color: color,
        semanticLabel: 'Disconnected',
      );
    }
    return Container(
      width: 9,
      height: 9,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

/// Switches tabs on a quick horizontal swipe with one finger.
///
/// Watches raw pointers instead of joining the gesture arena, so the
/// terminal's own scrolling, long-press selection and pinch keep working: a
/// swipe must be short, fast and mostly sideways to count.
class _SwipeToSwitch extends StatefulWidget {
  const _SwipeToSwitch({
    required this.onNext,
    required this.onPrevious,
    required this.child,
  });

  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final Widget child;

  @override
  State<_SwipeToSwitch> createState() => _SwipeToSwitchState();
}

class _SwipeToSwitchState extends State<_SwipeToSwitch> {
  static const _minDistance = 90.0;
  static const _maxDrift = 40.0;
  static const _maxDuration = Duration(milliseconds: 350);

  int? _pointer;
  Offset? _start;
  DateTime? _startedAt;
  int _down = 0;

  void _onDown(PointerDownEvent e) {
    _down++;
    if (_down == 1 && e.kind == PointerDeviceKind.touch) {
      _pointer = e.pointer;
      _start = e.position;
      _startedAt = DateTime.now();
    } else {
      _pointer = null; // A second finger: a pinch, not a swipe.
    }
  }

  void _onUp(PointerUpEvent e) {
    _down = (_down - 1).clamp(0, 1 << 20);
    if (e.pointer != _pointer) return;
    final start = _start!;
    final elapsed = DateTime.now().difference(_startedAt!);
    _pointer = null;
    final d = e.position - start;
    if (elapsed > _maxDuration) return;
    if (d.dx.abs() < _minDistance || d.dy.abs() > _maxDrift) return;
    // Content follows the finger: swiping left brings in the next tab.
    d.dx < 0 ? widget.onNext() : widget.onPrevious();
  }

  void _onCancel(PointerCancelEvent e) {
    _down = (_down - 1).clamp(0, 1 << 20);
    if (e.pointer == _pointer) _pointer = null;
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: _onDown,
        onPointerUp: _onUp,
        onPointerCancel: _onCancel,
        child: widget.child,
      );
}

/// The border between the host list and the terminal. Drag it to resize the
/// list; double-click (or double-tap) it to go back to the default width.
class _SidebarResizeHandle extends StatefulWidget {
  const _SidebarResizeHandle({
    required this.onDrag,
    required this.onDragEnd,
    required this.onReset,
  });

  final ValueChanged<double> onDrag;
  final VoidCallback onDragEnd;
  final VoidCallback onReset;

  @override
  State<_SidebarResizeHandle> createState() => _SidebarResizeHandleState();
}

class _SidebarResizeHandleState extends State<_SidebarResizeHandle> {
  bool _hover = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active = _hover || _dragging;
    return Tooltip(
      message: 'Drag to resize · double-click to reset',
      waitDuration: const Duration(milliseconds: 800),
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (_) => setState(() => _dragging = true),
          onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
          onHorizontalDragEnd: (_) {
            setState(() => _dragging = false);
            widget.onDragEnd();
          },
          onHorizontalDragCancel: () {
            setState(() => _dragging = false);
            widget.onDragEnd();
          },
          onDoubleTap: widget.onReset,
          // A wide, invisible grab area around a 1px line, so the border is
          // easy to catch without taking space from either side.
          child: SizedBox(
            width: 9,
            child: Center(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                width: active ? 3 : 1,
                color: active ? scheme.primary : Theme.of(context).dividerColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
