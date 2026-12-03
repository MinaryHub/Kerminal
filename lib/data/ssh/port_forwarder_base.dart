import 'package:dartssh2/dartssh2.dart';

/// Opens a channel from the SSH server to `host:port` (see
/// `SSHClient.forwardLocal`). Tests pass a plain TCP connect instead.
typedef TunnelDialer = Future<SSHSocket> Function(String host, int port);

/// A listening local forward.
abstract class LocalForwardListener {
  /// The port actually bound on this device.
  int get port;

  /// Connections currently being carried.
  int get connections;

  /// Stops listening and drops the connections being carried.
  Future<void> close();
}

/// A forward could not be opened; [message] is safe to show.
class PortForwardException implements Exception {
  const PortForwardException(this.message);
  final String message;
  @override
  String toString() => message;
}
