import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/data/local/app_database.dart';
import 'package:kerminal/data/repositories/drift_host_repository.dart';

void main() {
  test('a version 1 database upgrades and keeps its hosts', () async {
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

    await repo.upsertHost(before.copyWith(jumpHostId: 'bastion'));
    expect((await repo.getHost('h1'))!.jumpHostId, 'bastion');

    final version = await db
        .customSelect('PRAGMA user_version')
        .map((r) => r.read<int>('user_version'))
        .getSingle();
    expect(version, 2);
  });
}
