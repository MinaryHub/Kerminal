import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/data/crypto/host_codec.dart';
import 'package:kerminal/data/ssh/startup_command.dart';
import 'package:kerminal/data/ssh/tmux.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';

void main() {
  group('startupKeystrokes', () {
    test('each line is typed and entered', () {
      expect(startupKeystrokes('cd /srv'), 'cd /srv\r');
      expect(
        startupKeystrokes('cd /srv\r\ngit status\n'),
        'cd /srv\rgit status\r',
      );
    });

    test('blank lines and trailing spaces are dropped', () {
      expect(startupKeystrokes('  \n\nls  \n  \n'), 'ls\r');
    });

    test('nothing to run', () {
      expect(startupKeystrokes(''), isNull);
      expect(startupKeystrokes(' \n\t\n'), isNull);
    });
  });

  test('the tmux check matches the exact session name', () {
    final cmd = tmuxHasSessionCommand('kerminal');
    expect(cmd, contains('has-session -t =kerminal '));
    expect(cmd, contains(tmuxExistsMarker));
    expect(() => tmuxHasSessionCommand("a'b"), throwsArgumentError);
  });

  test('the command travels with the host and its tabs', () {
    const p = HostPayload(
      label: 'a',
      hostname: 'a',
      port: 22,
      username: 'u',
      authMethod: AuthMethod.password,
      startupCommand: 'cd /srv',
    );
    expect(HostPayload.fromJson(p.toJson()).startupCommand, 'cd /srv');
    const none = HostPayload(
      label: 'a',
      hostname: 'a',
      port: 22,
      username: 'u',
      authMethod: AuthMethod.password,
    );
    expect(none.toJson().containsKey('startupCommand'), isFalse);

    const req = SshConnectionRequest(
      host: 'a',
      port: 22,
      username: 'u',
      authKind: SshAuthKind.password,
      startupCommand: 'cd /srv',
    );
    expect(req.withTmuxSession('kerminal').startupCommand, 'cd /srv');
  });
}
