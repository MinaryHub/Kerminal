import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../core/osc52.dart';
import '../data/ssh/port_forwarder.dart';
import '../data/ssh/sftp_service.dart';
import '../data/ssh/ssh_service.dart';
import '../domain/entities/port_forward.dart';
import '../domain/entities/ssh_connection_request.dart';

enum SshConnectionStatus { idle, connecting, connected, failed, closed }

enum ForwardStatus {
  /// Enabled, waiting for the connection to come up.
  waiting,

  /// Listening on the local port.
  listening,

  /// Could not open the local port; see [ForwardState.error].
  failed,

  /// Switched off for this session.
  off,
}

/// One port forward of a session and how it is doing.
class ForwardState {
  ForwardState._(this.rule);

  final PortForward rule;

  bool _enabled = true;
  bool get enabled => _enabled;

  ForwardStatus _status = ForwardStatus.waiting;
  ForwardStatus get status => _status;

  /// Why the port could not be opened, or what went wrong with the last
  /// connection through it.
  String? _error;
  String? get error => _error;

  int _connections = 0;
  int get connections => _connections;

  LocalForwardListener? _listener;

  /// A bind is in flight; a second start must not race it for the port.
  bool _starting = false;
}

class _Signal extends ChangeNotifier {
  void ping() => notifyListeners();
}

/// Owns a single terminal + SSH session and exposes its lifecycle to the UI.
///
/// Presentation-scoped: created and disposed by the terminal screen rather
/// than a global provider, since a session's lifetime matches its screen.
///
/// The connection request is remembered after the first [connect], so the
/// controller can redial itself ([reconnect], [ensureAlive]) while reusing the
/// same [terminal] — a reconnect therefore keeps the scrollback.
class SshTerminalController extends ChangeNotifier {
  SshTerminalController() {
    terminal.onPrivateOSC = _onPrivateOsc;
    terminal.onOutput = _handleTerminalOutput;
    terminal.onResize = _handleTerminalResize;
  }

  final Terminal terminal = Terminal(maxLines: 10000);

  /// Whether pressing Enter in the disconnected terminal should trigger a
  /// reconnect. Routed through [_handleTerminalOutput] so [terminal.onOutput]
  /// is never overwritten across reconnects (keeping toolbar modifiers intact).
  bool _reconnectOnEnter = false;

  void _handleTerminalOutput(String data) {
    if (_disposed) return;
    final session = _session;
    if (session != null && isConnected) {
      session.writeInput(data);
      return;
    }
    if (_reconnectOnEnter && (data.contains('\r') || data.contains('\n'))) {
      _reconnectOnEnter = false;
      reconnect();
    }
  }

  Timer? _resizeDebounce;
  (int, int, int, int)? _pendingResize;
  (int, int, int, int)? _lastSentResize;

  void _handleTerminalResize(int w, int h, int pw, int ph) {
    if (_disposed || w <= 0 || h <= 0) return;
    final session = _session;
    if (session == null || !isConnected) return;
    final next = (w, h, pw, ph);
    if (next == _lastSentResize) return;
    _pendingResize = next;
    _resizeDebounce?.cancel();
    _resizeDebounce = Timer(const Duration(milliseconds: 80), () {
      _resizeDebounce = null;
      if (_disposed) return;
      final pending = _pendingResize;
      final live = _session;
      if (pending == null || live == null || !isConnected) return;
      _pendingResize = null;
      _lastSentResize = pending;
      live.resize(pending.$1, pending.$2, pending.$3, pending.$4);
    });
  }

  /// Extracts the entire scrollback and visible terminal text as plain lines
  /// (joining soft-wrapped rows), suitable for saving session output to a file.
  String exportScrollback() {
    final lines = terminal.buffer.lines;
    final out = StringBuffer();
    var lastNonEmpty = -1;
    for (var i = lines.length - 1; i >= 0; i--) {
      if (lines[i].getTrimmedLength(lines[i].length) > 0 ||
          lines[i].isWrapped) {
        lastNonEmpty = i;
        break;
      }
    }
    if (lastNonEmpty < 0) return '';
    for (var row = 0; row <= lastNonEmpty; row++) {
      final line = lines[row];
      final hasWrappedNext =
          row + 1 <= lastNonEmpty && lines[row + 1].isWrapped;
      final endCol =
          hasWrappedNext ? line.length : line.getTrimmedLength(line.length);
      for (var x = 0; x < endCol && x < line.length; x++) {
        final code = line.getCodePoint(x);
        final width = line.getWidth(x);
        out.write(code == 0 ? ' ' : String.fromCharCode(code));
        if (width == 2) x++;
      }
      if (!hasWrappedNext) out.writeln();
    }
    return out.toString();
  }

  // ---- Port forwards ------------------------------------------------------

  List<ForwardState> _forwards = [];
  bool _forwardsLoaded = false;
  final _forwardsSignal = _Signal();

  /// This session's port forwards, in order.
  List<ForwardState> get forwards => List.unmodifiable(_forwards);

  /// Fires when a forward starts, stops, fails or carries a connection. Kept
  /// apart from the controller's own notifications, which move keyboard
  /// focus to the terminal.
  Listenable get forwardsListenable => _forwardsSignal;

  /// Forwards as rules, e.g. to save them back to the host.
  List<PortForward> get forwardRules => [for (final f in _forwards) f.rule];

  /// Adds a forward to this session and opens it if connected. Returns an
  /// error message instead when the local port is already taken by another
  /// forward of this session.
  String? addForward(PortForward rule) {
    if (_forwards.any((f) => f.rule.localPort == rule.localPort)) {
      return 'Local port ${rule.localPort} is already forwarded here.';
    }
    final state = ForwardState._(rule);
    _forwards = [..._forwards, state];
    _forwardsSignal.ping();
    _startForward(state);
    return null;
  }

  void removeForward(ForwardState state) {
    _closeForward(state);
    _forwards = [..._forwards]..remove(state);
    _forwardsSignal.ping();
  }

  /// Switches a forward on or off for this session.
  void setForwardEnabled(ForwardState state, bool enabled) {
    if (state._enabled == enabled) return;
    state._enabled = enabled;
    if (enabled) {
      state._status = ForwardStatus.waiting;
      _startForward(state);
    } else {
      _closeForward(state);
      state._status = ForwardStatus.off;
    }
    _forwardsSignal.ping();
  }

  void _startForwards() {
    for (final f in _forwards) {
      _startForward(f);
    }
  }

  Future<void> _startForward(ForwardState f) async {
    final session = _session;
    if (session == null ||
        !isConnected ||
        !f._enabled ||
        f._listener != null ||
        f._starting ||
        !portForwardingSupported) {
      return;
    }
    final generation = _generation;
    f._starting = true;
    f._status = ForwardStatus.waiting;
    try {
      late final LocalForwardListener listener;
      listener = await listenLocalForward(
        f.rule,
        session.openTunnel,
        onChange: () {
          f._connections = listener.connections;
          _forwardsSignal.ping();
        },
        onConnectionError: (e) {
          f._error = 'Last connection failed: ${_describe(e)}';
          _forwardsSignal.ping();
        },
      );
      // The link dropped, the forward was switched off or removed meanwhile.
      if (_disposed ||
          generation != _generation ||
          !f._enabled ||
          !_forwards.contains(f) ||
          f._listener != null) {
        await listener.close();
        return;
      }
      f._listener = listener;
      f._status = ForwardStatus.listening;
      f._error = null;
    } on PortForwardException catch (e) {
      if (_disposed || generation != _generation) return;
      f._status = ForwardStatus.failed;
      f._error = e.message;
    } finally {
      f._starting = false;
    }
    if (!_disposed) _forwardsSignal.ping();
  }

  void _closeForward(ForwardState f) {
    f._listener?.close().ignore();
    f._listener = null;
    f._connections = 0;
  }

  /// Closes every listener (the link is gone); enabled forwards wait to be
  /// reopened by the next connection.
  void _stopForwards() {
    for (final f in _forwards) {
      _closeForward(f);
      f._status = f._enabled ? ForwardStatus.waiting : ForwardStatus.off;
      if (f._status == ForwardStatus.waiting) f._error = null;
    }
    if (!_disposed) _forwardsSignal.ping();
  }

  /// Told when the server put text on the clipboard (OSC 52), so the screen
  /// can say so: a clipboard that changes on its own is otherwise a mystery.
  ValueChanged<String>? onRemoteCopy;

  /// Copy from tmux, vim and friends on the server lands in the local
  /// clipboard. Only writes are honoured; a request to read the clipboard is
  /// ignored, as the server has no business seeing it.
  void _onPrivateOsc(String code, List<String> args) {
    if (code != '52' || _disposed) return;
    final text = decodeOsc52(args);
    if (text == null) return;
    Clipboard.setData(ClipboardData(text: text)).then(
      (_) {
        if (!_disposed) onRemoteCopy?.call(text);
      },
      onError: (Object _) {
        // No clipboard on this platform (or no permission): nothing to tell.
      },
    );
  }

  SshConnectionStatus _status = SshConnectionStatus.idle;
  SshConnectionStatus get status => _status;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  SshSession? _session;
  bool _disposed = false;

  SshConnectionRequest? _request;
  HostKeyVerifier? _verifyHostKey;
  SshUserInfoResponder? _respondToPrompts;

  /// Bumped for every dial. Callbacks (notably `done`) captured by a superseded
  /// link compare against it so a stale teardown can't clobber the live one.
  int _generation = 0;
  Future<void>? _inFlight;

  /// Whether this session ever reached [SshConnectionStatus.connected].
  /// Only such sessions are redialled automatically: a link that never came up
  /// usually failed on credentials or DNS, which retrying won't fix.
  bool _everConnected = false;

  bool _probing = false;

  /// The remote shell exited (`exit`, logout). The user ended the session on
  /// purpose, so it is not redialled automatically on resume.
  bool _shellExited = false;

  /// Waits between automatic redial attempts after a link drops. Once they
  /// run out (about a minute and a half in all) the session stays closed and
  /// waits for the user.
  static const retryDelays = [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 30),
  ];

  /// The dial in flight was started by an automatic retry, so a transient
  /// failure schedules the next attempt instead of stopping.
  bool _autoRetrying = false;

  /// Automatic attempts made since the link was last up.
  int _retryAttempt = 0;
  Timer? _retryTimer;

  bool get isConnected => _status == SshConnectionStatus.connected;

  /// An automatic reconnect is scheduled and waiting for its delay.
  bool get retryPending => _retryTimer != null;

  /// Which automatic attempt is scheduled next (1-based), for the banner.
  int get retryAttempt => _retryAttempt;

  /// Opens file transfer on the live connection, or null when not connected.
  Future<SftpService?> openFiles() async {
    final session = _session;
    if (session == null || !isConnected) return null;
    return session.openSftp();
  }

  /// Opens the connection described by [request] and streams it into
  /// [terminal].
  Future<void> connect(
    SshConnectionRequest request, {
    HostKeyVerifier? verifyHostKey,
    SshUserInfoResponder? respondToPrompts,
  }) {
    _request = request;
    _verifyHostKey = verifyHostKey;
    _respondToPrompts = respondToPrompts;
    if (!_forwardsLoaded) {
      _forwardsLoaded = true;
      _forwards = [for (final r in request.forwards) ForwardState._(r)];
    }
    if (_status == SshConnectionStatus.connecting || isConnected) {
      return _inFlight ?? Future<void>.value();
    }
    return _dial();
  }

  /// Drops the current link (if any) and dials the same host again, reusing
  /// this controller's [terminal] so the scrollback survives.
  ///
  /// A user-initiated redial: any scheduled automatic retry is cancelled, and
  /// if this attempt fails it stays failed rather than retrying on its own.
  Future<void> reconnect() => _redial(auto: false);

  /// Stops the scheduled automatic reconnect; the session stays closed until
  /// the user reconnects by hand.
  void cancelAutoReconnect() {
    if (_retryTimer == null) return;
    _cancelRetry();
    _retryAttempt = 0;
    _autoRetrying = false;
    terminal.write('[Automatic reconnect stopped]\r\n');
    if (!_disposed) notifyListeners();
  }

  Future<void> _redial({required bool auto}) {
    if (_disposed || _request == null) return Future<void>.value();
    _cancelRetry();
    if (!auto) _retryAttempt = 0;
    if (_status == SshConnectionStatus.connecting) {
      return _inFlight ?? Future<void>.value();
    }
    _autoRetrying = auto;
    _teardown();
    return _dial();
  }

  /// Schedules the next automatic redial. Returns false once the attempts are
  /// used up, leaving the session for the user to reconnect.
  bool _scheduleRetry() {
    if (_disposed) return false;
    if (_retryAttempt >= retryDelays.length) {
      // Start over from a full set of attempts the next time (a resume, say).
      _retryAttempt = 0;
      _autoRetrying = false;
      terminal.write('[Could not reconnect]\r\n');
      return false;
    }
    final delay = retryDelays[_retryAttempt++];
    terminal.write('[Reconnecting in ${delay.inSeconds}s…]\r\n');
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      _redial(auto: true);
    });
    return true;
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// Re-establishes the session if it died while the app was in the background.
  ///
  /// Mobile OSes suspend the process on an app switch; iOS in particular tears
  /// the TCP socket down, so a tab that looked connected comes back dead. This
  /// probes the link on resume and silently redials when it is gone, instead of
  /// leaving the user with a dead terminal and a Reconnect button.
  Future<void> ensureAlive() async {
    if (_disposed || _request == null || _probing) return;
    if (_status == SshConnectionStatus.connecting) return;
    if (_status == SshConnectionStatus.idle) return;
    if (_shellExited && !isConnected) return;

    _probing = true;
    try {
      final session = _session;
      if (isConnected && session != null) {
        if (await session.isAlive()) return;
        if (_disposed || !isConnected) return;
        terminal.write('\r\n[Link dropped while in background]');
      } else if (!_everConnected) {
        // Never came up — leave the failure on screen for the user to act on.
        return;
      }
      terminal.write('\r\n[Reconnecting…]\r\n');
      // Automatic: right after a resume the network is often not back yet, so
      // a failure here should retry rather than leave the tab dead.
      await _redial(auto: true);
    } finally {
      _probing = false;
    }
  }

  Future<void> _dial() {
    if (_disposed || _request == null) return Future<void>.value();
    final future = _doDial();
    _inFlight = future;
    return future;
  }

  Future<void> _doDial() async {
    final request = _request!;
    final generation = ++_generation;

    _errorMessage = null;
    _shellExited = false;
    _reconnectOnEnter = false;
    _setStatus(SshConnectionStatus.connecting);
    terminal.write('Connecting to ${request.host}:${request.port} ...\r\n');

    try {
      final session = await SshSession.connect(
        terminal: terminal,
        request: request,
        verifyHostKey: _verifyHostKey,
        respondToPrompts: _respondToPrompts,
        bindTerminalInput: false,
      );
      if (_disposed || generation != _generation) {
        session.close();
        return;
      }
      _session = session;
      _everConnected = true;
      _autoRetrying = false;
      _retryAttempt = 0;
      _setStatus(SshConnectionStatus.connected);
      _startForwards();

      // React to remote-initiated teardown.
      session.done.whenComplete(() {
        if (_disposed || generation != _generation) return;
        _session = null;
        _stopForwards();
        final code = session.exitCode;
        _shellExited = code != null;
        terminal.write(
          code == null
              ? '\r\n[Connection closed]\r\n'
              : '\r\n[Session ended (exit $code)]\r\n',
        );
        // The link dropped under the user (network change, server restart,
        // sleep): bring it back on its own. A shell that exited was ended on
        // purpose and stays closed. Either way Enter redials at once.
        if (code == null) {
          _autoRetrying = true;
          _scheduleRetry();
        }
        _setStatus(SshConnectionStatus.closed);
        _offerEnterToReconnect();
      });
    } catch (e) {
      if (_disposed || generation != _generation) return;
      _errorMessage = _describe(e);
      terminal.write('\r\n[Connection failed] $_errorMessage\r\n');
      // Only an automatic attempt keeps going, and only on network-type
      // errors: a wrong password would fail the same way every time.
      if (_autoRetrying && isTransientConnectError(e)) {
        _scheduleRetry();
      } else {
        _autoRetrying = false;
        _retryAttempt = 0;
      }
      _setStatus(SshConnectionStatus.failed);
      _offerEnterToReconnect();
    } finally {
      if (generation == _generation) _inFlight = null;
    }
  }

  /// After the link drops, Enter in the terminal dials again. Typing into a
  /// dead tab otherwise went nowhere, and the reconnect button is a reach
  /// away on a phone with the keyboard up.
  void _offerEnterToReconnect() {
    terminal.write('Press Enter to reconnect.\r\n');
    _reconnectOnEnter = true;
  }

  /// Closes the live link and invalidates its callbacks.
  void _teardown() {
    _generation++;
    _reconnectOnEnter = false;
    _resizeDebounce?.cancel();
    _resizeDebounce = null;
    _pendingResize = null;
    _lastSentResize = null;
    _stopForwards();
    final session = _session;
    _session = null;
    try {
      session?.close();
    } catch (_) {
      // A transport that already died can throw on close; nothing to recover,
      // and it must not abort the reconnect that follows.
    }
  }

  String _describe(Object e) {
    final text = e.toString();
    return text.startsWith('Exception: ')
        ? text.substring('Exception: '.length)
        : text;
  }

  void _setStatus(SshConnectionStatus status) {
    _status = status;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelRetry();
    _resizeDebounce?.cancel();
    _resizeDebounce = null;
    _pendingResize = null;
    _lastSentResize = null;
    _teardown();
    _forwardsSignal.dispose();
    super.dispose();
  }
}
