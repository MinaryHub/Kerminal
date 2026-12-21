import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:kerminal/application/providers.dart';
import 'package:kerminal/application/sessions.dart';
import 'package:kerminal/application/settings.dart';
import 'package:kerminal/application/ssh_terminal_controller.dart';
import 'package:kerminal/core/theme/app_theme.dart';
import 'package:kerminal/data/ssh/sftp_service.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';
import 'package:kerminal/presentation/connect/quick_connect_page.dart';
import 'package:kerminal/presentation/hosts/add_edit_host_page.dart';
import 'package:kerminal/presentation/hosts/host_list_view.dart';
import 'package:kerminal/presentation/terminal/remote_files_sheet.dart';
import 'package:kerminal/presentation/terminal/terminal_session_view.dart';
import 'package:kerminal/presentation/terminal/terminal_toolbar.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubSessions extends SessionsController {
  final List<SshConnectionRequest> opened = [];

  @override
  List<TerminalSession> build() => const [];

  @override
  String open(
    SshConnectionRequest request, {
    dynamic verifyHostKey,
    dynamic respondToPrompts,
    String? tmuxSession,
  }) {
    opened.add(request);
    final controller = SshTerminalController();
    final id = 's-${opened.length}';
    state = [
      ...state,
      TerminalSession(id: id, request: request, controller: controller),
    ];
    return id;
  }

  void seedOpenHost(String hostId, String label) {
    final controller = SshTerminalController();
    state = [
      ...state,
      TerminalSession(
        id: 'seeded-$hostId',
        request: SshConnectionRequest(
          hostId: hostId,
          label: label,
          host: '$hostId.example.com',
          port: 22,
          username: 'ops',
          authKind: SshAuthKind.password,
        ),
        controller: controller,
      ),
    ];
  }
}

class _FakeSftpClient implements SftpClient {
  static const int _dirMode = (1 << 14) | 0x1ed;
  static const int _fileMode = (1 << 15) | 0x1a4;

  final Map<String, Uint8List> files = {
    '/home/ops/app.conf': Uint8List.fromList(utf8.encode('line1\nline2\n')),
  };
  final Set<String> dirs = {'/', '/home', '/home/ops', '/etc', '/etc/nginx'};
  final List<String> listedPaths = [];

  @override
  Future<String> absolute(String path) async => path == '.' ? '/home/ops' : path;

  @override
  Future<List<SftpName>> listdir(String path) async {
    listedPaths.add(path);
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
    for (final e in files.entries) {
      final parent = e.key.substring(0, e.key.lastIndexOf('/'));
      if (parent == path) {
        final name = e.key.substring(e.key.lastIndexOf('/') + 1);
        out.add(SftpName(
          filename: name,
          longname: name,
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
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async =>
      _FakeSftpFile(this, path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSftpFile implements SftpFile {
  _FakeSftpFile(this._client, this._path);
  final _FakeSftpClient _client;
  final String _path;

  @override
  Future<void> close() async {}

  @override
  Future<SftpFileAttrs> stat() async => SftpFileAttrs(
        size: _client.files[_path]!.length,
        mode: const SftpFileMode.value((1 << 15) | 0x1a4),
      );

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 16384,
    int maxPendingRequests = 64,
  }) async* {
    yield _client.files[_path]!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Theme caching & desktop toolbar setting', () {
    test('AppTheme caches dark and light ThemeData instances', () {
      expect(identical(AppTheme.dark, AppTheme.dark), isTrue);
      expect(identical(AppTheme.light, AppTheme.light), isTrue);
    });

    test('showDesktopToolbar defaults to false and persists', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      );
      addTearDown(container.dispose);

      expect(container.read(settingsProvider).showDesktopToolbar, isFalse);
      await container.read(settingsProvider.notifier).setShowDesktopToolbar(true);
      expect(container.read(settingsProvider).showDesktopToolbar, isTrue);

      final container2 = ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      );
      addTearDown(container2.dispose);
      expect(container2.read(settingsProvider).showDesktopToolbar, isTrue);
    });
  });

  group('HostListView search, active session switching & O(1) jump label', () {
    testWidgets(
        'filters by group, clears with button/Esc, selects open tab, and shows jump host label',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final sessions = _StubSessions();
      int? selectedTab;

      const hosts = [
        Host(
          id: 'bastion',
          label: 'Bastion',
          hostname: 'bastion.example.com',
          port: 22,
          username: 'ops',
          authMethod: AuthMethod.sshKey,
          groupName: 'Infra',
        ),
        Host(
          id: 'db',
          label: 'Primary DB',
          hostname: '10.0.1.5',
          port: 5432,
          username: 'dbadmin',
          authMethod: AuthMethod.password,
          groupName: 'Data',
          jumpHostId: 'bastion',
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            hostsProvider.overrideWith((ref) => Stream.value(hosts)),
            sessionsProvider.overrideWith(() => sessions),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 300, // Narrow sidebar width: must not overflow!
                height: 700,
                child: HostListView(
                  navigateAfterConnect: false,
                  onSelectSession: (i) => selectedTab = i,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Seed an active tab for Bastion and verify open badge switches instead of re-dialling.
      sessions.seedOpenHost('bastion', 'Bastion');
      await tester.pump();
      expect(find.byTooltip('Connected'), findsOneWidget);
      await tester.tap(find.text('Bastion'));
      await tester.pump();
      expect(selectedTab, 0);

      // Jump host label rendered via O(1) map lookup.
      expect(find.textContaining('via Bastion'), findsOneWidget);

      // Filter by group name ("Data") shows Primary DB and hides Bastion.
      await tester.enterText(find.byType(TextField), 'data');
      await tester.pump();
      expect(find.text('Primary DB'), findsOneWidget);
      expect(find.text('Bastion'), findsNothing);

      // Clear button restores both.
      await tester.tap(find.byTooltip('Clear search'));
      await tester.pump();
      expect(find.text('Bastion'), findsOneWidget);
      expect(find.text('Primary DB'), findsOneWidget);

      // Esc clears search text.
      await tester.enterText(find.byType(TextField), 'infra');
      await tester.pump();
      expect(find.text('Primary DB'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.text('Primary DB'), findsOneWidget);

      // Arrow down twice + Enter activates Bastion (group Data precedes Infra -> index 1 -> tab 0).
      selectedTab = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(selectedTab, 0);
    });
  });

  group('Forms: AddEditHostPage ordering & QuickConnectPage UX', () {
    testWidgets('AddEditHostPage places Auth before Advanced options',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            hostsProvider.overrideWith((ref) => Stream.value(const <Host>[])),
          ],
          child: const MaterialApp(home: AddEditHostPage()),
        ),
      );
      await tester.pumpAndSettle();

      final authY = tester.getTopLeft(find.text('Password')).dy;
      final advancedY = tester.getTopLeft(find.text('Advanced options')).dy;
      final jumpY = tester.getTopLeft(find.text('Direct (no jump host)')).dy;
      final forwardsY = tester.getTopLeft(find.text('Port forwarding')).dy;

      expect(authY, lessThan(advancedY));
      expect(advancedY, lessThan(jumpY));
      expect(advancedY, lessThan(forwardsY));
    });

    testWidgets(
        'QuickConnectPage shows Load key file and submits on Enter in password field',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final sessions = _StubSessions();
      final router = GoRouter(
        initialLocation: '/connect',
        routes: [
          GoRoute(
            path: '/connect',
            name: 'connect',
            builder: (_, _) => const QuickConnectPage(),
          ),
          GoRoute(
            path: '/terminal',
            name: 'terminal',
            builder: (_, _) => const Scaffold(body: Text('Terminal Opened')),
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            sessionsProvider.overrideWith(() => sessions),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to SSH Key and verify Load key file… is present.
      await tester.tap(find.text('SSH Key'));
      await tester.pump();
      expect(find.text('Load key file…'), findsOneWidget);

      // Switch back to Password, fill address, press Enter on password.
      await tester.tap(find.text('Password'));
      await tester.pump();
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), '10.0.0.99');
      await tester.enterText(fields.at(3), 'secret');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(find.text('Terminal Opened'), findsOneWidget);
      expect(sessions.opened.single.host, '10.0.0.99');
    });
  });

  group('TerminalSessionView toolbar visibility & debounced search', () {
    testWidgets('hides TerminalToolbar on desktop by default and shows on mobile',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final controller = SshTerminalController();
      addTearDown(controller.dispose);

      final session = TerminalSession(
        id: 't1',
        request: const SshConnectionRequest(
          host: 'server.example.com',
          port: 22,
          username: 'ops',
          authKind: SshAuthKind.password,
        ),
        controller: controller,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            home: Scaffold(body: TerminalSessionView(session: session, active: true)),
          ),
        ),
      );
      await tester.pump();

      // Desktop (Linux): toolbar hidden by default, Snippets promoted to header.
      expect(find.byType(TerminalToolbar), findsNothing);
      expect(find.byTooltip('Saved commands'), findsOneWidget);

      // Toggle on via header menu.
      await tester.tap(find.byTooltip('Session actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show key toolbar'));
      await tester.pumpAndSettle();
      expect(find.byType(TerminalToolbar), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('always shows TerminalToolbar on mobile', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final controller = SshTerminalController();
      addTearDown(controller.dispose);

      final session = TerminalSession(
        id: 't2',
        request: const SshConnectionRequest(
          host: 'server.example.com',
          port: 22,
          username: 'ops',
          authKind: SshAuthKind.password,
        ),
        controller: controller,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            home: Scaffold(
              body: TerminalSessionView(
                session: session,
                active: true,
                compact: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(TerminalToolbar), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('debounces search on buffers > 500 lines and cleans up timers',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final controller = SshTerminalController();
      addTearDown(controller.dispose);

      controller.terminal.write(
        [for (var i = 0; i < 650; i++) 'row $i ${i == 600 ? 'NEEDLE' : 'ok'}']
            .join('\r\n'),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            home: Scaffold(
              body: TerminalSessionView(
                session: TerminalSession(
                  id: 't3',
                  request: const SshConnectionRequest(
                    host: 'server.example.com',
                    port: 22,
                    username: 'ops',
                    authKind: SshAuthKind.password,
                  ),
                  controller: controller,
                ),
                active: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'needle');
      await tester.pump();
      // Debounced: not yet executed on the synchronous frame.
      expect(find.text('1/1'), findsNothing);

      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('1/1'), findsOneWidget);
    });
  });

  group('SFTP Go to path, quick preview & debounced editor line count', () {
    testWidgets(
        'Go to path navigates directly, quick preview opens viewer, and editor updates line count cleanly',
        (tester) async {
      final client = _FakeSftpClient();
      final sftp = SftpService(client);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    showRemoteFiles(context, sftp: sftp, title: 'srv'),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // Quick preview button visible directly on the row.
      expect(find.byTooltip('View / edit text'), findsOneWidget);
      expect(find.byTooltip('Go to path…'), findsOneWidget);

      // Open viewer -> edit -> check debounced line count -> discard & close.
      await tester.tap(find.byTooltip('View / edit text'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.text('/home/ops/app.conf · 3 lines'), findsOneWidget);

      await tester.tap(find.byTooltip('Edit file'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'a\nb\nc\nd\n');
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('/home/ops/app.conf · 5 lines'), findsOneWidget);

      // Close viewer cleanly (confirm discard dialog).
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();

      // Go to path… navigates straight to /etc/nginx.
      await tester.tap(find.byTooltip('Go to path…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '/etc/nginx');
      await tester.tap(find.widgetWithText(FilledButton, 'Go'));
      await tester.pumpAndSettle();
      expect(client.listedPaths, contains('/etc/nginx'));
    });
  });
}
