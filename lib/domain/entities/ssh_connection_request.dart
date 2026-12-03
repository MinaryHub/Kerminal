import 'port_forward.dart';

/// How a connection authenticates.
enum SshAuthKind { password, key }

/// A transient request to open an SSH connection. Carries the secret material
/// in memory only — it is never persisted and never placed in a route URL.
class SshConnectionRequest {
  const SshConnectionRequest({
    required this.host,
    required this.port,
    required this.username,
    required this.authKind,
    this.password,
    this.privateKeyPem,
    this.passphrase,
    this.label,
    this.jump,
    this.hostId,
    this.forwards = const [],
  });

  final String host;
  final int port;
  final String username;
  final SshAuthKind authKind;

  /// Set when [authKind] is [SshAuthKind.password].
  final String? password;

  /// PEM-encoded private key, set when [authKind] is [SshAuthKind.key].
  final String? privateKeyPem;

  /// Optional passphrase protecting [privateKeyPem].
  final String? passphrase;

  /// Optional display label (falls back to `user@host`).
  final String? label;

  /// The server to connect through first (bastion / ProxyJump), with its own
  /// credentials. It may have a [jump] of its own.
  final SshConnectionRequest? jump;

  /// The saved host this request was built from; null for a quick connect.
  /// Lets the terminal save changes (such as a new port forward) back to it.
  final String? hostId;

  /// Port forwards to open once connected.
  final List<PortForward> forwards;

  String get displayName => label?.isNotEmpty == true
      ? label!
      : '$username@$host:$port';
}
