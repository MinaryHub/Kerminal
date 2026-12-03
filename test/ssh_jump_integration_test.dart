// End-to-end check of jump-host connections against real OpenSSH servers.
//
// Skipped unless KERMINAL_SSH_IT=1. To run it, start two sshd instances on
// 127.0.0.1 — a bastion on port 2201 and a target on 2202 — both accepting
// password logins for user `kt` / `kpass`, with TCP forwarding allowed on the
// bastion. Ports and credentials can be overridden with KERMINAL_SSH_IT_*.
import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/ssh_terminal_controller.dart';
import 'package:kerminal/data/ssh/ssh_service.dart';
import 'package:kerminal/domain/entities/port_forward.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';
import 'package:xterm/xterm.dart';

final _env = Platform.environment;
final _enabled = _env['KERMINAL_SSH_IT'] == '1';
final _bastionPort = int.parse(_env['KERMINAL_SSH_IT_BASTION_PORT'] ?? '2201');
final _targetPort = int.parse(_env['KERMINAL_SSH_IT_TARGET_PORT'] ?? '2202');
final _user = _env['KERMINAL_SSH_IT_USER'] ?? 'kt';
final _password = _env['KERMINAL_SSH_IT_PASSWORD'] ?? 'kpass';

SshConnectionRequest _req(
  int port, {
  String? password,
  SshConnectionRequest? jump,
  String label = '',
  List<PortForward> forwards = const [],
}) =>
    SshConnectionRequest(
      host: '127.0.0.1',
      port: port,
      username: _user,
      authKind: SshAuthKind.password,
      password: password ?? _password,
      label: label,
      jump: jump,
      forwards: forwards,
    );

Future<bool> _acceptAll(String h, int p, String t, String f) async => true;

/// Runs [command] in the session's shell and waits for [marker] in the output.
Future<String> _run(Terminal terminal, String command, String marker) async {
  final out = StringBuffer();
  final done = Completer<void>();
  final onOutput = terminal.onOutput;
  final timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
    final text = terminal.buffer.lines
        .toList()
        .map((l) => l.getText())
        .join('\n');
    if (text.contains(marker) && !done.isCompleted) {
      out.write(text);
      done.complete();
    }
  });
  onOutput!('$command\r');
  await done.future.timeout(const Duration(seconds: 15));
  timer.cancel();
  return out.toString();
}

/// Waits until [text] is on screen.
Future<void> _waitFor(Terminal terminal, String text) async {
  final end = DateTime.now().add(const Duration(seconds: 15));
  while (DateTime.now().isBefore(end)) {
    final screen =
        terminal.buffer.lines.toList().map((l) => l.getText()).join('\n');
    if (screen.contains(text)) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw TimeoutException('"$text" never appeared');
}

void main() {
  test('connects to the target through the bastion', () async {
    final terminal = Terminal();
    final request = _req(
      _targetPort,
      label: 'target',
      jump: _req(_bastionPort, label: 'bastion'),
    );
    final session = await SshSession.connect(
      terminal: terminal,
      request: request,
      verifyHostKey: _acceptAll,
    );
    // The target's sshd sets SSH_CONNECTION to "client_ip client_port
    // server_ip server_port"; through the bastion, server_port is the target.
    final text = await _run(
      terminal,
      r'echo "IT-$(echo $SSH_CONNECTION | cut -d" " -f4)-OK"',
      'IT-$_targetPort-OK',
    );
    expect(text, contains('IT-$_targetPort-OK'));
    session.close();
  }, skip: !_enabled);

  test('asks to verify both host keys, bastion first', () async {
    final seen = <int>[];
    final session = await SshSession.connect(
      terminal: Terminal(),
      request: _req(_targetPort, jump: _req(_bastionPort)),
      verifyHostKey: (h, port, t, f) async {
        seen.add(port);
        return true;
      },
    );
    expect(seen, [_bastionPort, _targetPort]);
    session.close();
  }, skip: !_enabled);

  test('a wrong bastion password names the bastion and is not retried',
      () async {
    Object? error;
    try {
      await SshSession.connect(
        terminal: Terminal(),
        request: _req(
          _targetPort,
          jump: _req(_bastionPort, password: 'wrong', label: 'bastion'),
        ),
        verifyHostKey: _acceptAll,
      );
    } catch (e) {
      error = e;
    }
    expect(error, isA<SshJumpException>());
    expect((error! as SshJumpException).cause, isA<SSHAuthError>());
    expect(error.toString(), startsWith('Jump host bastion:'));
    expect(isTransientConnectError(error), isFalse);
  }, skip: !_enabled);

  test('a target the bastion cannot reach is a transient jump failure',
      () async {
    Object? error;
    try {
      await SshSession.connect(
        terminal: Terminal(),
        // Nothing listens on port 1.
        request: _req(1, jump: _req(_bastionPort, label: 'bastion')),
        verifyHostKey: _acceptAll,
      );
    } catch (e) {
      error = e;
    }
    expect(error, isA<SshJumpException>());
    expect(error.toString(), contains('could not reach 127.0.0.1:1'));
    expect(isTransientConnectError(error!), isTrue);
  }, skip: !_enabled);

  test('a wrong target password is the target\'s error, not the bastion\'s',
      () async {
    Object? error;
    try {
      await SshSession.connect(
        terminal: Terminal(),
        request: _req(
          _targetPort,
          password: 'wrong',
          jump: _req(_bastionPort),
        ),
        verifyHostKey: _acceptAll,
      );
    } catch (e) {
      error = e;
    }
    expect(error, isA<SSHAuthError>());
  }, skip: !_enabled);

  test('two hops: bastion -> bastion -> target', () async {
    final terminal = Terminal();
    final session = await SshSession.connect(
      terminal: terminal,
      request: _req(
        _targetPort,
        jump: _req(_bastionPort, jump: _req(_bastionPort)),
      ),
      verifyHostKey: _acceptAll,
    );
    final text = await _run(terminal, 'echo HOP2-OK', 'HOP2-OK');
    expect(text, contains('HOP2-OK'));
    session.close();
  }, skip: !_enabled);

  group('port forwarding', () {
    Future<int> freePort() async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final p = s.port;
      await s.close();
      return p;
    }

    /// Reads the first line the far end sends: an SSH server greets first.
    Future<String> banner(int port) async {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      final line = await socket
          .cast<List<int>>()
          .transform(const SystemEncoding().decoder)
          .first
          .timeout(const Duration(seconds: 10));
      socket.destroy();
      return line;
    }

    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 100 && !ok(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ok(), isTrue);
    }

    for (final viaJump in [false, true]) {
      test(
          'a saved forward opens on connect and closes on disconnect'
          '${viaJump ? ' (through a jump host)' : ''}', () async {
        final local = await freePort();
        // Forward to the target sshd as seen from the server: its greeting
        // proves the bytes made the whole trip.
        final controller = SshTerminalController();
        await controller.connect(
          _req(
            viaJump ? _targetPort : _bastionPort,
            jump: viaJump ? _req(_bastionPort) : null,
            forwards: [
              PortForward(
                localPort: local,
                remoteHost: '127.0.0.1',
                remotePort: _targetPort,
              ),
            ],
          ),
          verifyHostKey: _acceptAll,
        );
        expect(controller.isConnected, isTrue);
        final f = controller.forwards.single;
        await until(() => f.status == ForwardStatus.listening);
        expect(await banner(local), startsWith('SSH-2.0-OpenSSH'));

        // Switched off: the port closes; back on: it opens again.
        controller.setForwardEnabled(f, false);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await expectLater(
          Socket.connect(InternetAddress.loopbackIPv4, local),
          throwsA(isA<SocketException>()),
        );
        controller.setForwardEnabled(f, true);
        await until(() => f.status == ForwardStatus.listening);
        expect(await banner(local), startsWith('SSH-2.0-OpenSSH'));

        // Reconnect reopens it.
        await controller.reconnect();
        await until(() => f.status == ForwardStatus.listening);
        expect(await banner(local), startsWith('SSH-2.0-OpenSSH'));

        controller.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        // Closed with the session: the port can be bound again.
        final again =
            await ServerSocket.bind(InternetAddress.loopbackIPv4, local);
        await again.close();
      }, skip: !_enabled);
    }

    test('a forward added during the session opens straight away', () async {
      final controller = SshTerminalController();
      addTearDown(controller.dispose);
      await controller.connect(_req(_bastionPort), verifyHostKey: _acceptAll);
      final local = await freePort();
      expect(
        controller.addForward(PortForward(
          localPort: local,
          remoteHost: '127.0.0.1',
          remotePort: _targetPort,
        )),
        isNull,
      );
      final f = controller.forwards.single;
      await until(() => f.status == ForwardStatus.listening);
      expect(await banner(local), startsWith('SSH-2.0-OpenSSH'));
      // The same local port twice in one session is refused.
      expect(
        controller.addForward(PortForward(localPort: local, remotePort: 1)),
        contains('already forwarded'),
      );
    }, skip: !_enabled);
  });

  group('tmux (Keep session alive)', () {
    // Unique per run so a leftover from an earlier run cannot pass the test.
    final name = 'kit-$pid-${DateTime.now().millisecondsSinceEpoch % 100000}';

    tearDownAll(() async {
      if (!_enabled) return;
      final client = SSHClient(
        await SSHSocket.connect('127.0.0.1', _targetPort),
        username: _user,
        onPasswordRequest: () => _password,
      );
      await client.run('tmux kill-session -t $name');
      client.close();
    });

    test('the shell outlives the connection and the next connect returns '
        'to it', () async {
      final request = _req(_targetPort).withTmuxSession(name);

      final first = Terminal();
      final s1 = await SshSession.connect(
        terminal: first,
        request: request,
        verifyHostKey: _acceptAll,
      );
      expect(
        await _run(first, "tmux display -p 'S=#S'", 'S=$name'),
        contains('S=$name'),
      );
      await _run(first, 'export KMARK=kept; echo SET-OK', 'SET-OK');
      // A dropped connection, as far as the server can tell.
      s1.close();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final second = Terminal();
      final s2 = await SshSession.connect(
        terminal: second,
        request: request,
        verifyHostKey: _acceptAll,
      );
      // Same shell: the variable set before the drop is still there.
      expect(
        await _run(second, r'echo "M-$KMARK-$TERM"', 'M-kept-'),
        contains('M-kept-'),
      );
      s2.close();
    }, skip: !_enabled);

    test('also works through a jump host', () async {
      final terminal = Terminal();
      final session = await SshSession.connect(
        terminal: terminal,
        request: _req(_targetPort, jump: _req(_bastionPort))
            .withTmuxSession(name),
        verifyHostKey: _acceptAll,
      );
      expect(
        await _run(terminal, r'echo "J-$KMARK"', 'J-kept'),
        contains('J-kept'),
      );
      session.close();
    }, skip: !_enabled);
  });

  group('startup command', () {
    final name = 'kst-$pid-${DateTime.now().millisecondsSinceEpoch % 100000}';
    final log = '/tmp/$name.log';

    Future<void> onTarget(String command) async {
      final client = SSHClient(
        await SSHSocket.connect('127.0.0.1', _targetPort),
        username: _user,
        onPasswordRequest: () => _password,
      );
      await client.run(command);
      client.close();
    }

    tearDownAll(() async {
      if (!_enabled) return;
      await onTarget('tmux kill-session -t =$name; '
          'tmux kill-session -t =$name-2; rm -f $log');
    });

    SshConnectionRequest request() => SshConnectionRequest(
          host: '127.0.0.1',
          port: _targetPort,
          username: _user,
          authKind: SshAuthKind.password,
          password: _password,
          startupCommand: 'export KSTART=ok\necho run >> $log',
        );

    test('runs in a plain shell, every time it is a new shell', () async {
      final terminal = Terminal();
      final s = await SshSession.connect(
        terminal: terminal,
        request: request(),
        verifyHostKey: _acceptAll,
      );
      // Typed in by Kerminal once the shell is up.
      await _waitFor(terminal, 'echo run >>');
      expect(
        await _run(terminal, r'echo "V-$KSTART-V"', 'V-ok-V'),
        contains('V-ok-V'),
      );
      s.close();
      await onTarget('rm -f $log');
    }, skip: !_enabled);

    test('runs once per tmux session, not on reattach', () async {
      // A session whose name only starts with ours must not count as ours.
      await onTarget('tmux new-session -d -s $name-2');

      for (var i = 0; i < 2; i++) {
        final terminal = Terminal();
        final s = await SshSession.connect(
          terminal: terminal,
          request: request().withTmuxSession(name),
          verifyHostKey: _acceptAll,
        );
        if (i == 0) await _waitFor(terminal, 'echo run >>');
        // The variable is set in the session either way: the first time by
        // the startup command, the second because it is the same shell.
        expect(
          await _run(terminal, r'echo "T-$KSTART-T"', 'T-ok-T'),
          contains('T-ok-T'),
        );
        s.close();
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      final client = SSHClient(
        await SSHSocket.connect('127.0.0.1', _targetPort),
        username: _user,
        onPasswordRequest: () => _password,
      );
      final runs = String.fromCharCodes(await client.run('wc -l < $log'));
      client.close();
      expect(runs.trim(), '1');
    }, skip: !_enabled);
  });
}
