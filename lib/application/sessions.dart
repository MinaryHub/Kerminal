import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../data/platform/session_keep_alive.dart';
import '../data/ssh/ssh_service.dart';
import '../data/ssh/tmux.dart';
import '../domain/entities/ssh_connection_request.dart';
import 'settings.dart';
import 'ssh_terminal_controller.dart';

/// A tab remembered across app restarts: which saved host, and the tmux
/// session it was attached to (so reopening it lands in the same shell).
class SavedTab {
  const SavedTab({required this.hostId, this.tmuxSession});

  final String hostId;
  final String? tmuxSession;

  Map<String, dynamic> toJson() => {
        'hostId': hostId,
        if (tmuxSession != null) 'tmux': tmuxSession,
      };

  static SavedTab? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['hostId'];
    if (id is! String || id.isEmpty) return null;
    final tmux = json['tmux'];
    return SavedTab(
      hostId: id,
      tmuxSession: tmux is String && isValidTmuxName(tmux) ? tmux : null,
    );
  }
}

/// One open terminal tab: its connection request and live controller.
class TerminalSession {
  TerminalSession({
    required this.id,
    required this.request,
    required this.controller,
    this.verifyHostKey,
    this.respondToPrompts,
  });

  final String id;
  final SshConnectionRequest request;
  final SshTerminalController controller;
  final HostKeyVerifier? verifyHostKey;

  /// Answers keyboard-interactive challenges (2FA codes). Kept per session so a
  /// reconnect can be re-authenticated the same way.
  final SshUserInfoResponder? respondToPrompts;
}

/// Owns the set of open terminal sessions (tabs) for the whole app.
class SessionsController extends Notifier<List<TerminalSession>> {
  final _uuid = const Uuid();

  // Live controllers, tracked in a plain field so the dispose lifecycle can
  // clean them up without reading `state`/`ref` (which Riverpod forbids there).
  final _live = <SshTerminalController>{};

  @override
  List<TerminalSession> build() {
    ref.onDispose(() {
      for (final c in _live) {
        c.dispose();
      }
      _live.clear();
      SessionKeepAlive.sync(0);
    });
    return const [];
  }

  /// Where the open tabs are remembered for [savedTabs].
  static const kOpenTabs = 'sessions.openTabs';

  /// The tabs that were open when the app last ran, oldest first. Only tabs
  /// of saved hosts are kept: a quick connect's password is never stored.
  List<SavedTab> savedTabs() {
    try {
      final raw = ref.read(sharedPreferencesProvider).getString(kOpenTabs);
      if (raw == null) return const [];
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      return [for (final e in list) ?SavedTab.tryFromJson(e)];
    } catch (_) {
      return const []; // Corrupt or unavailable: nothing to restore.
    }
  }

  @override
  set state(List<TerminalSession> value) {
    super.state = value;
    _saveTabs(value);
  }

  void _saveTabs(List<TerminalSession> sessions) {
    final tabs = [
      for (final s in sessions)
        if (s.request.hostId != null)
          SavedTab(
            hostId: s.request.hostId!,
            tmuxSession: s.request.tmuxSession,
          ).toJson(),
    ];
    try {
      ref
          .read(sharedPreferencesProvider)
          .setString(kOpenTabs, jsonEncode(tabs))
          .ignore();
    } catch (_) {
      // No preferences (tests): tabs are simply not remembered.
    }
  }

  /// Picks the tmux session for a new tab to [request]'s server: [preferred]
  /// when given and free (reopening a tab), otherwise the lowest free name,
  /// so the first tab is always `kerminal` and finds its shell again.
  String _assignTmux(SshConnectionRequest request, String? preferred) {
    String server(SshConnectionRequest r) =>
        '${r.username}@${r.host.toLowerCase()}:${r.port}';
    final key = server(request);
    final taken = {
      for (final s in state)
        if (s.request.tmuxSession != null && server(s.request) == key)
          s.request.tmuxSession!,
    };
    if (preferred != null &&
        isValidTmuxName(preferred) &&
        !taken.contains(preferred)) {
      return preferred;
    }
    for (var slot = 1;; slot++) {
      final name = tmuxSessionName(slot);
      if (!taken.contains(name)) return name;
    }
  }

  /// Opens a new session and starts connecting. Returns its id.
  ///
  /// A host that keeps its session alive gets its own tmux session; pass
  /// [tmuxSession] to reattach a particular one (restoring a tab).
  String open(
    SshConnectionRequest request, {
    HostKeyVerifier? verifyHostKey,
    SshUserInfoResponder? respondToPrompts,
    String? tmuxSession,
  }) {
    // Always reassigned: a duplicated tab carries its original's name and
    // must not attach to (and mirror) the same session.
    request = request.withTmuxSession(
      request.persistentSession ? _assignTmux(request, tmuxSession) : null,
    );
    final id = _uuid.v4();
    final controller = SshTerminalController();
    _live.add(controller);
    state = [
      ...state,
      TerminalSession(
        id: id,
        request: request,
        controller: controller,
        verifyHostKey: verifyHostKey,
        respondToPrompts: respondToPrompts,
      ),
    ];
    controller.connect(
      request,
      verifyHostKey: verifyHostKey,
      respondToPrompts: respondToPrompts,
    );
    // Hold the process open (Android) so this socket survives an app switch.
    SessionKeepAlive.sync(state.length);
    return id;
  }

  void close(String id) {
    final remaining = <TerminalSession>[];
    for (final s in state) {
      if (s.id == id) {
        _live.remove(s.controller);
        s.controller.dispose();
      } else {
        remaining.add(s);
      }
    }
    state = remaining;
    // Drops the keep-alive notification once the last tab is gone.
    SessionKeepAlive.sync(state.length);
  }

  /// Moves the tab at [from] to position [to] (drag-to-reorder).
  void reorder(int from, int to) {
    if (from == to || from < 0 || from >= state.length) return;
    final list = [...state];
    final item = list.removeAt(from);
    list.insert(to.clamp(0, list.length), item);
    state = list;
  }

  /// Redials the session with [id]. The controller (and therefore the terminal
  /// buffer) is reused, so the scrollback survives the reconnect.
  void reconnect(String id) {
    for (final s in state) {
      if (s.id == id) s.controller.reconnect();
    }
  }

  /// Called when the app returns to the foreground: probes every session and
  /// redials the ones whose socket died while the process was suspended.
  /// Sessions are checked concurrently; each one reports through its own
  /// controller, so there is nothing to await here.
  void resumeAll() {
    for (final s in state) {
      s.controller.ensureAlive();
    }
  }
}

final sessionsProvider =
    NotifierProvider<SessionsController, List<TerminalSession>>(
  SessionsController.new,
);

/// Signals [TerminalTabsPage] to focus a specific session tab after navigation
/// (e.g. tapping an already-open server from the home host list).
class ActiveSessionIdNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? id) => state = id;
}

final activeSessionIdProvider =
    NotifierProvider<ActiveSessionIdNotifier, String?>(
  ActiveSessionIdNotifier.new,
);
