import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';

import '../../domain/entities/port_forward.dart';
import 'port_forwarder_base.dart';

const bool portForwardingSupported = true;

/// Listens on `127.0.0.1:<localPort>` and carries each connection to the
/// rule's remote end through [dial] — what `ssh -L` does.
///
/// Only the loopback address is bound: a forward must not hand other devices
/// on the same Wi-Fi a way into the server's private ports.
///
/// [onChange] fires when a connection starts or ends; [onConnectionError]
/// when the server could not reach the remote end for one connection (the
/// listener itself keeps running).
Future<LocalForwardListener> listenLocalForward(
  PortForward rule,
  TunnelDialer dial, {
  void Function()? onChange,
  void Function(Object error)? onConnectionError,
}) async {
  final ServerSocket server;
  try {
    server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      rule.localPort,
    );
  } on SocketException catch (e) {
    throw PortForwardException(bindErrorMessage(rule.localPort, e));
  }
  return _Listener(server, rule, dial, onChange, onConnectionError);
}

/// Turns a bind failure into something the user can act on.
String bindErrorMessage(int port, SocketException e) {
  final code = e.osError?.errorCode;
  // Another tab of this app already listens there (two tabs to the same
  // server): Dart refuses before the OS is asked, with error code -1.
  final inThisApp = '${e.osError?.message}'.contains('shared flag');
  if (inThisApp) {
    return 'Port $port is already forwarded by another tab. '
        'Turn it off there, or pick another local port.';
  }
  // EADDRINUSE: Linux/Android 98, macOS/iOS 48, Windows 10048.
  if (code == 98 || code == 48 || code == 10048) {
    return 'Port $port is already in use on this device. '
        'Pick another local port.';
  }
  // EACCES: Linux 13, macOS 13, Windows 10013.
  if (code == 13 || code == 10013) {
    return 'Port $port needs administrator rights here. '
        'Use a local port above 1024.';
  }
  return 'Could not open port $port: ${e.osError?.message ?? e.message}';
}

class _Listener implements LocalForwardListener {
  _Listener(
    this._server,
    this._rule,
    this._dial,
    this._onChange,
    this._onConnectionError,
  ) {
    _sub = _server.listen(_accept);
  }

  final ServerSocket _server;
  final PortForward _rule;
  final TunnelDialer _dial;
  final void Function()? _onChange;
  final void Function(Object error)? _onConnectionError;
  late final StreamSubscription<Socket> _sub;
  final _pairs = <_Pair>{};
  bool _closed = false;

  @override
  int get port => _server.port;

  @override
  int get connections => _pairs.length;

  Future<void> _accept(Socket local) async {
    if (_closed) {
      local.destroy();
      return;
    }
    final pair = _Pair(local);
    _pairs.add(pair);
    _onChange?.call();
    try {
      final remote = await _dial(_rule.remoteHost, _rule.remotePort);
      if (_closed || pair.finished) {
        remote.destroy();
        local.destroy();
        return;
      }
      pair.attach(remote, () {
        _pairs.remove(pair);
        if (!_closed) _onChange?.call();
      });
    } catch (e) {
      local.destroy();
      _pairs.remove(pair);
      if (!_closed) {
        _onConnectionError?.call(e);
        _onChange?.call();
      }
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    await _server.close();
    for (final pair in _pairs.toList()) {
      pair.destroy();
    }
    _pairs.clear();
  }
}

/// One forwarded connection: the local socket and its SSH channel.
class _Pair {
  _Pair(this.local);

  final Socket local;
  SSHSocket? remote;
  bool finished = false;
  var _ended = 0;
  void Function()? _onFinished;

  void attach(SSHSocket remote, void Function() onFinished) {
    this.remote = remote;
    _onFinished = onFinished;
    // Each direction ends independently (a client may finish sending and
    // still wait for the reply); the pair is done when both have.
    local.listen(
      remote.sink.add,
      onDone: () {
        remote.sink.close().ignore();
        _end();
      },
      onError: (Object _) => destroy(),
      cancelOnError: true,
    );
    remote.stream.listen(
      local.add,
      onDone: () {
        local.close().ignore();
        _end();
      },
      onError: (Object _) => destroy(),
      cancelOnError: true,
    );
  }

  void _end() {
    if (++_ended >= 2) _finish();
  }

  void _finish() {
    if (finished) return;
    finished = true;
    _onFinished?.call();
  }

  void destroy() {
    local.destroy();
    remote?.destroy();
    _finish();
  }
}
