import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/data/local/app_database.dart';
import 'package:kerminal/data/repositories/drift_host_repository.dart';
import 'package:kerminal/domain/entities/port_forward.dart';

void main() {
  test('a version 1 database upgrades to 6 and keeps its hosts', () async {
    // The schema exactly as version 1 created it, with one saved host.
    final executor = NativeDatabase.memory(
      setup: (db) {
        db.execute('''
          CREATE TABLE hosts (
            id TEXT NOT NULL, label TEXT NOT NULL, hostname TEXT NOT NULL,
            port INTEGER NOT NULL DEFAULT 22, username TEXT NOT NULL,
            auth_method INTEGER NOT NULL DEFAULT 0, group_name TEXT NULL,
            credential_id TEXT NULL, PRIMARY KEY (id));
        ''');
        db.execute(
          "INSERT INTO hosts (id, label, hostname, port, username) "
          "VALUES ('h1', 'web', 'web.example.com', 22, 'me');",
        );
        db.userVersion = 1;
      },
    );
    final db = AppDatabase(executor);
    addTearDown(db.close);
    final repo = DriftHostRepository(db);

    final before = await repo.getHost('h1');
    expect(before!.label, 'web');
    expect(before.jumpHostId, isNull);

    expect(before.portForwards, isEmpty);
    expect(before.persistentSession, isFalse);
    expect(before.production, isFalse);
    expect(before.startupCommand, isEmpty);

    const fwd = PortForward(localPort: 15432, remotePort: 5432);
    await repo.upsertHost(
      before.copyWith(
        jumpHostId: 'bastion',
        portForwards: [fwd],
        persistentSession: true,
        production: true,
        startupCommand: 'cd /srv',
      ),
    );
    final after = (await repo.getHost('h1'))!;
    expect(after.jumpHostId, 'bastion');
    expect(after.portForwards, [fwd]);
    expect(after.persistentSession, isTrue);
    expect(after.production, isTrue);
    expect(after.startupCommand, 'cd /srv');

    final version = await db
        .customSelect('PRAGMA user_version')
        .map((r) => r.read<int>('user_version'))
        .getSingle();
    expect(version, 6);
  });
}
