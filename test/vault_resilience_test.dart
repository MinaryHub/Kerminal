import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/known_hosts.dart';
import 'package:kerminal/data/crypto/backup_crypto.dart';
import 'package:kerminal/data/vault/file_secret_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('BackupCrypto.decrypt rejects hostile envelopes', () {
    test('an absurd iteration count is refused instead of run', () {
      // Left unchecked this hangs the app: PBKDF2 would run the claimed number
      // of rounds before failing.
      final envelope = BackupCrypto.encrypt('{"hosts":[]}', 'pw')
          .replaceFirst('"iterations":120000', '"iterations":2000000000');
      expect(
        () => BackupCrypto.decrypt(envelope, 'pw'),
        throwsA(isA<FormatException>()),
      );
    });

    test('a zero iteration count is refused', () {
      final envelope = BackupCrypto.encrypt('{"hosts":[]}', 'pw')
          .replaceFirst('"iterations":120000', '"iterations":0');
      expect(
        () => BackupCrypto.decrypt(envelope, 'pw'),
        throwsA(isA<FormatException>()),
      );
    });

    test('an unknown cipher is refused rather than silently misread', () {
      final envelope = BackupCrypto.encrypt('{"hosts":[]}', 'pw')
          .replaceFirst('"cipher":"aes-256-gcm"', '"cipher":"rot13"');
      expect(
        () => BackupCrypto.decrypt(envelope, 'pw'),
        throwsA(isA<FormatException>()),
      );
    });

    test('a well-formed envelope still round-trips', () {
      final envelope = BackupCrypto.encrypt('{"hosts":[]}', 'pw');
      expect(BackupCrypto.decrypt(envelope, 'pw'), '{"hosts":[]}');
    });
  });

  group('KnownHostsService survives a damaged store', () {
    test('corrupt JSON reads as "no known hosts", not an exception', () async {
      // Throwing here would propagate through the host-key verifier and make
      // connecting to anything impossible.
      SharedPreferences.setMockInitialValues({'known_hosts': 'not json at all'});
      final service = KnownHostsService(await SharedPreferences.getInstance());

      expect(service.fingerprintFor('example.com', 22), isNull);
      expect(
        service.check('example.com', 22, 'SHA256:abc'),
        HostKeyStatus.unknown,
      );
    });

    test('non-string entries are dropped, valid ones kept', () async {
      SharedPreferences.setMockInitialValues({
        'known_hosts': '{"a:22":"SHA256:aaa","b:22":42}',
      });
      final service = KnownHostsService(await SharedPreferences.getInstance());

      expect(service.check('a', 22, 'SHA256:aaa'), HostKeyStatus.matched);
      expect(service.check('b', 22, 'SHA256:bbb'), HostKeyStatus.unknown);
    });

    test('trust still works after recovering from a corrupt store', () async {
      SharedPreferences.setMockInitialValues({'known_hosts': '['});
      final service = KnownHostsService(await SharedPreferences.getInstance());

      await service.trust('example.com', 22, 'SHA256:xyz');
      expect(
        service.check('example.com', 22, 'SHA256:xyz'),
        HostKeyStatus.matched,
      );
    });
  });

  group('FileSecretStore resilience', () {
    test('persists secrets atomically across restarts without leaving .tmp',
        () async {
      final dir = await Directory.systemTemp.createTemp('kerminal-vault-');
      addTearDown(() => dir.delete(recursive: true));

      final store1 = FileSecretStore(directoryProvider: () async => dir);
      await Future.wait([
        store1.write('cred:1/password', 's1'),
        store1.write('cred:2/password', 's2'),
      ]);
      expect(await File(p.join(dir.path, 'vault.enc.tmp')).exists(), isFalse);

      final store2 = FileSecretStore(directoryProvider: () async => dir);
      expect(await store2.read('cred:1/password'), 's1');
      expect(await store2.read('cred:2/password'), 's2');
    });

    test('recovers from a truncated vault.key while preserving originals',
        () async {
      final dir = await Directory.systemTemp.createTemp('kerminal-vault-key-');
      addTearDown(() => dir.delete(recursive: true));

      final store1 = FileSecretStore(directoryProvider: () async => dir);
      await store1.write('cred:1/password', 'secret');

      // Simulate a damaged 0-byte or non-32-byte vault.key after disk trouble.
      await File(p.join(dir.path, 'vault.key')).writeAsString('short');

      final store2 = FileSecretStore(directoryProvider: () async => dir);
      expect(await store2.read('cred:1/password'), isNull);
      expect(
        await File(p.join(dir.path, 'vault.key.unreadable')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(dir.path, 'vault.enc.unreadable')).exists(),
        isTrue,
      );

      // Subsequent writes work normally with the new 32-byte key.
      await store2.write('cred:1/password', 'fresh');
      final store3 = FileSecretStore(directoryProvider: () async => dir);
      expect(await store3.read('cred:1/password'), 'fresh');
    });

    test('a failed write does not poison subsequent writes in the queue',
        () async {
      final dir = await Directory.systemTemp.createTemp('kerminal-vault-q-');
      addTearDown(() async {
        await Process.run('chmod', ['700', dir.path]);
        await dir.delete(recursive: true);
      });

      final store = FileSecretStore(directoryProvider: () async => dir);
      await store.write('cred:a', 'ok');

      // Block creating vault.enc.tmp temporarily -> write fails.
      final blockingDir = Directory(p.join(dir.path, 'vault.enc.tmp'));
      await blockingDir.create();
      await expectLater(
        store.write('cred:b', 'fail-once'),
        throwsA(isA<FileSystemException>()),
      );

      // Remove the blocker -> queue must still function for subsequent writes!
      await blockingDir.delete();
      await store.write('cred:c', 'recovered');

      final reloaded = FileSecretStore(directoryProvider: () async => dir);
      expect(await reloaded.read('cred:c'), 'recovered');
    });
  });
}
