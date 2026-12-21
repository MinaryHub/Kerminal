import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'settings.dart';

enum HostKeyStatus { unknown, matched, changed }

/// Remembers accepted host-key fingerprints (a `known_hosts` equivalent),
/// persisted in shared preferences as a `host:port -> "SHA256:..."` map.
class KnownHostsService {
  KnownHostsService(this._prefs);

  final SharedPreferences _prefs;
  static const _key = 'known_hosts';

  Map<String, String> _load() {
    final raw = _prefs.getString(_key);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final result = <String, String>{};
      for (final e in decoded.entries) {
        if (e.value is! String) continue;
        final canonical = _canonicalizeStoredKey(e.key);
        if (e.key == canonical || !result.containsKey(canonical)) {
          result[canonical] = e.value as String;
        }
      }
      return result;
    } catch (_) {
      // Unreadable store: treat every host as unknown so the user is asked to
      // confirm the fingerprint again. Throwing here would instead break the
      // verifier and make connecting impossible.
      return {};
    }
  }

  Future<void> _save(Map<String, String> map) =>
      _prefs.setString(_key, jsonEncode(map));

  static String _normalizeHost(String host) {
    var h = host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']') && h.length > 2) {
      h = h.substring(1, h.length - 1);
    }
    return h;
  }

  static String _canonicalId(String host, int port) {
    final h = _normalizeHost(host);
    return h.contains(':') ? '[$h]:$port' : '$h:$port';
  }

  static String _canonicalizeStoredKey(String rawKey) {
    final trimmed = rawKey.trim();
    final colon = trimmed.lastIndexOf(':');
    if (colon > 0 && colon < trimmed.length - 1) {
      final port = int.tryParse(trimmed.substring(colon + 1));
      if (port != null && port > 0 && port <= 65535) {
        return _canonicalId(trimmed.substring(0, colon), port);
      }
    }
    return trimmed.toLowerCase();
  }

  String _id(String host, int port) => _canonicalId(host, port);

  String? fingerprintFor(String host, int port) => _load()[_id(host, port)];

  HostKeyStatus check(String host, int port, String fingerprint) {
    final known = fingerprintFor(host, port);
    if (known == null) return HostKeyStatus.unknown;
    return known == fingerprint ? HostKeyStatus.matched : HostKeyStatus.changed;
  }

  Future<void> trust(String host, int port, String fingerprint) async {
    final map = _load()..[_id(host, port)] = fingerprint;
    await _save(map);
  }

  Future<void> forget(String host, int port) async {
    final map = _load()..remove(_id(host, port));
    await _save(map);
  }

  /// Every trusted host key (`host:port` → `SHA256:...`), sorted by host.
  Map<String, String> entries() {
    final map = _load();
    final keys = map.keys.toList()..sort();
    return {for (final k in keys) k: map[k]!};
  }

  /// Removes a single entry by its stored key (as returned by [entries]).
  Future<void> forgetKey(String key) async {
    final map = _load()..remove(_canonicalizeStoredKey(key));
    await _save(map);
  }

  /// Clears all trusted host keys.
  Future<void> clearAll() => _save(const {});
}

final knownHostsProvider = Provider<KnownHostsService>(
  (ref) => KnownHostsService(ref.watch(sharedPreferencesProvider)),
);
