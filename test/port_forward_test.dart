import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/host_service.dart';
import 'package:kerminal/application/ssh_config_import.dart';
import 'package:kerminal/data/crypto/host_codec.dart';
import 'package:kerminal/data/ssh/port_forwarder.dart';
import 'package:kerminal/data/ssh/ssh_config_parser.dart';
import 'package:kerminal/data/vault/secure_vault.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/domain/entities/port_forward.dart';
import 'package:kerminal/domain/repositories/host_repository.dart';

class _MemStore implements SecretStore {
  final Map<String, String> data = {};
  @override
  Future<void> write(String k, String v) async => data[k] = v;
  @override
  Future<String?> read(String k) async => data[k];
  @override
  Future<void> delete(String k) async => data.remove(k);
}

class _MemRepo implements HostRepository {
  final Map<String, Host> hosts = {};
  @override
  Future<void> upsertHost(Host host) async => hosts[host.id] = host;
  @override
  Future<void> deleteHost(String id) async => hosts.remove(id);
  @override
  Future<Host?> getHost(String id) async => hosts[id];
  @override
  Future<List<Host>> getHosts() async => hosts.values.toList();
  @override
  Stream<List<Host>> watchHosts() => Stream.value(hosts.values.toList());
}

/// A port nothing is listening on right now.
Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

/// Sends [text] to localhost:[port] and returns everything read back.
Future<String> _roundTrip(int port, String text) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  socket.add(utf8.encode(text));
  await socket.flush();
  await socket.close(); // Half-close: the echo server finishes and closes.
  final bytes = await socket.fold<List<int>>([], (a, b) => a..addAll(b));
  return utf8.decode(bytes);
}

void main() {
  group('PortForward', () {
    test('JSON round trip and tolerant parsing', () {
      const f = PortForward(
        label: 'db',
        localPort: 15432,
        remoteHost: 'db.internal',
        remotePort: 5432,
      );
      expect(PortForward.tryFromJson(f.toJson()), f);
      expect(PortForward.listFromJson([
        f.toJson(),
        {'localPort': 0, 'remotePort': 80}, // invalid port
        'junk',
        {'localPort': 8080, 'remotePort': 80}, // host defaults to localhost
      ]), [
        f,
        const PortForward(localPort: 8080, remotePort: 80),
      ]);
      expect(PortForward.listFromJson(null), isEmpty);
    });

    test('sync payload carries forwards, and omits them when empty', () {
      const f = PortForward(localPort: 8080, remotePort: 80);
      const p = HostPayload(
        label: 'x',
        hostname: 'x',
        port: 22,
        username: 'u',
        authMethod: AuthMethod.password,
        portForwards: [f],
      );
      expect(HostPayload.fromJson(p.toJson()).portForwards, [f]);
      const empty = HostPayload(
        label: 'x',
        hostname: 'x',
        port: 22,
        username: 'u',
        authMethod: AuthMethod.password,
      );
      expect(empty.toJson().containsKey('portForwards'), isFalse);
    });
  });

  group('HostService', () {
    late _MemRepo repo;
    late HostService service;
    setUp(() {
      repo = _MemRepo();
      service = HostService(repo, SecureVault(_MemStore()));
    });

    test('forwards are saved, kept on edit, and reach the request', () async {
      const f = PortForward(localPort: 8080, remotePort: 80);
      final host = await service.saveHost(
        label: 'web',
        hostname: 'web.example.com',
        port: 22,
        username: 'me',
        authMethod: AuthMethod.password,
        password: 'pw',
        portForwards: const [f],
      );
      // An edit that does not mention forwards keeps them.
      final edited = await service.saveHost(
        existing: host,
        label: 'web2',
        hostname: 'web.example.com',
        port: 22,
        username: 'me',
        authMethod: AuthMethod.password,
      );
      expect(edited.portForwards, [f]);
      final req = await service.buildRequest(edited);
      expect(req.forwards, [f]);
      expect(req.hostId, host.id);

      final updated = await service.setPortForwards(host.id, const []);
      expect(updated!.portForwards, isEmpty);
    });

    test('encrypted backup keeps forwards', () async {
      const f = PortForward(localPort: 8080, remotePort: 80, label: 'web');
      await service.saveHost(
        label: 'web',
        hostname: 'web.example.com',
        port: 22,
        username: 'me',
        authMethod: AuthMethod.password,
        password: 'pw',
        portForwards: const [f],
        persistentSession: true,
        production: true,
        startupCommand: 'cd /srv/app',
      );
      final backup = await service.exportEncrypted('pass');
      final repo2 = _MemRepo();
      await HostService(repo2, SecureVault(_MemStore()))
          .importEncrypted(backup, 'pass');
      final restored = repo2.hosts.values.single;
      expect(restored.portForwards, [f]);
      // The per-host switches come back too.
      expect(restored.persistentSession, isTrue);
      expect(restored.production, isTrue);
      expect(restored.startupCommand, 'cd /srv/app');
    });
  });

  group('ssh config LocalForward', () {
    test('parses the usual forms and skips socket paths', () {
      PortForward? p(String v) => SshConfigParser.parseLocalForward(v);
      expect(p('8080 localhost:80'),
          const PortForward(localPort: 8080, remotePort: 80));
      expect(p('127.0.0.1:15432 db.internal:5432'),
          const PortForward(
              localPort: 15432, remoteHost: 'db.internal', remotePort: 5432));
      expect(p('9000 [::1]:9000'),
          const PortForward(
              localPort: 9000, remoteHost: '::1', remotePort: 9000));
      expect(p('/tmp/sock /var/run/x.sock'), isNull);
      expect(p('8080'), isNull);
      expect(p('99999 host:80'), isNull);
    });

    test('every LocalForward of a block applies, and import keeps them',
        () async {
      final hosts = const SshConfigParser().parse('''
Host web
  HostName web.example.com
  LocalForward 8080 localhost:80
  LocalForward 8443 localhost:443
Host other
  HostName other.example.com
''');
      expect(hosts.first.localForwards, hasLength(2));
      expect(hosts.last.localForwards, isEmpty);

      final repo = _MemRepo();
      await importSshConfigHosts(
        HostService(repo, SecureVault(_MemStore())),
        all: hosts,
        chosen: {'web'},
        saved: const [],
      );
      expect(repo.hosts.values.single.portForwards.map((f) => f.localPort),
          [8080, 8443]);
    });
  });

  group('listenLocalForward', () {
    late ServerSocket echo;
    setUp(() async {
      // Stands in for the service on the server side.
      echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      echo.listen((s) => s.cast<List<int>>().pipe(s));
    });
    tearDown(() => echo.close());

    // Stands in for the SSH channel: a direct TCP connection.
    Future<SSHSocket> dial(String host, int port) =>
        SSHSocket.connect(host, port);

    test('carries data both ways and counts connections', () async {
      final local = await _freePort();
      var changes = 0;
      final listener = await listenLocalForward(
        PortForward(
          localPort: local,
          remoteHost: '127.0.0.1',
          remotePort: echo.port,
        ),
        dial,
        onChange: () => changes++,
      );
      expect(listener.port, local);
      expect(await _roundTrip(local, 'hello through the tunnel'),
          'hello through the tunnel');
      // A second connection, with a larger payload.
      final big = 'x' * 200000;
      expect(await _roundTrip(local, big), big);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(listener.connections, 0);
      expect(changes, greaterThanOrEqualTo(4)); // two opened, two closed
      await listener.close();

      // Closed: the port is free again.
      final again = await ServerSocket.bind(InternetAddress.loopbackIPv4, local);
      await again.close();
    });

    test('a port held by another program is reported plainly', () async {
      // A separate process, as in real life (inside one process Dart
      // refuses before the OS is asked; see the next test).
      final local = await _freePort();
      final holder = await Process.start('python3', [
        '-c',
        'import socket,time;s=socket.socket();'
            's.bind(("127.0.0.1",$local));s.listen();print("up",flush=True);'
            'time.sleep(30)',
      ]);
      addTearDown(holder.kill);
      await holder.stdout.first;
      expect(
        () => listenLocalForward(
          PortForward(localPort: local, remotePort: echo.port),
          dial,
        ),
        throwsA(
          isA<PortForwardException>().having(
            (e) => e.message,
            'message',
            contains('already in use'),
          ),
        ),
      );
    }, skip: Platform.isLinux ? false : 'uses python3 to hold the port');

    test('the same port forwarded by another tab says so', () async {
      final local = await _freePort();
      final first = await listenLocalForward(
        PortForward(localPort: local, remotePort: echo.port),
        dial,
      );
      addTearDown(first.close);
      expect(
        () => listenLocalForward(
          PortForward(localPort: local, remotePort: echo.port),
          dial,
        ),
        throwsA(
          isA<PortForwardException>().having(
            (e) => e.message,
            'message',
            contains('another tab'),
          ),
        ),
      );
    });

    test('a destination the server cannot reach drops that connection only',
        () async {
      final local = await _freePort();
      final dead = await _freePort();
      Object? reported;
      final listener = await listenLocalForward(
        PortForward(localPort: local, remoteHost: '127.0.0.1', remotePort: dead),
        dial,
        onConnectionError: (e) => reported = e,
      );
      addTearDown(listener.close);
      // The client sees its connection end (closed or reset), nothing more.
      try {
        expect(await _roundTrip(local, 'anyone?'), '');
      } on SocketException {
        // Reset: also fine.
      }
      expect(reported, isNotNull);
      // Still listening for the next try.
      final s = await Socket.connect(InternetAddress.loopbackIPv4, local);
      s.destroy();
    });

    test('binds the loopback address only', () async {
      final external = [
        for (final i in await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        ))
          ...i.addresses.where((a) => !a.isLoopback),
      ];
      if (external.isEmpty) return; // Nothing to try from.
      final local = await _freePort();
      final listener = await listenLocalForward(
        PortForward(localPort: local, remotePort: echo.port),
        dial,
      );
      addTearDown(listener.close);
      // Reachable on 127.0.0.1 ...
      (await Socket.connect(InternetAddress.loopbackIPv4, local)).destroy();
      // ... but not from the network.
      expect(
        () => Socket.connect(external.first, local,
            timeout: const Duration(seconds: 2)),
        throwsA(isA<SocketException>()),
      );
    });
  });
}
