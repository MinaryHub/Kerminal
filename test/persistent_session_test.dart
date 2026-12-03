import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/sessions.dart';
import 'package:kerminal/application/settings.dart';
import 'package:kerminal/data/crypto/host_codec.dart';
import 'package:kerminal/data/ssh/tmux.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';
import 'package:kerminal/presentation/terminal/session_palette.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Nothing listens on port 1, so connecting fails at once without a network.
SshConnectionRequest _req({
  String host = '127.0.0.1',
  String user = 'me',
  bool persistent = true,
  String? hostId = 'h1',
}) =>
    SshConnectionRequest(
      host: host,
      port: 1,
      username: user,
      authKind: SshAuthKind.password,
      password: 'x',
      hostId: hostId,
      persistentSession: persistent,
    );

Future<ProviderContainer> _container([
  Map<String, Object> values = const {},
]) async {
  SharedPreferences.setMockInitialValues(values);
  final prefs = await SharedPreferences.getInstance();
  return ProviderContainer(
    overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('tmuxAttachCommand', () {
    test('attaches or creates the named session, with a plain-shell '
        'fallback', () {
      final cmd = tmuxAttachCommand('kerminal-2');
      expect(cmd, startsWith("sh -c '"));
      expect(cmd, endsWith("'"));
      expect(cmd, contains('new-session -A -s kerminal-2'));
      expect(cmd, contains('-u new-session'));
      expect(cmd, contains('/opt/homebrew/bin/tmux'));
      expect(cmd, contains(r'exec "${SHELL:-/bin/sh}" -l'));
      // Only one pair of single quotes: the script itself has none, so the
      // outer quoting cannot be broken.
      expect("'".allMatches(cmd).length, 2);
    });

    test('refuses names that would need quoting', () {
      for (final bad in ['', 'a b', "x'y", r'$(rm)', 'a;b', 'é', 'x' * 65]) {
        expect(() => tmuxAttachCommand(bad), throwsArgumentError, reason: bad);
      }
      expect(isValidTmuxName('kerminal_dev-3'), isTrue);
    });

    test('slot names', () {
      expect(tmuxSessionName(1), 'kerminal');
      expect(tmuxSessionName(2), 'kerminal-2');
      expect(tmuxSessionName(10), 'kerminal-10');
    });
  });

  group('tab tmux sessions', () {
    test('each tab to the same server gets its own, lowest free name', () async {
      final c = await _container();
      addTearDown(c.dispose);
      final sessions = c.read(sessionsProvider.notifier);

      final a = sessions.open(_req());
      final b = sessions.open(_req());
      // Another account on the same machine has its own tmux server.
      sessions.open(_req(user: 'other'));
      // A host without the option runs a plain shell.
      sessions.open(_req(persistent: false));

      List<String?> names() =>
          [for (final s in c.read(sessionsProvider)) s.request.tmuxSession];
      expect(names(), ['kerminal', 'kerminal-2', 'kerminal', null]);

      // Closing the first frees its name for the next tab, which then picks
      // the shell left running there.
      sessions.close(a);
      sessions.open(_req());
      expect(names(), ['kerminal-2', 'kerminal', null, 'kerminal']);
      expect(b, isNotEmpty);
    });

    test('a duplicated tab does not share its original\'s session', () async {
      final c = await _container();
      addTearDown(c.dispose);
      final sessions = c.read(sessionsProvider.notifier);
      sessions.open(_req());
      final original = c.read(sessionsProvider).single.request;
      expect(original.tmuxSession, 'kerminal');
      sessions.open(original);
      expect(c.read(sessionsProvider).last.request.tmuxSession, 'kerminal-2');
    });

    test('a preferred name is used when free, otherwise the next one',
        () async {
      final c = await _container();
      addTearDown(c.dispose);
      final sessions = c.read(sessionsProvider.notifier);
      sessions.open(_req(), tmuxSession: 'kerminal-3');
      sessions.open(_req(), tmuxSession: 'kerminal-3');
      sessions.open(_req(), tmuxSession: 'bad name');
      expect(
        [for (final s in c.read(sessionsProvider)) s.request.tmuxSession],
        ['kerminal-3', 'kerminal', 'kerminal-2'],
      );
    });
  });

  group('remembered tabs', () {
    test('saved hosts are remembered with their tmux session; quick '
        'connects are not', () async {
      final c = await _container();
      addTearDown(c.dispose);
      final sessions = c.read(sessionsProvider.notifier);
      sessions.open(_req(hostId: 'h1'));
      final plain = sessions.open(_req(hostId: 'h2', persistent: false));
      sessions.open(_req(hostId: null));

      final prefs = c.read(sharedPreferencesProvider);
      final again = ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      );
      addTearDown(again.dispose);
      var saved = again.read(sessionsProvider.notifier).savedTabs();
      expect([for (final t in saved) (t.hostId, t.tmuxSession)], [
        ('h1', 'kerminal'),
        ('h2', null),
      ]);

      sessions.close(plain);
      saved = again.read(sessionsProvider.notifier).savedTabs();
      expect([for (final t in saved) t.hostId], ['h1']);
    });

    test('a damaged value restores nothing instead of failing', () async {
      final c = await _container({SessionsController.kOpenTabs: '{oops'});
      addTearDown(c.dispose);
      expect(c.read(sessionsProvider.notifier).savedTabs(), isEmpty);

      final d = await _container({
        SessionsController.kOpenTabs:
            '[{"hostId":"h1","tmux":"x;rm -rf /"},{"nope":1},"str"]',
      });
      addTearDown(d.dispose);
      final saved = d.read(sessionsProvider.notifier).savedTabs();
      expect(saved.single.hostId, 'h1');
      // An unusable name is dropped, never put into a command.
      expect(saved.single.tmuxSession, isNull);
    });

    test('reopen setting defaults on and persists', () async {
      final c = await _container();
      addTearDown(c.dispose);
      expect(c.read(settingsProvider).reopenTabs, isTrue);
      await c.read(settingsProvider.notifier).setReopenTabs(false);
      final again = ProviderContainer(
        overrides: [
          sharedPreferencesProvider
              .overrideWithValue(c.read(sharedPreferencesProvider)),
        ],
      );
      addTearDown(again.dispose);
      expect(again.read(settingsProvider).reopenTabs, isFalse);
    });
  });

  test('production is marked red and travels through sync', () {
    const prod = HostPayload(
      label: 'db',
      hostname: 'db',
      port: 22,
      username: 'u',
      authMethod: AuthMethod.password,
      production: true,
    );
    expect(HostPayload.fromJson(prod.toJson()).production, isTrue);
    const plain = HostPayload(
      label: 'a',
      hostname: 'a',
      port: 22,
      username: 'u',
      authMethod: AuthMethod.password,
    );
    expect(plain.toJson().containsKey('production'), isFalse);

    final req = _req();
    expect(sessionAccentFor(req, 0), sessionAccent(0));
    final prodReq = SshConnectionRequest(
      host: 'db',
      port: 22,
      username: 'u',
      authKind: SshAuthKind.password,
      production: true,
    );
    expect(sessionAccentFor(prodReq, 3), kProductionRed);
    // Kept when a tab gets its tmux session.
    expect(prodReq.withTmuxSession('kerminal').production, isTrue);
    expect(kSessionPalette, isNot(contains(kProductionRed)));
  });

  test('the option travels with the host through sync', () {
    const on = HostPayload(
      label: 'a',
      hostname: 'a',
      port: 22,
      username: 'u',
      authMethod: AuthMethod.password,
      persistentSession: true,
    );
    expect(HostPayload.fromJson(on.toJson()).persistentSession, isTrue);
    const off = HostPayload(
      label: 'a',
      hostname: 'a',
      port: 22,
      username: 'u',
      authMethod: AuthMethod.password,
    );
    // Off is left out, so hosts without it encrypt exactly as before.
    expect(off.toJson().containsKey('persistentSession'), isFalse);
    expect(HostPayload.fromJson(off.toJson()).persistentSession, isFalse);
  });
}
