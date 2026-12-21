import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../crypto/symmetric_crypto.dart';
import 'secure_vault.dart';

/// Returns a [FileSecretStore] on macOS, else null (use the OS keychain).
///
/// macOS ad-hoc-signed (non-App-Store) builds cannot use the keychain: access
/// fails with errSecMissingEntitlement (-34018), and adding the required
/// `keychain-access-groups` entitlement makes macOS refuse to launch the app.
SecretStore? macosSecretStore() =>
    defaultTargetPlatform == TargetPlatform.macOS ? FileSecretStore() : null;

/// Secrets kept in an AES-256-GCM-encrypted file under the app-support
/// directory, with the key in a sibling file. This is weaker than the OS
/// keychain but is the pragmatic option on macOS without an Apple Developer
/// signing identity.
class FileSecretStore implements SecretStore {
  FileSecretStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Map<String, String>? _cache;
  Uint8List? _key;
  /// Set once by [_load]; [_persist] writes to it.
  File? _dataFile;

  /// In-flight load, so concurrent callers share one initialization.
  ///
  /// Without this, two overlapping calls could each decide the key file is
  /// missing and generate one — the second overwriting the first, leaving the
  /// already-written data undecryptable.
  Future<void>? _loading;

  /// Serializes writes so two concurrent [_persist] calls cannot interleave and
  /// produce a truncated or mixed file.
  Future<void> _writeQueue = Future<void>.value();

  Future<void> _ensureLoaded() async {
    if (_cache != null) return;
    _loading ??= _load();
    try {
      await _loading;
    } finally {
      // A failed load must not be cached, or every later call fails with it.
      if (_cache == null) _loading = null;
    }
  }

  Future<void> _load() async {
    final dir = await _directoryProvider();
    if (!await dir.exists()) await dir.create(recursive: true);
    final keyFile = File(p.join(dir.path, 'vault.key'));
    final dataFile = File(p.join(dir.path, 'vault.enc'));
    _dataFile = dataFile;

    Uint8List? loadedKey;
    if (await keyFile.exists()) {
      try {
        final decoded = base64.decode((await keyFile.readAsString()).trim());
        if (decoded.length == SymmetricCrypto.keyLength) {
          loadedKey = decoded;
        }
      } catch (_) {
        // Handled below: preserve the damaged key file and issue a fresh key.
      }
      if (loadedKey == null) {
        final savedKey = await _preserveUnreadable(keyFile);
        final savedData = await dataFile.exists()
            ? await _preserveUnreadable(dataFile)
            : null;
        debugPrint(
          'kerminal: secret vault key was unreadable and kept at '
          '${savedKey?.path ?? keyFile.path}'
          '${savedData == null ? '' : ' (vault kept at ${savedData.path})'}.',
        );
      }
    }

    if (loadedKey != null) {
      _key = loadedKey;
    } else {
      _key = SymmetricCrypto.randomKey();
      await _writeAtomically(keyFile, base64.encode(_key!));
    }

    if (!await dataFile.exists()) {
      _cache = <String, String>{};
      return;
    }
    try {
      final plain = SymmetricCrypto.decrypt(
        await dataFile.readAsString(),
        _key!,
      );
      _cache = (jsonDecode(plain) as Map).cast<String, String>();
    } catch (e) {
      // The data is there but unreadable (key lost, file corrupt). Starting
      // with an empty cache is the only way to keep working — but the next
      // write would overwrite the file and destroy any chance of recovery, so
      // move the original aside first.
      final saved = await _preserveUnreadable(dataFile);
      debugPrint(
        'kerminal: could not decrypt the secret vault ($e). '
        'The unreadable file was kept at ${saved?.path ?? 'its original path'}; '
        'saved passwords and keys must be re-entered or restored from a backup.',
      );
      _cache = <String, String>{};
    }
  }

  /// Writes [contents] to a sibling `.tmp` file, restricts its permissions to
  /// `600`, and renames it into place so a crash mid-write never leaves a
  /// truncated vault and the file is never world-readable before `chmod`.
  Future<void> _writeAtomically(File target, String contents) async {
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(contents, flush: true);
    await _restrictPermissions(tmp);
    await tmp.rename(target.path);
  }

  /// Renames an undecryptable vault to a free `vault.enc.unreadable-N` slot so
  /// nothing is lost, and returns the new location.
  Future<File?> _preserveUnreadable(File dataFile) async {
    try {
      for (var i = 0;; i++) {
        final candidate =
            File('${dataFile.path}.unreadable${i == 0 ? '' : '-$i'}');
        if (await candidate.exists()) continue;
        return await dataFile.rename(candidate.path);
      }
    } catch (_) {
      // Could not move it; leave the original in place rather than risk losing
      // it. _persist below will overwrite, which is the pre-existing behavior.
      return null;
    }
  }

  /// Best-effort `chmod 600`. Dart cannot set a file mode directly, and these
  /// files hold SSH private keys, so it is worth the one-off process spawn.
  Future<void> _restrictPermissions(File file) async {
    if (Platform.isWindows) return;
    try {
      await Process.run('chmod', ['600', file.path]);
    } catch (_) {/* not fatal — the directory is already user-scoped */}
  }

  Future<void> _persist() {
    final cache = Map<String, String>.from(_cache!);
    final file = _dataFile!;
    final key = _key!;
    // Advance the queue regardless of whether the previous write failed: a
    // transient disk error must surface to its caller without permanently
    // poisoning every later write in this session.
    final op = _writeQueue.then(
      (_) => _writeAtomically(
        file,
        SymmetricCrypto.encrypt(jsonEncode(cache), key),
      ),
    );
    _writeQueue = op.catchError((Object _) {});
    return op;
  }

  @override
  Future<void> write(String key, String value) async {
    await _ensureLoaded();
    _cache![key] = value;
    await _persist();
  }

  @override
  Future<String?> read(String key) async {
    await _ensureLoaded();
    return _cache![key];
  }

  @override
  Future<void> delete(String key) async {
    await _ensureLoaded();
    _cache!.remove(key);
    await _persist();
  }
}
