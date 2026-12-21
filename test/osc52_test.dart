import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/core/osc52.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('decodes a clipboard write', () {
    expect(decodeOsc52(['c', 'aGVsbG8=']), 'hello');
    // UTF-8 (Korean) survives.
    expect(decodeOsc52(['c', '7JWI64WV']), '안녕');
    // Missing padding is accepted, as some senders omit it.
    expect(decodeOsc52(['', 'aGVsbG8']), 'hello');
    // Multi-line wrapped base64 (e.g. GNU `base64` 76-column output).
    expect(decodeOsc52(['c', 'aGVs\r\nbG8=\n']), 'hello');
  });

  test('ignores reads, clears and junk', () {
    expect(decodeOsc52(['c', '?']), isNull);
    expect(decodeOsc52(['c', '']), isNull);
    expect(decodeOsc52(['c']), isNull);
    expect(decodeOsc52(['c', '!!!not base64']), isNull);
  });

  test('refuses oversized data', () {
    final huge = 'A' * (osc52MaxBytes * 2);
    expect(decodeOsc52(['c', huge]), isNull);
  });

  test('xterm hands OSC 52 to the private handler', () {
    String? code;
    List<String>? args;
    final t = Terminal(
      onPrivateOSC: (c, a) {
        code = c;
        args = a;
      },
    );
    t.write('\x1b]52;c;aGVsbG8=\x07');
    expect(code, '52');
    expect(decodeOsc52(args!), 'hello');

    // ST terminator (tmux uses it too).
    t.write('\x1b]52;c;d29ybGQ=\x1b\\');
    expect(decodeOsc52(args!), 'world');
  });
}
