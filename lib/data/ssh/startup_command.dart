/// Running a host's startup command: it is typed into the new shell, as if
/// the user had typed it, so it shows in the terminal and works in any shell.
library;

/// The keystrokes for [command]: each non-blank line followed by Enter.
/// Null when there is nothing to run.
String? startupKeystrokes(String command) {
  final lines = command
      .split(RegExp(r'\r\n|\r|\n'))
      .map((l) => l.trimRight())
      .where((l) => l.trim().isNotEmpty)
      .toList();
  if (lines.isEmpty) return null;
  return lines.map((l) => '$l\r').join();
}
