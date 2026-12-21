import 'dart:convert';

import 'package:pointycastle/export.dart' show InvalidCipherTextException;
import 'package:uuid/uuid.dart';

import '../core/os_user.dart';
import '../data/crypto/backup_crypto.dart';
import '../data/crypto/host_codec.dart';
import '../data/vault/secure_vault.dart';
import '../domain/entities/host.dart';
import '../domain/entities/port_forward.dart';
import '../domain/entities/ssh_connection_request.dart';
import '../domain/repositories/host_repository.dart';

/// Coordinates host metadata (in the DB) with its secret material (in the
/// secure vault). This is the only place that knows the secret-key layout, so
/// the rest of the app never touches raw secrets.
class HostService {
  HostService(this._repo, this._vault, {this._uuid = const Uuid()});

  final HostRepository _repo;
  final SecureVault _vault;
  final Uuid _uuid;

  String _pwKey(String cid) => '$cid/password';
  String _keyKey(String cid) => '$cid/privateKey';
  String _passKey(String cid) => '$cid/passphrase';

  /// Creates or updates a host and stores its secret in the vault.
  ///
  /// On edit, an empty [password]/[privateKeyPem] leaves the existing secret
  /// untouched (so the user need not re-enter it just to rename a host).
  Future<Host> saveHost({
    Host? existing,
    required String label,
    required String hostname,
    required int port,
    required String username,
    String? groupName,
    required AuthMethod authMethod,
    String? password,
    String? privateKeyPem,
    String? passphrase,
    String? jumpHostId,
    // Null keeps what the host already has (or none for a new host).
    List<PortForward>? portForwards,
    // Null keeps what the host already has (off for a new host).
    bool? persistentSession,
    // Null keeps what the host already has (off for a new host).
    bool? production,
    // Null keeps what the host already has (none for a new host).
    String? startupCommand,
  }) async {
    final id = existing?.id ?? _uuid.v4();
    if (jumpHostId != null && jumpHostId.isEmpty) jumpHostId = null;
    if (jumpHostId != null && await _jumpLeadsBackTo(jumpHostId, id)) {
      throw const JumpHostException(
        'That jump host connects through this server, which would loop.',
      );
    }
    final credentialId = existing?.credentialId ?? id;

    final hasNewSecret = authMethod == AuthMethod.password
        ? (password?.isNotEmpty ?? false)
        : (privateKeyPem?.isNotEmpty ?? false);

    // Switching method leaves the old secret behind otherwise: editing a
    // password host to use a key, without pasting one, kept the password in the
    // vault forever while the host tried to connect with an empty key.
    final methodChanged =
        existing != null && existing.authMethod != authMethod;

    // Clearing and writing are separate: a method change with no new secret
    // must still drop the old one, and there is nothing to write in that case.
    if (hasNewSecret || methodChanged) {
      await _clearSecrets(credentialId);
    }
    // A key host edited with only a new passphrase (the key itself left blank
    // to keep it) must still store that passphrase; it used to be dropped.
    if (!hasNewSecret &&
        !methodChanged &&
        authMethod == AuthMethod.sshKey &&
        (passphrase?.isNotEmpty ?? false)) {
      await _vault.writeSecret(_passKey(credentialId), passphrase!);
    }
    if (hasNewSecret) {
      if (authMethod == AuthMethod.password) {
        await _vault.writeSecret(_pwKey(credentialId), password!);
      } else {
        await _vault.writeSecret(_keyKey(credentialId), privateKeyPem!);
        if (passphrase?.isNotEmpty ?? false) {
          await _vault.writeSecret(_passKey(credentialId), passphrase!);
        }
      }
    }

    final host = Host(
      id: id,
      label: label,
      hostname: hostname,
      port: port,
      username: username,
      authMethod: authMethod,
      groupName:
          (groupName?.trim().isEmpty ?? true) ? kDefaultGroup : groupName!.trim(),
      credentialId: credentialId,
      jumpHostId: jumpHostId,
      portForwards: portForwards ?? existing?.portForwards ?? const [],
      persistentSession:
          persistentSession ?? existing?.persistentSession ?? false,
      production: production ?? existing?.production ?? false,
      startupCommand: startupCommand ?? existing?.startupCommand ?? '',
    );
    await _repo.upsertHost(host);
    return host;
  }

  Future<Host?> getHost(String id) => _repo.getHost(id);

  /// Replaces a host's port forwards (from the terminal, while connected).
  /// Returns the updated host, or null when it no longer exists.
  Future<Host?> setPortForwards(String hostId, List<PortForward> forwards) async {
    final host = await _repo.getHost(hostId);
    if (host == null) return null;
    final updated = host.copyWith(portForwards: forwards);
    await _repo.upsertHost(updated);
    return updated;
  }

  /// Most jump chains are one bastion; a few go through two. Anything deeper
  /// is almost certainly a mistake, and the limit also stops a loop that a
  /// sync from an older device could create.
  static const maxJumpHops = 4;

  /// Whether following the jump chain from [startId] reaches [targetId].
  Future<bool> _jumpLeadsBackTo(String startId, String targetId) async {
    String? id = startId;
    for (var hop = 0; id != null && hop <= maxJumpHops; hop++) {
      if (id == targetId) return true;
      id = (await _repo.getHost(id))?.jumpHostId;
    }
    return false;
  }

  /// Hosts that connect through [hostId], for warning before it is deleted.
  Future<List<Host>> hostsJumpingThrough(String hostId) async =>
      (await _repo.getHosts()).where((h) => h.jumpHostId == hostId).toList();

  /// Builds a connection request for a saved host, reading its secret from the
  /// vault. The result is transient and never persisted.
  ///
  /// A host with a jump host gets the jump host's request (with its own
  /// secret) attached, and so on down the chain.
  Future<SshConnectionRequest> buildRequest(Host host) =>
      _buildRequest(host, const {});

  Future<SshConnectionRequest> _buildRequest(
    Host host,
    Set<String> seen,
  ) async {
    SshConnectionRequest? jump;
    final jumpId = host.jumpHostId;
    if (jumpId != null) {
      if (seen.contains(host.id) || seen.length >= maxJumpHops) {
        throw const JumpHostException(
          'The chain of jump hosts loops or is too long. '
          'Edit the server and pick another jump host.',
        );
      }
      final jumpHost = await _repo.getHost(jumpId);
      if (jumpHost == null) {
        throw JumpHostException(
          '"${host.label}" connects through a jump host that is not on this '
          'device. Edit the server and pick a jump host, or choose Direct.',
        );
      }
      jump = await _buildRequest(jumpHost, {...seen, host.id});
    }
    final cid = host.credentialId;
    // Blank account => default to the OS user (like the ssh CLI).
    final username = host.username.isEmpty ? osUsername() : host.username;
    if (host.authMethod == AuthMethod.sshKey) {
      return SshConnectionRequest(
        host: host.hostname,
        port: host.port,
        username: username,
        authKind: SshAuthKind.key,
        privateKeyPem: cid == null ? null : await _vault.readSecret(_keyKey(cid)),
        passphrase: cid == null ? null : await _vault.readSecret(_passKey(cid)),
        label: host.label,
        jump: jump,
        hostId: host.id,
        forwards: host.portForwards,
        persistentSession: host.persistentSession,
        production: host.production,
        startupCommand: host.startupCommand,
      );
    }
    return SshConnectionRequest(
      host: host.hostname,
      port: host.port,
      username: username,
      authKind: SshAuthKind.password,
      password: cid == null ? null : await _vault.readSecret(_pwKey(cid)),
      label: host.label,
      jump: jump,
      hostId: host.id,
      forwards: host.portForwards,
      persistentSession: host.persistentSession,
      production: host.production,
      startupCommand: host.startupCommand,
    );
  }

  Future<void> deleteHost(Host host) async {
    if (host.credentialId != null) await _clearSecrets(host.credentialId!);
    await _repo.deleteHost(host.id);
  }

  Future<void> _clearSecrets(String cid) async {
    await _vault.deleteSecret(_pwKey(cid));
    await _vault.deleteSecret(_keyKey(cid));
    await _vault.deleteSecret(_passKey(cid));
  }

  // --- Cloud sync helpers (used by HostSyncService) ---

  /// Reads a host's full plaintext (metadata + secrets from the vault) into a
  /// [HostPayload] for end-to-end-encrypted upload. Never persisted as-is.
  Future<HostPayload> readPayload(Host host) async {
    final cid = host.credentialId;
    String? password, privateKeyPem, passphrase;
    if (cid != null) {
      if (host.authMethod == AuthMethod.password) {
        password = await _vault.readSecret(_pwKey(cid));
      } else {
        privateKeyPem = await _vault.readSecret(_keyKey(cid));
        passphrase = await _vault.readSecret(_passKey(cid));
      }
    }
    return HostPayload(
      label: host.label,
      hostname: host.hostname,
      port: host.port,
      username: host.username,
      authMethod: host.authMethod,
      groupName: host.groupName,
      password: password,
      privateKeyPem: privateKeyPem,
      passphrase: passphrase,
      jumpHostId: host.jumpHostId,
      portForwards: host.portForwards,
      persistentSession: host.persistentSession,
      production: host.production,
      startupCommand: host.startupCommand,
    );
  }

  /// Writes a host decrypted from the cloud into local storage under the given
  /// cloud [id] (metadata to the repo, secrets to the vault). Purely local — it
  /// does not push anything back.
  Future<void> applyRemote(String id, HostPayload p) async {
    await _clearSecrets(id);
    if (p.authMethod == AuthMethod.password) {
      if (p.password?.isNotEmpty ?? false) {
        await _vault.writeSecret(_pwKey(id), p.password!);
      }
    } else {
      if (p.privateKeyPem?.isNotEmpty ?? false) {
        await _vault.writeSecret(_keyKey(id), p.privateKeyPem!);
      }
      if (p.passphrase?.isNotEmpty ?? false) {
        await _vault.writeSecret(_passKey(id), p.passphrase!);
      }
    }
    await _repo.upsertHost(
      Host(
        id: id,
        label: p.label,
        hostname: p.hostname,
        port: p.port,
        username: p.username,
        authMethod: p.authMethod,
        groupName: p.groupName,
        credentialId: id,
        jumpHostId: p.jumpHostId,
        portForwards: p.portForwards,
        persistentSession: p.persistentSession,
        production: p.production,
        startupCommand: p.startupCommand,
      ),
    );
  }

  /// Removes a host locally by id (used when the cloud says it was deleted).
  Future<void> deleteLocalById(String id) async {
    final host = await _repo.getHost(id);
    if (host != null) await deleteHost(host);
  }

  // --- Encrypted backup / sharing ---

  /// Bundles every host (metadata + secrets, plus optional saved command
  /// [snippets]) and encrypts it with [passphrase]. The result is safe to share
  /// (e.g. via Google Drive): without the passphrase it cannot be decrypted.
  Future<String> exportEncrypted(
    String passphrase, {
    List<Map<String, dynamic>>? snippets,
  }) async {
    final hosts = await _repo.getHosts();
    final items = <Map<String, dynamic>>[];
    for (final h in hosts) {
      final cid = h.credentialId;
      final item = <String, dynamic>{
        // Only used to rewire jump hosts on import, where hosts get new ids.
        'id': h.id,
        if (h.jumpHostId != null) 'jumpHostId': h.jumpHostId,
        'label': h.label,
        'hostname': h.hostname,
        'port': h.port,
        'username': h.username,
        'group': h.groupName,
        'authMethod': h.authMethod.name,
        if (h.portForwards.isNotEmpty)
          'portForwards': PortForward.listToJson(h.portForwards),
        if (h.persistentSession) 'persistentSession': true,
        if (h.production) 'production': true,
        if (h.startupCommand.trim().isNotEmpty)
          'startupCommand': h.startupCommand,
      };
      if (cid != null) {
        if (h.authMethod == AuthMethod.password) {
          item['password'] = await _vault.readSecret(_pwKey(cid));
        } else {
          item['privateKey'] = await _vault.readSecret(_keyKey(cid));
          item['passphrase'] = await _vault.readSecret(_passKey(cid));
        }
      }
      items.add(item);
    }
    final plaintext = jsonEncode({
      'version': 1,
      'hosts': items,
      if (snippets != null && snippets.isNotEmpty) 'snippets': snippets,
    });
    return BackupCrypto.encrypt(plaintext, passphrase);
  }

  /// Imports hosts from an encrypted backup, adding them as new hosts (secrets
  /// go to the vault). Returns the number imported. Throws
  /// [BackupDecryptException] on a wrong passphrase / corrupt file.
  Future<int> importEncrypted(
    String envelope,
    String passphrase, {
    Future<void> Function(Object? snippets)? onSnippets,
  }) async {
    final String plaintext;
    try {
      plaintext = BackupCrypto.decrypt(envelope, passphrase);
    } on InvalidCipherTextException {
      throw const BackupDecryptException();
    }
    final data = jsonDecode(plaintext) as Map<String, dynamic>;
    final hosts = (data['hosts'] as List).cast<Map<String, dynamic>>();
    // Imported hosts get fresh ids, so remember old id -> new host to point
    // jump hosts at the new copies afterwards.
    final created = <String, Host>{};
    for (final h in hosts) {
      final saved = await saveHost(
        label: h['label'] as String? ?? 'Imported',
        hostname: h['hostname'] as String? ?? '',
        port: (h['port'] as num?)?.toInt() ?? 22,
        username: h['username'] as String? ?? '',
        groupName: h['group'] as String?,
        authMethod:
            h['authMethod'] == 'sshKey' ? AuthMethod.sshKey : AuthMethod.password,
        password: h['password'] as String?,
        privateKeyPem: h['privateKey'] as String?,
        passphrase: h['passphrase'] as String?,
        portForwards: PortForward.listFromJson(h['portForwards']),
        persistentSession: h['persistentSession'] == true,
        production: h['production'] == true,
        startupCommand: h['startupCommand'] as String? ?? '',
      );
      final oldId = h['id'] as String?;
      if (oldId != null) created[oldId] = saved;
    }
    for (final h in hosts) {
      final host = created[h['id']];
      final jump = created[h['jumpHostId']];
      if (host != null && jump != null) {
        await _repo.upsertHost(host.copyWith(jumpHostId: jump.id));
      }
    }
    if (onSnippets != null && data.containsKey('snippets')) {
      await onSnippets(data['snippets']);
    }
    return hosts.length;
  }
}

/// A jump host is missing, loops, or cannot be used; [message] is safe to show.
class JumpHostException implements Exception {
  const JumpHostException(this.message);
  final String message;
  @override
  String toString() => message;
}
