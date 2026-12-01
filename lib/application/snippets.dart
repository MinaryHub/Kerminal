import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings.dart';

/// Commands the user keeps for reuse (`tail -f /var/log/syslog`,
/// `sudo systemctl restart nginx`, …), stored on this device only. Long
/// commands are the most tiring thing to type on a phone.
class SnippetsController extends Notifier<List<String>> {
  static const _kSnippets = 'terminal.snippets';
  static const maxLength = 2000;

  @override
  List<String> build() {
    final raw = ref.read(sharedPreferencesProvider).getString(_kSnippets);
    if (raw == null) return const [];
    try {
      return [
        for (final s in jsonDecode(raw) as List<dynamic>)
          if (s is String && s.trim().isNotEmpty) s,
      ];
    } catch (_) {
      return const []; // Corrupt value: start over rather than fail.
    }
  }

  /// Adds [command] at the top. Returns false for an empty or duplicate one.
  Future<bool> add(String command) async {
    final c = _clean(command);
    if (c.isEmpty || state.contains(c)) return false;
    state = [c, ...state];
    await _save();
    return true;
  }

  Future<void> replace(int index, String command) async {
    final c = _clean(command);
    if (index < 0 || index >= state.length || c.isEmpty) return;
    state = [...state]..[index] = c;
    await _save();
  }

  Future<void> remove(int index) async {
    if (index < 0 || index >= state.length) return;
    state = [...state]..removeAt(index);
    await _save();
  }

  /// Moves a used command to the top so the list stays in order of use.
  Future<void> markUsed(int index) async {
    if (index <= 0 || index >= state.length) return;
    final c = state[index];
    state = [c, ...state.where((s) => s != c)];
    await _save();
  }

  static String _clean(String s) {
    // A trailing newline would run the command on insert; the user presses
    // Enter themselves.
    var c = s.replaceAll('\r\n', '\n').trimRight();
    if (c.length > maxLength) c = c.substring(0, maxLength);
    return c.trimLeft().isEmpty ? '' : c;
  }

  Future<void> _save() => ref
      .read(sharedPreferencesProvider)
      .setString(_kSnippets, jsonEncode(state));
}

final snippetsProvider = NotifierProvider<SnippetsController, List<String>>(
  SnippetsController.new,
);
