import 'package:xterm/xterm.dart';

/// One hit of a scrollback search, in buffer cells.
///
/// Rows are absolute buffer rows (scrollback included); [endCol] is
/// exclusive. A hit can start on one row and end on the next when the text
/// wrapped there.
class SearchMatch {
  const SearchMatch(this.startRow, this.startCol, this.endRow, this.endCol);

  final int startRow;
  final int startCol;
  final int endRow;
  final int endCol;

  @override
  bool operator ==(Object other) =>
      other is SearchMatch &&
      other.startRow == startRow &&
      other.startCol == startCol &&
      other.endRow == endRow &&
      other.endCol == endCol;

  @override
  int get hashCode => Object.hash(startRow, startCol, endRow, endCol);

  @override
  String toString() => 'SearchMatch($startRow:$startCol-$endRow:$endCol)';
}

/// Searches the whole buffer, scrollback included, top to bottom.
///
/// Smart case, as in vim and less: a query in lower case matches any case,
/// one with a capital letter matches exactly. A line the terminal wrapped is
/// searched as one, so a long path or URL split across rows is still found.
/// Stops after [limit] hits; a search for `e` in a full scrollback would
/// otherwise highlight half the screen for nothing.
List<SearchMatch> findInBuffer(
  Buffer buffer,
  String query, {
  int limit = 1000,
}) {
  if (query.isEmpty) return const [];
  final caseSensitive = query != query.toLowerCase();
  final needle = caseSensitive ? query : query.toLowerCase();

  final matches = <SearchMatch>[];
  final lines = buffer.lines;
  var row = 0;
  while (row < lines.length && matches.length < limit) {
    // Gather one logical line: this row and the rows wrapped onto it.
    final text = StringBuffer();
    // For every UTF-16 unit of [text], the row and column of its cell.
    final cellRow = <int>[];
    final cellCol = <int>[];
    final cellEnd = <int>[];
    var last = row;
    while (true) {
      final line = lines[last];
      for (var x = 0; x < line.length; x++) {
        final code = line.getCodePoint(x);
        if (code == 0) continue; // Blank, or the tail of a wide character.
        var char = String.fromCharCode(code);
        if (!caseSensitive) {
          final lower = char.toLowerCase();
          // Keep the cell map one-to-one with the text.
          if (lower.length == char.length) char = lower;
        }
        final width = line.getWidth(x);
        for (var i = 0; i < char.length; i++) {
          cellRow.add(last);
          cellCol.add(x);
          cellEnd.add(x + (width < 1 ? 1 : width));
        }
        text.write(char);
      }
      if (last + 1 < lines.length && lines[last + 1].isWrapped) {
        last++;
      } else {
        break;
      }
    }

    final haystack = text.toString();
    var from = 0;
    while (matches.length < limit) {
      final at = haystack.indexOf(needle, from);
      if (at < 0) break;
      final end = at + needle.length - 1;
      matches.add(
        SearchMatch(cellRow[at], cellCol[at], cellRow[end], cellEnd[end]),
      );
      from = at + needle.length;
    }
    row = last + 1;
  }
  return matches;
}
