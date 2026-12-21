import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/settings.dart';
import 'package:kerminal/application/snippets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<ProviderContainer> _container([Map<String, Object> values = const {}]) async {
  SharedPreferences.setMockInitialValues(values);
  final prefs = await SharedPreferences.getInstance();
  return ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
  ]);
}

void main() {
  test('add puts the newest first, persists, and rejects duplicates', () async {
    final c = await _container();
    addTearDown(c.dispose);
    final n = c.read(snippetsProvider.notifier);
    expect(await n.add('ls -la'), isTrue);
    expect(await n.add('df -h'), isTrue);
    expect(await n.add('ls -la'), isFalse);
    expect(c.read(snippetsProvider), ['df -h', 'ls -la']);

    final again = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(
        c.read(sharedPreferencesProvider),
      ),
    ]);
    addTearDown(again.dispose);
    expect(again.read(snippetsProvider), ['df -h', 'ls -la']);
  });

  test('a trailing newline is dropped so inserting never runs the command',
      () async {
    final c = await _container();
    addTearDown(c.dispose);
    await c.read(snippetsProvider.notifier).add('uptime\n');
    expect(c.read(snippetsProvider), ['uptime']);
  });

  test('blank commands are ignored', () async {
    final c = await _container();
    addTearDown(c.dispose);
    expect(await c.read(snippetsProvider.notifier).add('   \n'), isFalse);
    expect(c.read(snippetsProvider), isEmpty);
  });

  test('markUsed moves a command to the top; remove and replace work',
      () async {
    final c = await _container();
    addTearDown(c.dispose);
    final n = c.read(snippetsProvider.notifier);
    await n.add('a');
    await n.add('b');
    await n.add('c'); // c, b, a
    await n.markUsed(2); // a, c, b
    expect(c.read(snippetsProvider), ['a', 'c', 'b']);
    await n.replace(1, 'C');
    await n.remove(2);
    expect(c.read(snippetsProvider), ['a', 'C']);
  });

  test('a corrupt stored value starts empty', () async {
    final c = await _container({'terminal.snippets': 'oops'});
    addTearDown(c.dispose);
    expect(c.read(snippetsProvider), isEmpty);
  });

  test('replace deduplicates when edited to match another saved command',
      () async {
    final c = await _container();
    addTearDown(c.dispose);
    final n = c.read(snippetsProvider.notifier);
    await n.add('cmd-1', label: 'First');
    await n.add('cmd-2', label: 'Second'); // ['cmd-2', 'cmd-1']
    await n.replace(0, 'cmd-1', label: 'Merged');
    expect(c.read(snippetsProvider), ['cmd-1']);
    expect(n.labelFor('cmd-1'), 'Merged');
  });

  test('extracts and fills {{var}} and {{var=default}} placeholders', () {
    const tpl =
        'docker logs -f --tail {{lines=100}} {{service}} && echo {{service}}';
    final vars = extractSnippetVariables(tpl);
    expect(vars.map((v) => (v.name, v.defaultValue)).toList(), [
      ('lines', '100'),
      ('service', ''),
    ]);
    expect(
      fillSnippetVariables(tpl, {'service': 'api'}),
      'docker logs -f --tail 100 api && echo api',
    );
    expect(
      fillSnippetVariables(tpl, {'lines': '50', 'service': 'web'}),
      'docker logs -f --tail 50 web && echo web',
    );
  });

  test('exportJson and importJson round-trip commands and labels', () async {
    final src = await _container();
    addTearDown(src.dispose);
    final srcN = src.read(snippetsProvider.notifier);
    await srcN.add('systemctl status nginx', label: 'Nginx status');
    await srcN.add('df -h');
    final exported = srcN.exportJson();

    final dst = await _container();
    addTearDown(dst.dispose);
    final dstN = dst.read(snippetsProvider.notifier);
    await dstN.add('df -h');
    final added = await dstN.importJson(exported);
    expect(added, 1);
    expect(dst.read(snippetsProvider), ['df -h', 'systemctl status nginx']);
    expect(dstN.labelFor('systemctl status nginx'), 'Nginx status');
  });
}
