import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/presentation/terminal/terminal_search.dart';
import 'package:xterm/xterm.dart';

Terminal _terminal(String text, {int width = 20}) {
  final t = Terminal(maxLines: 1000);
  t.resize(width, 5);
  t.write(text);
  return t;
}

void main() {
  test('finds every hit, top to bottom', () {
    final t = _terminal('error one\r\nok\r\nerror two\r\n');
    final hits = findInBuffer(t.buffer, 'error');
    expect(hits, const [
      SearchMatch(0, 0, 0, 5),
      SearchMatch(2, 0, 2, 5),
    ]);
  });

  test('lower-case query ignores case, a capital makes it exact', () {
    final t = _terminal('Error\r\nerror\r\nERROR\r\n');
    expect(findInBuffer(t.buffer, 'error'), hasLength(3));
    expect(findInBuffer(t.buffer, 'Error'), const [SearchMatch(0, 0, 0, 5)]);
  });

  test('finds text the terminal wrapped onto the next row', () {
    // 10 columns: "0123456789abcdef" wraps after 9.
    final t = _terminal('0123456789abcdef', width: 10);
    expect(findInBuffer(t.buffer, '89ab'), const [SearchMatch(0, 8, 1, 2)]);
  });

  test('maps wide (Korean) characters to their cells', () {
    final t = _terminal('가나다 abc');
    // Each Hangul syllable takes two cells.
    expect(findInBuffer(t.buffer, '나다'), const [SearchMatch(0, 2, 0, 6)]);
    expect(findInBuffer(t.buffer, 'abc'), const [SearchMatch(0, 7, 0, 10)]);
  });

  test('empty query and no hits return nothing', () {
    final t = _terminal('hello');
    expect(findInBuffer(t.buffer, ''), isEmpty);
    expect(findInBuffer(t.buffer, 'zzz'), isEmpty);
  });

  test('stops at the limit', () {
    final t = _terminal('aaaaaaaaaa');
    expect(findInBuffer(t.buffer, 'a', limit: 3), hasLength(3));
  });

  test('searches scrollback above the visible screen', () {
    final t = _terminal([for (var i = 0; i < 50; i++) 'line $i'].join('\r\n'));
    expect(findInBuffer(t.buffer, 'line 0'), const [SearchMatch(0, 0, 0, 6)]);
  });

  test('does not collapse tab or cursor-jump blank cells into adjacent words',
      () {
    // Tab jumps from col 3 to col 8 leaving cells 3..7 with codePoint == 0;
    // CSI 3C jumps forward 3 columns leaving blank cells too.
    final t = _terminal('foo\tbar\r\nabc\x1b[3Cdef\r\n');
    expect(findInBuffer(t.buffer, 'foobar'), isEmpty);
    expect(findInBuffer(t.buffer, 'abcdef'), isEmpty);
    expect(findInBuffer(t.buffer, 'bar'), const [SearchMatch(0, 8, 0, 11)]);
    expect(findInBuffer(t.buffer, 'abc   def'), const [
      SearchMatch(1, 0, 1, 9),
    ]);
  });
}
