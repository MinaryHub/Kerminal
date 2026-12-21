import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/host_service.dart';
import 'package:kerminal/application/ssh_config_import.dart';
import 'package:kerminal/data/crypto/host_codec.dart';
import 'package:kerminal/data/ssh/ssh_config_parser.dart';
import 'package:kerminal/data/vault/secure_vault.dart';
import 'package:kerminal/domain/entities/host.dart';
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

void main() {
  late _MemRepo repo;
  late HostService service;

  setUp(() {
    repo = _MemRepo();
    service = HostService(repo, SecureVault(_MemStore()));
  });

  Future<Host> add(String label, {String? jump, String pw = 'pw'}) =>
      service.saveHost(
        label: label,
        hostname: '$label.example.com',
        port: 22,
        username: 'me',
        authMethod: AuthMethod.password,
        password: pw,
        jumpHostId: jump,
      );

  group('HostService', () {
    test('buildRequest attaches the jump host with its own secret', () async {
      final bastion = await add('bastion', pw: 'bastion-pw');
      final db = await add('db', jump: bastion.id, pw: 'db-pw');
      final req = await service.buildRequest(db);
      expect(req.host, 'db.example.com');
      expect(req.password, 'db-pw');
      expect(req.jump!.host, 'bastion.example.com');
      expect(req.jump!.password, 'bastion-pw');
      expect(req.jump!.jump, isNull);
    });

    test('chains of jump hosts are followed', () async {
      final outer = await add('outer');
      final inner = await add('inner', jump: outer.id);
      final db = await add('db', jump: inner.id);
      final req = await service.buildRequest(db);
      expect(req.jump!.host, 'inner.example.com');
      expect(req.jump!.jump!.host, 'outer.example.com');
    });

    test('a missing jump host is a clear error, not a direct connect',
        () async {
      final bastion = await add('bastion');
      final db = await add('db', jump: bastion.id);
      await service.deleteHost(bastion);
      expect(
        () => service.buildRequest(db),
        throwsA(
          isA<JumpHostException>().having(
            (e) => e.message,
            'message',
            contains('not on this device'),
          ),
        ),
      );
    });

    test('refuses a jump host that would loop', () async {
      final a = await add('a');
      final b = await add('b', jump: a.id);
      // a -> b while b -> a.
      expect(
        () => service.saveHost(
          existing: a,
          label: 'a',
          hostname: 'a.example.com',
          port: 22,
          username: 'me',
          authMethod: AuthMethod.password,
          jumpHostId: b.id,
        ),
        throwsA(isA<JumpHostException>()),
      );
      // Itself.
      expect(
        () => service.saveHost(
          existing: a,
          label: 'a',
          hostname: 'a.example.com',
          port: 22,
          username: 'me',
          authMethod: AuthMethod.password,
          jumpHostId: a.id,
        ),
        throwsA(isA<JumpHostException>()),
      );
    });

    test('a loop that arrived from elsewhere fails cleanly on connect',
        () async {
      final a = await add('a');
      final b = await add('b', jump: a.id);
      // As if synced from an older device, bypassing saveHost's check.
      await repo.upsertHost(a.copyWith(jumpHostId: b.id));
      expect(
        () => service.buildRequest(b),
        throwsA(isA<JumpHostException>()),
      );
    });

    test('editing a host can clear its jump host', () async {
      final bastion = await add('bastion');
      final db = await add('db', jump: bastion.id);
      final edited = await service.saveHost(
        existing: db,
        label: 'db',
        hostname: 'db.example.com',
        port: 22,
        username: 'me',
        authMethod: AuthMethod.password,
      );
      expect(edited.jumpHostId, isNull);
    });

    test('hostsJumpingThrough lists the dependents', () async {
      final bastion = await add('bastion');
      await add('db', jump: bastion.id);
      await add('web');
      final deps = await service.hostsJumpingThrough(bastion.id);
      expect(deps.map((h) => h.label), ['db']);
    });

    test('sync payload carries the jump host both ways', () async {
      final bastion = await add('bastion');
      final db = await add('db', jump: bastion.id);
      final payload = await service.readPayload(db);
      expect(payload.jumpHostId, bastion.id);

      final json = HostPayload.fromJson(payload.toJson());
      await service.applyRemote('remote-id', json);
      expect(repo.hosts['remote-id']!.jumpHostId, bastion.id);
    });

    test('payload without a jump host encodes as before', () {
      const p = HostPayload(
        label: 'x',
        hostname: 'x',
        port: 22,
        username: 'u',
        authMethod: AuthMethod.password,
      );
      expect(p.toJson().containsKey('jumpHostId'), isFalse);
    });

    test('encrypted backup re-links jump hosts to the imported copies',
        () async {
      final bastion = await add('bastion');
      await add('db', jump: bastion.id);
      final backup = await service.exportEncrypted('pass');

      final repo2 = _MemRepo();
      final service2 = HostService(repo2, SecureVault(_MemStore()));
      await service2.importEncrypted(backup, 'pass');
      final hosts = repo2.hosts.values;
      final newBastion = hosts.firstWhere((h) => h.label == 'bastion');
      final newDb = hosts.firstWhere((h) => h.label == 'db');
      expect(newBastion.id, isNot(bastion.id));
      expect(newDb.jumpHostId, newBastion.id);
    });
  });

  group('ssh config import', () {
    const parser = SshConfigParser();

    test('resolveProxyJump: alias, saved server, new address, chain', () {
      final all = parser.parse('''
Host bastion
  HostName b.example.com
  User ops
Host db
  HostName 10.0.0.5
  ProxyJump bastion
Host web
  HostName 10.0.0.6
  ProxyJump ops@b.example.com
Host api
  HostName 10.0.0.7
  ProxyJump gw.example.com:2222
Host deep
  HostName 10.0.0.8
  ProxyJump a,b
Host plain
  HostName 10.0.0.9
  ProxyJump none
''');
      SshConfigHost entry(String alias) =>
          all.firstWhere((h) => h.alias == alias);
      expect(
        (resolveProxyJump(entry('db'), all, const []) as ConfigJump).alias,
        'bastion',
      );
      expect(
        (resolveProxyJump(entry('web'), all, const []) as ConfigJump).alias,
        'bastion',
        reason: 'an address matching an entry uses that entry',
      );
      final gw = resolveProxyJump(entry('api'), all, const []) as NewJump;
      expect((gw.host, gw.port, gw.user), ('gw.example.com', 2222, ''));
      expect(resolveProxyJump(entry('deep'), all, const []),
          isA<UnsupportedJump>());
      expect(resolveProxyJump(entry('plain'), all, const []), isNull);

      const saved = Host(
        id: 'saved-gw',
        label: 'Gateway',
        hostname: 'gw.example.com',
        port: 2222,
        username: 'me',
        authMethod: AuthMethod.password,
      );
      expect(
        (resolveProxyJump(entry('api'), all, const [saved]) as SavedJump)
            .host
            .id,
        'saved-gw',
      );
    });

    test('resolveProxyJump handles bracketed IPv6:port and bare IPv6', () {
      final all = parser.parse('''
Host v6port
  HostName 10.0.0.10
  ProxyJump ops@[2001:db8::1]:2222
Host v6bare
  HostName 10.0.0.11
  ProxyJump 2001:db8::abcd
Host v6bad
  HostName 10.0.0.12
  ProxyJump [2001:db8::1]:99999
''');
      SshConfigHost entry(String alias) =>
          all.firstWhere((h) => h.alias == alias);

      final withPort =
          resolveProxyJump(entry('v6port'), all, const []) as NewJump;
      expect(
        (withPort.host, withPort.port, withPort.user),
        ('2001:db8::1', 2222, 'ops'),
      );

      final bare = resolveProxyJump(entry('v6bare'), all, const []) as NewJump;
      expect((bare.host, bare.port, bare.user), ('2001:db8::abcd', 22, ''));

      expect(
        resolveProxyJump(entry('v6bad'), all, const []),
        isA<UnsupportedJump>(),
      );
    });

    test('import wires jumps, pulling in an unticked bastion', () async {
      final all = parser.parse('''
Host bastion
  HostName b.example.com
Host db
  HostName 10.0.0.5
  ProxyJump bastion
Host api
  HostName 10.0.0.7
  ProxyJump gw.example.com
''');
      final result = await importSshConfigHosts(
        service,
        all: all,
        chosen: {'db', 'api'},
        saved: const [],
      );
      expect(result.added, 4);
      expect(result.addedForJumps, 2);
      expect(result.unsupportedJumps, isEmpty);

      final hosts = repo.hosts.values.toList();
      Host byLabel(String l) => hosts.firstWhere((h) => h.label == l);
      expect(byLabel('db').jumpHostId, byLabel('bastion').id);
      expect(byLabel('api').jumpHostId, byLabel('gw.example.com').id);
      expect(byLabel('bastion').jumpHostId, isNull);
    });

    test('import reuses a bastion that is already saved', () async {
      final existing = await service.saveHost(
        label: 'My bastion',
        hostname: 'b.example.com',
        port: 22,
        username: '',
        authMethod: AuthMethod.password,
        password: 'pw',
      );
      final all = parser.parse('''
Host bastion
  HostName b.example.com
Host db
  HostName 10.0.0.5
  ProxyJump bastion
''');
      final result = await importSshConfigHosts(
        service,
        all: all,
        chosen: {'db'},
        saved: [existing],
      );
      expect(result.added, 1);
      final db = repo.hosts.values.firstWhere((h) => h.label == 'db');
      expect(db.jumpHostId, existing.id);
    });

    test('a loop in the file is broken, not followed forever', () async {
      final all = parser.parse('''
Host a
  ProxyJump b
Host b
  ProxyJump a
''');
      final result = await importSshConfigHosts(
        service,
        all: all,
        chosen: {'a', 'b'},
        saved: const [],
      );
      expect(result.added, 2);
      expect(result.unsupportedJumps, isNotEmpty);
    });
  });
}
