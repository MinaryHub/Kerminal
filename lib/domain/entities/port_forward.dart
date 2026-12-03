import 'package:equatable/equatable.dart';

/// A local port forward (`ssh -L`): connections to [localPort] on this device
/// are carried over the SSH connection to [remoteHost]:[remotePort], as seen
/// from the server. Typical use: a database or web dashboard that only
/// listens on the server's own localhost.
class PortForward extends Equatable {
  const PortForward({
    required this.localPort,
    this.remoteHost = 'localhost',
    required this.remotePort,
    this.label = '',
  });

  /// Port opened on this device, bound to the loopback address only.
  final int localPort;

  /// Where the server connects to; `localhost` is the server itself.
  final String remoteHost;
  final int remotePort;

  /// Optional name, e.g. "Postgres".
  final String label;

  static bool validPort(int? p) => p != null && p >= 1 && p <= 65535;

  /// `8080 → localhost:80`
  String get route => '$localPort → $remoteHost:$remotePort';

  /// What the list shows: the label when there is one, otherwise the route.
  String get title => label.isEmpty ? route : label;

  Map<String, dynamic> toJson() => {
        'localPort': localPort,
        'remoteHost': remoteHost,
        'remotePort': remotePort,
        if (label.isNotEmpty) 'label': label,
      };

  /// Null for an entry that is not a usable forward (a newer format, or
  /// damaged data), so one bad entry never takes the host down with it.
  static PortForward? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final local = (json['localPort'] as num?)?.toInt();
    final remote = (json['remotePort'] as num?)?.toInt();
    final host = (json['remoteHost'] as String?)?.trim();
    if (!validPort(local) || !validPort(remote)) return null;
    return PortForward(
      localPort: local!,
      remoteHost: (host == null || host.isEmpty) ? 'localhost' : host,
      remotePort: remote!,
      label: (json['label'] as String?)?.trim() ?? '',
    );
  }

  static List<PortForward> listFromJson(Object? json) => json is List
      ? [for (final e in json) ?tryFromJson(e)]
      : const <PortForward>[];

  static List<Map<String, dynamic>> listToJson(List<PortForward> list) =>
      [for (final f in list) f.toJson()];

  @override
  List<Object?> get props => [localPort, remoteHost, remotePort, label];
}
