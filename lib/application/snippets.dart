import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings.dart';

/// A placeholder inside a saved command, written `{{name}}` or
/// `{{name=default}}`. Repeated placeholders with the same [name] are asked
/// once and filled everywhere in the command.
class SnippetVariable {
  const SnippetVariable({required this.name, this.defaultValue = ''});

  final String name;
  final String defaultValue;
}

final RegExp _variablePattern =
    RegExp(r'\{\{\s*([A-Za-z0-9_.-]+)(?:=([^}]*))?\s*\}\}');

/// Extracts distinct `{{name}}` / `{{name=default}}` placeholders from
/// [command] in order of first appearance.
List<SnippetVariable> extractSnippetVariables(String command) {
  final seen = <String>{};
  final result = <SnippetVariable>[];
  for (final m in _variablePattern.allMatches(command)) {
    final name = m.group(1)!.trim();
    if (name.isEmpty || !seen.add(name)) continue;
    result.add(
      SnippetVariable(
        name: name,
        defaultValue: (m.group(2) ?? '').trim(),
      ),
    );
  }
  return result;
}

/// Replaces every `{{name}}` / `{{name=default}}` in [command] with the value
/// given in [values] (falling back to the placeholder's default).
String fillSnippetVariables(String command, Map<String, String> values) {
  return command.replaceAllMapped(_variablePattern, (m) {
    final name = m.group(1)!.trim();
    final fallback = (m.group(2) ?? '').trim();
    return values[name] ?? fallback;
  });
}

/// Commands the user keeps for reuse (`tail -f /var/log/syslog`,
/// `sudo systemctl restart {{service=nginx}}`, …), stored on this device. Long
/// commands are the most tiring thing to type on a phone.
class SnippetsController extends Notifier<List<String>> {
  static const _kSnippets = 'terminal.snippets';
  static const _kLabels = 'terminal.snippetLabels';
  static const maxLength = 2000;

  Map<String, String> _labels = const {};

  @override
  List<String> build() {
    final prefs = ref.read(sharedPreferencesProvider);
    _labels = _loadLabels(prefs.getString(_kLabels));
    final raw = prefs.getString(_kSnippets);
    if (raw == null) return const [];
    try {
      final seen = <String>{};
      return [
        for (final s in jsonDecode(raw) as List<dynamic>)
          if (s is String && s.trim().isNotEmpty && seen.add(_clean(s)))
            _clean(s),
      ];
    } catch (_) {
      return const []; // Corrupt value: start over rather than fail.
    }
  }

  static Map<String, String> _loadLabels(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return {
        for (final e in map.entries)
          if (e.value is String && (e.value as String).trim().isNotEmpty)
            e.key: (e.value as String).trim(),
      };
    } catch (_) {
      return const {};
    }
  }

  /// Optional human-friendly title for [command], or null when unlabelled.
  String? labelFor(String command) => _labels[command];

  /// All current command -> label pairs (unmodifiable).
  Map<String, String> get labels => Map.unmodifiable(_labels);

  /// Adds [command] at the top. Returns false for an empty or duplicate one.
  Future<bool> add(String command, {String? label}) async {
    final c = _clean(command);
    if (c.isEmpty || state.contains(c)) return false;
    final cleanLabel = label?.trim() ?? '';
    _labels = {
      ..._labels,
      if (cleanLabel.isNotEmpty) c: cleanLabel,
    };
    state = [c, ...state];
    await _save();
    return true;
  }

  /// Replaces the command at [index]. If another slot already holds the same
  /// command, the duplicate slot is dropped so commands stay unique.
  Future<void> replace(int index, String command, {String? label}) async {
    final c = _clean(command);
    if (index < 0 || index >= state.length || c.isEmpty) return;
    final old = state[index];
    final nextLabels = {..._labels};
    final inherited = nextLabels.remove(old);
    final effectiveLabel =
        label != null ? label.trim() : (nextLabels[c] ?? inherited ?? '');
    if (effectiveLabel.isNotEmpty) {
      nextLabels[c] = effectiveLabel;
    } else {
      nextLabels.remove(c);
    }
    _labels = nextLabels;

    final next = <String>[];
    for (var i = 0; i < state.length; i++) {
      if (i == index) {
        if (!next.contains(c)) next.add(c);
      } else if (state[i] != c) {
        next.add(state[i]);
      }
    }
    state = next;
    await _save();
  }

  Future<void> remove(int index) async {
    if (index < 0 || index >= state.length) return;
    final removed = state[index];
    _labels = {..._labels}..remove(removed);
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

  /// Serializes snippets (with labels) for encrypted backups.
  List<Map<String, dynamic>> exportJson() => [
        for (final c in state)
          {
            'command': c,
            if (_labels[c] != null) 'label': _labels[c],
          },
      ];

  /// Merges snippets from a backup, keeping existing ones and appending any
  /// new commands. Returns how many new commands were added.
  Future<int> importJson(Object? raw) async {
    if (raw is! List) return 0;
    var addedCount = 0;
    final next = [...state];
    final nextLabels = {..._labels};
    for (final entry in raw) {
      String? cmd;
      String? lbl;
      if (entry is String) {
        cmd = entry;
      } else if (entry is Map) {
        cmd = entry['command'] as String?;
        lbl = entry['label'] as String?;
      }
      if (cmd == null) continue;
      final c = _clean(cmd);
      if (c.isEmpty) continue;
      if (!next.contains(c)) {
        next.add(c);
        addedCount++;
      }
      if (lbl != null && lbl.trim().isNotEmpty && !nextLabels.containsKey(c)) {
        nextLabels[c] = lbl.trim();
      }
    }
    if (addedCount > 0 || nextLabels.length != _labels.length) {
      _labels = nextLabels;
      state = next;
      await _save();
    }
    return addedCount;
  }

  static String _clean(String s) {
    // A trailing newline would run the command on insert; the user presses
    // Enter themselves (or taps Run explicitly).
    var c = s.replaceAll('\r\n', '\n').trimRight();
    if (c.length > maxLength) c = c.substring(0, maxLength);
    return c.trimLeft().isEmpty ? '' : c;
  }

  Future<void> _save() async {
    final prefs = ref.read(sharedPreferencesProvider);
    final active = state.toSet();
    _labels = {
      for (final e in _labels.entries)
        if (active.contains(e.key)) e.key: e.value,
    };
    await prefs.setString(_kSnippets, jsonEncode(state));
    await prefs.setString(_kLabels, jsonEncode(_labels));
  }
}

final snippetsProvider = NotifierProvider<SnippetsController, List<String>>(
  SnippetsController.new,
);
