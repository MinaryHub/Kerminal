import 'package:flutter/services.dart';

/// A tab-management action on the terminal workspace.
sealed class WorkspaceCommand {
  const WorkspaceCommand();
}

/// Open the host list and put the cursor in its search box.
class NewConnection extends WorkspaceCommand {
  const NewConnection();
}

/// Close the active tab (asks first while it is connected).
class CloseTab extends WorkspaceCommand {
  const CloseTab();
}

/// Open another tab to the same server as the active one.
class DuplicateTab extends WorkspaceCommand {
  const DuplicateTab();
}

/// Move to the next (+1) or previous (-1) tab, wrapping around.
class CycleTab extends WorkspaceCommand {
  const CycleTab(this.step);
  final int step;
}

/// Select a tab by position. [index] is 0-based; null means the last tab
/// (⌘9 / Ctrl+9, as in browsers).
class SelectTab extends WorkspaceCommand {
  const SelectTab(this.index);
  final int? index;
}

const _digits = [
  LogicalKeyboardKey.digit1,
  LogicalKeyboardKey.digit2,
  LogicalKeyboardKey.digit3,
  LogicalKeyboardKey.digit4,
  LogicalKeyboardKey.digit5,
  LogicalKeyboardKey.digit6,
  LogicalKeyboardKey.digit7,
  LogicalKeyboardKey.digit8,
  LogicalKeyboardKey.digit9,
];

/// Maps a key press to a workspace command, or null when the key belongs to
/// the terminal.
///
/// Apple platforms use ⌘, which the shell never sees. Elsewhere plain Ctrl+T /
/// Ctrl+W are shell keys (transpose, delete word), so those two take Ctrl+Shift
/// — the convention of GNOME Terminal and Windows Terminal. Ctrl+1…9 and
/// Ctrl+Tab send nothing useful to a shell, so they are safe on every platform.
WorkspaceCommand? resolveWorkspaceShortcut(
  LogicalKeyboardKey key, {
  required bool apple,
  bool meta = false,
  bool control = false,
  bool shift = false,
  bool alt = false,
}) {
  if (alt) return null;

  // Ctrl+Tab / Ctrl+Shift+Tab cycle tabs everywhere, macOS included.
  if (control && !meta && key == LogicalKeyboardKey.tab) {
    return CycleTab(shift ? -1 : 1);
  }

  final primary = apple ? meta && !control : control && !meta;
  if (!primary) return null;

  final digit = _digits.indexOf(key);
  if (digit >= 0 && !shift) return SelectTab(digit == 8 ? null : digit);

  if (apple) {
    if (key == LogicalKeyboardKey.keyT && !shift) return const NewConnection();
    if (key == LogicalKeyboardKey.keyW && !shift) return const CloseTab();
    if (key == LogicalKeyboardKey.keyD && shift) return const DuplicateTab();
    // ⌘⇧] / ⌘⇧[ — Safari, Terminal.app and iTerm2.
    if (shift &&
        (key == LogicalKeyboardKey.bracketRight ||
            key == LogicalKeyboardKey.braceRight)) {
      return const CycleTab(1);
    }
    if (shift &&
        (key == LogicalKeyboardKey.bracketLeft ||
            key == LogicalKeyboardKey.braceLeft)) {
      return const CycleTab(-1);
    }
    return null;
  }

  if (shift && key == LogicalKeyboardKey.keyT) return const NewConnection();
  if (shift && key == LogicalKeyboardKey.keyW) return const CloseTab();
  if (shift && key == LogicalKeyboardKey.keyD) return const DuplicateTab();
  // Ctrl+PgDn / Ctrl+PgUp — GNOME Terminal, Konsole and browsers.
  if (!shift && key == LogicalKeyboardKey.pageDown) return const CycleTab(1);
  if (!shift && key == LogicalKeyboardKey.pageUp) return const CycleTab(-1);
  return null;
}
