import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/host_service.dart';
import 'package:kerminal/application/providers.dart';
import 'package:kerminal/application/ssh_terminal_controller.dart';
import 'package:kerminal/data/remote/host_sync_service.dart';
import 'package:kerminal/data/ssh/sftp_service.dart';
import 'package:kerminal/data/vault/secure_vault.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';
import 'package:kerminal/domain/repositories/host_repository.dart';
import 'package:kerminal/presentation/hosts/add_edit_host_page.dart';
import 'package:kerminal/presentation/terminal/remote_files_sheet.dart';
import 'package:kerminal/presentation/terminal/terminal_toolbar.dart';
import 'package:xterm/xterm.dart';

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
  Future<void> upsertHost(Host h) async => hosts[h.id] = h;
  @override
  Future<void> deleteHost(String id) async => hosts.remove(id);
  @override
  Future<Host?> getHost(String id) async => hosts[id];
  @override
  Future<List<Host>> getHosts() async => hosts.values.toList();
  @override
  Stream<List<Host>> watchHosts() => Stream.value(hosts.values.toList());
}

class _FakeHostSyncService implements HostSyncService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('TerminalToolbar modifiers across null & replaced onOutput', () {
    testWidgets('arming and disarming while onOutput is null cleans up cleanly',
        (tester) async {
      final terminal = Terminal();
      expect(terminal.onOutput, isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TerminalToolbar(terminal: terminal)),
        ),
      );

      // Tap Ctrl: off -> oneShot -> latched -> off.
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      expect(terminal.onOutput, isNotNull);

      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      expect(terminal.onOutput, isNull);
    });

    testWidgets(
        'replacing onOutput while Ctrl is latched never writes to the dead sink',
        (tester) async {
      final terminal = Terminal();
      final oldSink = <String>[];
      final liveSink = <String>[];
      terminal.onOutput = oldSink.add;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TerminalToolbar(terminal: terminal)),
        ),
      );

      // Tap Ctrl twice -> latched.
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      await tester.tap(find.text('Ctrl'));
      await tester.pump();

      // Simulate an external reconnect replacing terminal.onOutput.
      terminal.onOutput = liveSink.add;

      // Pressing ^C on the toolbar must deliver \x03 to liveSink, not oldSink!
      await tester.tap(find.text('^C'));
      await tester.pump();
      expect(oldSink, isEmpty);
      expect(liveSink, ['\x03']);

      // And because Ctrl was latched, soft-keyboard input must now also be
      // re-intercepted and converted on liveSink!
      terminal.onOutput!('c');
      expect(liveSink, ['\x03', '\x03']);
    });

    testWidgets('Alt modifier prefixes ESC and combines with Ctrl',
        (tester) async {
      final terminal = Terminal();
      final sent = <String>[];
      terminal.onOutput = sent.add;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TerminalToolbar(terminal: terminal)),
        ),
      );

      // One-shot Alt + soft-keyboard 'b' -> ESC b (backward-word).
      await tester.tap(find.text('Alt'));
      await tester.pump();
      terminal.onOutput!('b');
      await tester.pump();
      expect(sent, ['\x1bb']);

      // Next character is plain (one-shot spent).
      terminal.onOutput!('x');
      expect(sent, ['\x1bb', 'x']);

      // Ctrl + Alt together -> ESC + ^C.
      await tester.tap(find.text('Ctrl'));
      await tester.tap(find.text('Alt'));
      await tester.pump();
      terminal.onOutput!('c');
      await tester.pump();
      expect(sent.last, '\x1b\x03');
    });
  });

  group('SFTP browser helpers & reactive TransferControl', () {
    test('TransferControl.cancelled completes immediately on cancel()',
        () async {
      final control = TransferControl();
      expect(control.isCancelled, isFalse);
      var fired = false;
      control.cancelled.then((_) => fired = true);
      control.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(control.isCancelled, isTrue);
      expect(fired, isTrue);
    });

    test('validateRemoteEntryName blocks traversal and path separators', () {
      expect(validateRemoteEntryName(''), isNotNull);
      expect(validateRemoteEntryName('   '), isNotNull);
      expect(validateRemoteEntryName('.'), isNotNull);
      expect(validateRemoteEntryName('..'), isNotNull);
      expect(validateRemoteEntryName('../etc'), isNotNull);
      expect(validateRemoteEntryName('a/b'), isNotNull);
      expect(validateRemoteEntryName('.env'), isNull);
      expect(validateRemoteEntryName('로그_2026.txt'), isNull);
    });

    test('looksLikeBinaryBytes detects NUL bytes', () {
      expect(looksLikeBinaryBytes(Uint8List.fromList('hello\n'.codeUnits)),
          isFalse);
      expect(looksLikeBinaryBytes(Uint8List.fromList([0x7f, 0x45, 0x00, 0x46])),
          isTrue);
    });

    test('filterAndSortEntries handles dotfiles, search, and sort modes', () {
      final items = [
        RemoteEntry(
          name: '.bashrc',
          path: '/home/u/.bashrc',
          isDirectory: false,
          size: 500,
          modified: DateTime(2026, 1, 2),
        ),
        RemoteEntry(
          name: 'app.log',
          path: '/home/u/app.log',
          isDirectory: false,
          size: 2048,
          modified: DateTime(2026, 5, 1),
        ),
        RemoteEntry(
          name: 'notes.txt',
          path: '/home/u/notes.txt',
          isDirectory: false,
          size: 100,
          modified: DateTime(2026, 6, 1),
        ),
        const RemoteEntry(
          name: 'logs',
          path: '/home/u/logs',
          isDirectory: true,
          isSymbolicLink: true,
          linkTarget: '/var/log',
        ),
      ];

      expect(
        filterAndSortEntries(items, showHidden: false).map((e) => e.name),
        ['logs', 'app.log', 'notes.txt'],
      );
      expect(
        filterAndSortEntries(items, query: 'log').map((e) => e.name),
        ['logs', 'app.log'],
      );
      expect(
        filterAndSortEntries(items, showHidden: false, sort: RemoteSort.size)
            .map((e) => e.name),
        ['logs', 'app.log', 'notes.txt'],
      );
      expect(
        filterAndSortEntries(
          items,
          showHidden: false,
          sort: RemoteSort.modified,
        ).map((e) => e.name),
        ['logs', 'notes.txt', 'app.log'],
      );
    });
  });

  group('Scrollback export, Backup snippets & Sync state hygiene', () {
    test('SshTerminalController.exportScrollback joins wrapped rows cleanly',
        () {
      final controller = SshTerminalController();
      addTearDown(controller.dispose);
      controller.terminal.resize(10, 5);
      controller.terminal.write('0123456789abcdef\r\na\tb\r\n');
      expect(
        controller.exportScrollback(),
        '0123456789abcdef\na       b\n',
      );
    });

    test('encrypted backup carries snippets alongside hosts', () async {
      final repo1 = _MemRepo();
      final svc1 = HostService(repo1, SecureVault(_MemStore()));
      await svc1.saveHost(
        label: 'srv',
        hostname: '10.0.0.1',
        port: 22,
        username: 'ops',
        authMethod: AuthMethod.password,
      );
      final envelope = await svc1.exportEncrypted(
        'secret-pass',
        snippets: const [
          {'command': 'uptime', 'label': 'Check uptime'},
        ],
      );

      final repo2 = _MemRepo();
      final svc2 = HostService(repo2, SecureVault(_MemStore()));
      Object? recoveredSnippets;
      final count = await svc2.importEncrypted(
        envelope,
        'secret-pass',
        onSnippets: (raw) async => recoveredSnippets = raw,
      );
      expect(count, 1);
      expect(recoveredSnippets, [
        {'command': 'uptime', 'label': 'Check uptime'},
      ]);
    });

    test('sync state providers reset when hostSyncServiceProvider changes', () {
      var signedIn = true;
      final container = ProviderContainer(
        overrides: [
          hostSyncServiceProvider
              .overrideWith((ref) => signedIn ? _FakeHostSyncService() : null),
        ],
      );
      addTearDown(container.dispose);

      container.read(shareInfoProvider.notifier).set({
        'h1': const HostShareInfo(ownedByMe: false, ownerEmail: 'peer'),
      });
      container.read(pendingInvitationsProvider.notifier).set([
        const HostInvitation(
          hostId: 'h2',
          ownerEmail: 'peer',
          summary: 'srv',
        ),
      ]);
      container
          .read(syncStatusProvider.notifier)
          .set(const SyncStatus(error: 'network down'));

      expect(container.read(shareInfoProvider), isNotEmpty);
      expect(container.read(pendingInvitationsProvider), isNotEmpty);
      expect(container.read(syncStatusProvider).isHealthy, isFalse);

      // Transitioning hostSyncServiceProvider to null (as happens on sign-out
      // or lock) rebuilds and clears all three state holders.
      signedIn = false;
      container.invalidate(hostSyncServiceProvider);
      expect(container.read(shareInfoProvider), isEmpty);
      expect(container.read(pendingInvitationsProvider), isEmpty);
      expect(container.read(syncStatusProvider).isHealthy, isTrue);
    });

    testWidgets('AddEditHostPage prefills from a quick-connect request',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            hostsProvider.overrideWith((ref) => Stream.value(const <Host>[])),
          ],
          child: const MaterialApp(
            home: AddEditHostPage(
              prefill: SshConnectionRequest(
                host: '192.168.1.50',
                port: 2222,
                username: 'deploy',
                authKind: SshAuthKind.password,
                password: 'secret',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('192.168.1.50'), findsNWidgets(2)); // Name + Address
      expect(find.text('2222'), findsOneWidget);
      expect(find.text('deploy'), findsOneWidget);
    });
  });

  group('SftpService symlinks, staged uploads, and reactive cancellation', () {
    test(
        'list resolves directory symlinks while keeping broken symlinks, and delete unlinks directory symlinks',
        () async {
      final client = _FakeSftpClient()
        ..directories.addAll(['/srv', '/srv/releases', '/srv/releases/v2', '/srv/real_dir'])
        ..symlinks['/srv/current'] = '/srv/releases/v2'
        ..symlinks['/srv/broken'] = '/srv/missing'
        ..files['/srv/readme.txt'] = Uint8List.fromList(utf8.encode('hi'));
      final sftp = SftpService(client);

      final entries = await sftp.list('/srv');
      expect(
        entries.map((e) => e.name),
        ['current', 'real_dir', 'releases', 'broken', 'readme.txt'],
      );

      final current = entries.firstWhere((e) => e.name == 'current');
      expect(current.isDirectory, isTrue);
      expect(current.isSymbolicLink, isTrue);
      expect(current.linkTarget, '/srv/releases/v2');
      expect(current.size, isNull);

      final broken = entries.firstWhere((e) => e.name == 'broken');
      expect(broken.isDirectory, isFalse);
      expect(broken.isSymbolicLink, isTrue);
      expect(broken.linkTarget, '/srv/missing');

      // Deleting a symlink to a directory must call remove(), never rmdir().
      await sftp.delete(current);
      expect(client.removedFiles, ['/srv/current']);
      expect(client.removedDirs, isEmpty);

      // Deleting a real directory still calls rmdir().
      final realDir = entries.firstWhere((e) => e.name == 'real_dir');
      await sftp.delete(realDir);
      expect(client.removedDirs, ['/srv/real_dir']);
    });

    test(
        'staged writeFile atomically replaces on success and preserves existing file on cancel without unhandled errors',
        () async {
      final client = _FakeSftpClient()
        ..directories.add('/srv')
        ..files['/srv/config.yml'] =
            Uint8List.fromList(utf8.encode('original: true\n'));
      final sftp = SftpService(client);

      // 1) Cancelled upload with in-flight writes rejecting on close():
      // existing /srv/config.yml must remain intact and .part cleaned up.
      client.delayWritesUntilClosed = true;
      final control = TransferControl();
      final source = StreamController<Uint8List>();
      final uploadFuture = sftp.writeFile(
        '/srv/config.yml',
        source.stream,
        control: control,
      );
      source.add(Uint8List.fromList(List<int>.filled(64 * 1024, 0x41)));
      await Future<void>.delayed(Duration.zero);
      control.cancel();

      await expectLater(uploadFuture, throwsA(isA<TransferCancelled>()));
      await Future<void>.delayed(Duration.zero);
      await source.close();

      expect(
        utf8.decode(client.files['/srv/config.yml']!),
        'original: true\n',
      );
      expect(
        client.files.keys.where((k) => k.endsWith('.part')),
        isEmpty,
      );

      // 2) Completed upload atomically replaces /srv/config.yml.
      client.delayWritesUntilClosed = false;
      await sftp.writeFile(
        '/srv/config.yml',
        Stream.value(Uint8List.fromList(utf8.encode('updated: true\n'))),
      );
      expect(
        utf8.decode(client.files['/srv/config.yml']!),
        'updated: true\n',
      );
      expect(
        client.files.keys.where((k) => k.endsWith('.part')),
        isEmpty,
      );
    });

    test('readFile aborts immediately when cancelled on a stalled stream',
        () async {
      final client = _FakeSftpClient()
        ..directories.add('/srv')
        ..files['/srv/hang.bin'] = Uint8List(1024)
        ..stallReads = true;
      final sftp = SftpService(client);
      final control = TransferControl();

      final readFuture = sftp.readFile('/srv/hang.bin', control: control);
      await Future<void>.delayed(Duration.zero);
      control.cancel();

      await expectLater(readFuture, throwsA(isA<TransferCancelled>()));
    });
  });
}

class _FakeSftpClient implements SftpClient {
  static const int _dirMode = (1 << 14) | 0x1ed;
  static const int _fileMode = (1 << 15) | 0x1a4;
  static const int _linkMode = ((1 << 15) + (1 << 13)) | 0x1ff;

  final Map<String, Uint8List> files = {};
  final Set<String> directories = {};
  final Map<String, String> symlinks = {};
  final List<String> removedFiles = [];
  final List<String> removedDirs = [];
  bool stallReads = false;
  bool delayWritesUntilClosed = false;

  static String _parentOf(String p) {
    final idx = p.lastIndexOf('/');
    return idx <= 0 ? '/' : p.substring(0, idx);
  }

  static String _nameOf(String p) => p.substring(p.lastIndexOf('/') + 1);

  @override
  Future<List<SftpName>> listdir(String path) async {
    final out = <SftpName>[
      SftpName(
        filename: '.',
        longname: '.',
        attr: SftpFileAttrs(mode: const SftpFileMode.value(_dirMode)),
      ),
      SftpName(
        filename: '..',
        longname: '..',
        attr: SftpFileAttrs(mode: const SftpFileMode.value(_dirMode)),
      ),
    ];
    for (final d in directories) {
      if (d != path && _parentOf(d) == path) {
        out.add(SftpName(
          filename: _nameOf(d),
          longname: _nameOf(d),
          attr: SftpFileAttrs(mode: const SftpFileMode.value(_dirMode)),
        ));
      }
    }
    for (final e in symlinks.entries) {
      if (_parentOf(e.key) == path) {
        out.add(SftpName(
          filename: _nameOf(e.key),
          longname: _nameOf(e.key),
          attr: SftpFileAttrs(mode: const SftpFileMode.value(_linkMode)),
        ));
      }
    }
    for (final e in files.entries) {
      if (_parentOf(e.key) == path) {
        out.add(SftpName(
          filename: _nameOf(e.key),
          longname: _nameOf(e.key),
          attr: SftpFileAttrs(
            size: e.value.length,
            mode: const SftpFileMode.value(_fileMode),
          ),
        ));
      }
    }
    return out;
  }

  @override
  Future<String> readlink(String path) async {
    final target = symlinks[path];
    if (target == null) throw SftpStatusError(2, 'Not a link');
    return target;
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (!followLink && symlinks.containsKey(path)) {
      return SftpFileAttrs(mode: const SftpFileMode.value(_linkMode));
    }
    final resolved = followLink ? (symlinks[path] ?? path) : path;
    if (directories.contains(resolved)) {
      return SftpFileAttrs(mode: const SftpFileMode.value(_dirMode));
    }
    final bytes = files[resolved];
    if (bytes != null) {
      return SftpFileAttrs(
        size: bytes.length,
        mode: const SftpFileMode.value(_fileMode),
      );
    }
    throw SftpStatusError(2, 'No such file');
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    if (mode != SftpFileOpenMode.read) {
      files[path] = Uint8List(0);
      return _FakeSftpFile(this, path);
    }
    if (!files.containsKey(path)) {
      throw SftpStatusError(2, 'No such file');
    }
    return _FakeSftpFile(this, path);
  }

  @override
  Future<void> remove(String filename) async {
    files.remove(filename);
    symlinks.remove(filename);
    removedFiles.add(filename);
  }

  @override
  Future<void> rmdir(String dirname) async {
    if (symlinks.containsKey(dirname)) {
      throw SftpStatusError(4, 'Not a directory');
    }
    directories.remove(dirname);
    removedDirs.add(dirname);
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    final data = files.remove(oldPath);
    if (data == null) throw SftpStatusError(2, 'No such file');
    files[newPath] = data;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSftpFile implements SftpFile {
  _FakeSftpFile(this._client, this._path);

  final _FakeSftpClient _client;
  final String _path;
  bool _closed = false;
  final List<Completer<void>> _pendingWrites = [];

  @override
  bool get isClosed => _closed;

  @override
  Future<void> close() async {
    _closed = true;
    for (final c in _pendingWrites) {
      if (!c.isCompleted) {
        c.completeError(SftpStatusError(4, 'Closed while write in flight'));
      }
    }
    _pendingWrites.clear();
  }

  @override
  Future<SftpFileAttrs> stat() => _client.stat(_path);

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 16384,
    int maxPendingRequests = 64,
  }) {
    if (_client.stallReads) {
      return StreamController<Uint8List>().stream;
    }
    return Stream.value(_client.files[_path]!);
  }

  @override
  Future<void> writeBytes(Uint8List data, {int offset = 0}) async {
    if (_client.delayWritesUntilClosed) {
      final c = Completer<void>();
      _pendingWrites.add(c);
      return c.future;
    }
    final current = _client.files[_path] ?? Uint8List(0);
    final needed = offset + data.length;
    final next = Uint8List(needed > current.length ? needed : current.length);
    next.setRange(0, current.length, current);
    next.setRange(offset, offset + data.length, data);
    _client.files[_path] = next;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
