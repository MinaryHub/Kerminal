import 'package:equatable/equatable.dart';

import 'port_forward.dart';

/// Group a host falls into when the user leaves the group field blank.
const kDefaultGroup = 'Default';

/// The default-group name written by versions with a Korean UI. It is stored in
/// the database, so hosts saved back then still carry it; [displayGroup] folds
/// it into [kDefaultGroup] instead of letting it show up as a second group.
const kLegacyDefaultGroup = '기본';

/// The group a host is listed under: its own name, or [kDefaultGroup] when it
/// has none (or the legacy default).
String displayGroup(String? groupName) {
  final name = groupName?.trim() ?? '';
  return (name.isEmpty || name == kLegacyDefaultGroup) ? kDefaultGroup : name;
}

/// Authentication method used to connect to a [Host].
enum AuthMethod { password, sshKey }

/// A saved SSH host. Contains only non-secret metadata; the actual secret
/// (password or private key) is stored separately in the secure vault and
/// referenced by [credentialId].
class Host extends Equatable {
  const Host({
    required this.id,
    required this.label,
    required this.hostname,
    required this.port,
    required this.username,
    required this.authMethod,
    this.groupName,
    this.credentialId,
    this.jumpHostId,
    this.portForwards = const [],
    this.persistentSession = false,
    this.production = false,
    this.startupCommand = '',
  });

  final String id;
  final String label;
  final String hostname;
  final int port;
  final String username;
  final AuthMethod authMethod;

  /// Optional grouping folder shown in the host list.
  final String? groupName;

  /// Key into the secure vault where this host's secret is stored.
  /// Null until a credential has been attached.
  final String? credentialId;

  /// Another saved host to connect through first (a bastion / ProxyJump).
  /// Null connects directly. The jump host may itself have a jump host.
  final String? jumpHostId;

  /// Local port forwards opened whenever this host is connected.
  final List<PortForward> portForwards;

  /// Runs the shell inside tmux on the server, so it keeps running when the
  /// connection drops and the next connect picks it up where it was.
  final bool persistentSession;

  /// A production server: shown in red everywhere (list, tab, terminal) so
  /// it is never mistaken for a test box.
  final bool production;

  /// Typed into the shell once connected (e.g. `cd /srv/app`). Empty: none.
  /// Several lines run one after another.
  final String startupCommand;

  Host copyWith({
    String? id,
    String? label,
    String? hostname,
    int? port,
    String? username,
    AuthMethod? authMethod,
    String? groupName,
    String? credentialId,
    String? jumpHostId,
    bool clearJumpHost = false,
    List<PortForward>? portForwards,
    bool? persistentSession,
    bool? production,
    String? startupCommand,
  }) {
    return Host(
      id: id ?? this.id,
      label: label ?? this.label,
      hostname: hostname ?? this.hostname,
      port: port ?? this.port,
      username: username ?? this.username,
      authMethod: authMethod ?? this.authMethod,
      groupName: groupName ?? this.groupName,
      credentialId: credentialId ?? this.credentialId,
      jumpHostId: clearJumpHost ? null : (jumpHostId ?? this.jumpHostId),
      portForwards: portForwards ?? this.portForwards,
      persistentSession: persistentSession ?? this.persistentSession,
      production: production ?? this.production,
      startupCommand: startupCommand ?? this.startupCommand,
    );
  }

  @override
  List<Object?> get props => [
        id,
        label,
        hostname,
        port,
        username,
        authMethod,
        groupName,
        credentialId,
        jumpHostId,
        portForwards,
        persistentSession,
        production,
        startupCommand,
      ];
}
