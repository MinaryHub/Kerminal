import '../data/ssh/ssh_config_parser.dart';
import '../domain/entities/host.dart';
import 'host_service.dart';

/// Group that hosts imported from `~/.ssh/config` are filed under.
const kImportedGroup = 'Imported';

/// What a `ProxyJump` value points at.
sealed class JumpTarget {
  const JumpTarget();
}

/// Another `Host` entry in the same config file.
class ConfigJump extends JumpTarget {
  const ConfigJump(this.alias);
  final String alias;
}

/// A server that is already saved in Kerminal.
class SavedJump extends JumpTarget {
  const SavedJump(this.host);
  final Host host;
}

/// An address that matches nothing known; it is saved as a new server.
class NewJump extends JumpTarget {
  const NewJump({required this.host, required this.port, required this.user});
  final String host;
  final int port;
  final String user;

  String get label => user.isEmpty ? host : '$user@$host';
}

/// A form Kerminal cannot set up (a chain of several hops).
class UnsupportedJump extends JumpTarget {
  const UnsupportedJump(this.reason);
  final String reason;
}

/// Works out what [entry]'s `ProxyJump` refers to; null when it connects
/// directly.
///
/// A name that is a `Host` alias in the file wins, as in OpenSSH. Otherwise
/// `[user@]host[:port]` is matched against saved servers and the file's
/// entries, and only becomes a new server when nothing matches.
JumpTarget? resolveProxyJump(
  SshConfigHost entry,
  List<SshConfigHost> all,
  List<Host> saved,
) {
  final raw = entry.proxyJump?.trim();
  if (raw == null || raw.isEmpty || raw.toLowerCase() == 'none') return null;
  if (raw.contains(',')) {
    return const UnsupportedJump('a chain of several jump hosts');
  }

  if (all.any((h) => h.alias == raw && h.alias != entry.alias)) {
    return ConfigJump(raw);
  }

  var text = raw;
  if (text.startsWith('ssh://')) text = text.substring(6);
  var user = '';
  final at = text.lastIndexOf('@');
  if (at > 0) {
    user = text.substring(0, at);
    text = text.substring(at + 1);
  }
  var port = 22;
  String host;
  if (text.startsWith('[')) {
    final close = text.indexOf(']');
    if (close < 0) return UnsupportedJump('an unreadable address ($raw)');
    host = text.substring(1, close);
    final rest = text.substring(close + 1);
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) {
        return UnsupportedJump('an unreadable address ($raw)');
      }
      final p = int.tryParse(rest.substring(1));
      if (p == null || p < 1 || p > 65535) {
        return UnsupportedJump('an unreadable address ($raw)');
      }
      port = p;
    }
  } else {
    final firstColon = text.indexOf(':');
    final lastColon = text.lastIndexOf(':');
    if (firstColon > 0 && firstColon == lastColon) {
      // Single colon -> host:port (multiple colons mean a bare IPv6 address).
      final p = int.tryParse(text.substring(lastColon + 1));
      if (p == null || p < 1 || p > 65535) {
        return UnsupportedJump('an unreadable address ($raw)');
      }
      port = p;
      host = text.substring(0, lastColon);
    } else if (firstColon == 0 && lastColon == 0) {
      return UnsupportedJump('an unreadable address ($raw)');
    } else {
      host = text;
    }
  }
  if (host.isEmpty || host.contains('[') || host.contains(']')) {
    return UnsupportedJump('an unreadable address ($raw)');
  }

  bool sameUser(String u) =>
      user.isEmpty || u.toLowerCase() == user.toLowerCase();
  for (final s in saved) {
    if (s.hostname.toLowerCase() == host.toLowerCase() &&
        s.port == port &&
        sameUser(s.username)) {
      return SavedJump(s);
    }
  }
  for (final c in all) {
    if (c.alias != entry.alias &&
        c.hostname.toLowerCase() == host.toLowerCase() &&
        c.port == port &&
        sameUser(c.username)) {
      return ConfigJump(c.alias);
    }
  }
  return NewJump(host: host, port: port, user: user);
}

/// Outcome of [importSshConfigHosts].
class SshConfigImportResult {
  const SshConfigImportResult({
    required this.added,
    required this.addedForJumps,
    required this.unsupportedJumps,
  });

  /// Servers created, including [addedForJumps].
  final int added;

  /// Jump hosts that were not ticked (or not in the list) but had to be
  /// created because a ticked server goes through them.
  final int addedForJumps;

  /// Aliases imported as direct connections because their jump could not be
  /// set up.
  final List<String> unsupportedJumps;
}

/// Imports the [chosen] entries of [all], wiring each `ProxyJump` to the
/// right server: one imported in the same run, one already saved, or a new
/// one created for it.
Future<SshConfigImportResult> importSshConfigHosts(
  HostService service, {
  required List<SshConfigHost> all,
  required Set<String> chosen,
  required List<Host> saved,
}) async {
  final byAlias = {for (final h in all) h.alias: h};
  final ids = <String, String>{}; // config alias -> host id
  final newJumps = <String, String>{}; // "user@host:port" -> host id
  final unsupported = <String>[];
  var added = 0;
  var addedForJumps = 0;

  // An entry that is not ticked but is already saved is reused, not copied.
  Host? alreadySaved(SshConfigHost c) {
    for (final s in saved) {
      if (s.hostname.toLowerCase() == c.hostname.toLowerCase() &&
          s.port == c.port &&
          s.username.toLowerCase() == c.username.toLowerCase()) {
        return s;
      }
    }
    return null;
  }

  // importEntry and jumpFor call each other (a jump host may need importing,
  // and it may have a jump host of its own).
  late final Future<String?> Function(SshConfigHost, Set<String>) jumpFor;

  Future<String?> importEntry(SshConfigHost c, Set<String> visiting) async {
    final done = ids[c.alias];
    if (done != null) return done;
    if (visiting.contains(c.alias) ||
        visiting.length > HostService.maxJumpHops) {
      return null; // A loop in the file: break it here.
    }
    final jumpId = await jumpFor(c, {...visiting, c.alias});
    // No secret: the config only points at a key file, and reading private
    // keys off disk without the user's say-so would be wrong. They fill in
    // the password or key when they first connect.
    final host = await service.saveHost(
      label: c.alias,
      hostname: c.hostname,
      port: c.port,
      username: c.username,
      groupName: kImportedGroup,
      authMethod: c.identityFile != null
          ? AuthMethod.sshKey
          : AuthMethod.password,
      jumpHostId: jumpId,
      portForwards: c.localForwards,
    );
    added++;
    return ids[c.alias] = host.id;
  }

  jumpFor = (SshConfigHost c, Set<String> visiting) async {
    final target = resolveProxyJump(c, all, saved);
    switch (target) {
      case null:
        return null;
      case UnsupportedJump():
        unsupported.add(c.alias);
        return null;
      case SavedJump(:final host):
        return host.id;
      case ConfigJump(:final alias):
        final jumpEntry = byAlias[alias]!;
        if (!chosen.contains(alias)) {
          final existing = alreadySaved(jumpEntry);
          if (existing != null) return existing.id;
        }
        final before = added;
        final id = await importEntry(jumpEntry, visiting);
        if (id == null) {
          unsupported.add(c.alias);
        } else if (!chosen.contains(alias) && added > before) {
          addedForJumps++;
        }
        return id;
      case NewJump():
        final key = '${target.user}@${target.host}:${target.port}';
        final known = newJumps[key];
        if (known != null) return known;
        final host = await service.saveHost(
          label: target.label,
          hostname: target.host,
          port: target.port,
          username: target.user,
          groupName: kImportedGroup,
          authMethod: AuthMethod.password,
        );
        added++;
        addedForJumps++;
        return newJumps[key] = host.id;
    }
  };

  for (final c in all) {
    if (!chosen.contains(c.alias)) continue;
    try {
      await importEntry(c, const {});
    } catch (_) {
      // Skip the entry, keep importing the rest.
    }
  }
  return SshConfigImportResult(
    added: added,
    addedForJumps: addedForJumps,
    unsupportedJumps: unsupported,
  );
}
