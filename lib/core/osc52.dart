import 'dart:convert';

/// The largest clipboard payload a server may set, in decoded bytes. Enough
/// for any real copy; stops a runaway program filling memory through it.
const osc52MaxBytes = 1024 * 1024;

/// Reads the text of an OSC 52 "set clipboard" request.
///
/// `ESC ] 52 ; <targets> ; <base64> BEL` is how tmux, vim, neovim and
/// helpers like `osc52`/`yank` hand a copy to the terminal on the user's
/// machine, so text copied on the server lands in the local clipboard.
/// [args] are the parameters after `52`, as xterm splits them.
///
/// Returns null for anything that is not a usable write: a query (`?`), which
/// would let the server read the clipboard and is never answered; a clear
/// (empty data); oversized or malformed data.
String? decodeOsc52(List<String> args) {
  if (args.length < 2) return null;
  final trimmed = args[1].trim();
  if (trimmed.isEmpty || trimmed == '?') return null;
  // Tools such as GNU `base64` wrap output at 76 columns with newlines.
  final data = trimmed.replaceAll(RegExp(r'\s+'), '');
  if (data.isEmpty) return null;
  // Base64 is 4 characters for every 3 bytes.
  if (data.length > osc52MaxBytes * 4 ~/ 3 + 4) return null;
  try {
    final bytes = base64.decode(base64.normalize(data));
    return utf8.decode(bytes, allowMalformed: true);
  } on FormatException {
    return null;
  }
}
