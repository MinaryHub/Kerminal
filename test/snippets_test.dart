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
}
