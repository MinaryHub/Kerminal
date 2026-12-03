/// Running the shell inside tmux on the server, so the session outlives the
/// connection: a dropped link, an app switch or closing the tab leaves it
/// running, and the next connect attaches to it again exactly as it was.
library;

/// Session names are put into a shell command, so they are limited to
/// characters that need no quoting.
final _validName = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

bool isValidTmuxName(String name) => _validName.hasMatch(name);

/// The tmux session for the [slot]-th tab (1-based) open to the same server:
/// `kerminal`, `kerminal-2`, … Stable, so a tab finds its own session again
/// after a reconnect or an app restart.
String tmuxSessionName(int slot) => slot <= 1 ? 'kerminal' : 'kerminal-$slot';

/// Places tmux commonly lives when it is not on the PATH of a non-login
/// command (Homebrew on macOS, /usr/local builds).
const _tmuxFallbacks = [
  '/opt/homebrew/bin/tmux',
  '/usr/local/bin/tmux',
  '/usr/bin/tmux',
];

/// Shell steps that put the tmux binary's path in `$t` (empty if none).
final _findTmux = [
  't=\$(command -v tmux 2>/dev/null)',
  for (final path in _tmuxFallbacks)
    '[ -n "\$t" ] || { [ -x $path ] && t=$path; }',
];

/// Printed by [tmuxHasSessionCommand] when the session already exists.
const tmuxExistsMarker = 'KERMINAL_TMUX_EXISTS';

/// A command that prints [tmuxExistsMarker] when tmux session [name] is
/// already running on the server, and nothing otherwise (no tmux, or no such
/// session). Lets a reattach skip what only a fresh shell should get.
String tmuxHasSessionCommand(String name) {
  if (!isValidTmuxName(name)) {
    throw ArgumentError.value(name, 'name', 'invalid tmux session name');
  }
  final script = [
    ..._findTmux,
    // "=": the exact name. A bare name also matches by prefix, so
    // "kerminal" would find "kerminal-2".
    '[ -n "\$t" ] && "\$t" has-session -t =$name 2>/dev/null '
        '&& echo $tmuxExistsMarker',
    'true',
  ].join('; ');
  return "sh -c '$script'";
}

/// The command that attaches to tmux session [name], creating it if needed
/// (`new-session -A`). Without tmux on the server it says so and starts the
/// user's normal shell, so the tab still works.
///
/// Wrapped in `sh -c '…'` because the login shell may be fish or another
/// shell that does not speak POSIX syntax.
String tmuxAttachCommand(String name) {
  if (!isValidTmuxName(name)) {
    throw ArgumentError.value(name, 'name', 'invalid tmux session name');
  }
  final script = [
    ..._findTmux,
    // -u: UTF-8 even when the non-login environment has no LANG set.
    // mouse on (this session only) makes swipes and the wheel scroll tmux's
    // history instead of stepping through shell history.
    '[ -n "\$t" ] && exec "\$t" -u new-session -A -s $name \\; '
        'set-option mouse on',
    'echo "Kerminal: tmux is not installed on this server, so this is a '
        'normal shell (it will not survive a disconnect)."',
    'exec "\${SHELL:-/bin/sh}" -l',
  ].join('; ');
  return "sh -c '$script'";
}
