import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<ProviderContainer> _container([Map<String, Object> values = const {}]) async {
  SharedPreferences.setMockInitialValues(values);
  final prefs = await SharedPreferences.getInstance();
  return ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
  ]);
}

void main() {
  test('defaults to 300 and remembers a new width', () async {
    final c = await _container();
    addTearDown(c.dispose);
    expect(c.read(settingsProvider).sidebarWidth, 300);
    await c.read(settingsProvider.notifier).setSidebarWidth(420);

    final again = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(
        c.read(sharedPreferencesProvider),
      ),
    ]);
    addTearDown(again.dispose);
    expect(again.read(settingsProvider).sidebarWidth, 420);
  });

  test('widths are kept within the allowed range', () async {
    final c = await _container();
    addTearDown(c.dispose);
    final n = c.read(settingsProvider.notifier);
    await n.setSidebarWidth(10);
    expect(c.read(settingsProvider).sidebarWidth, AppSettings.minSidebarWidth);
    await n.setSidebarWidth(5000);
    expect(c.read(settingsProvider).sidebarWidth, AppSettings.maxSidebarWidth);
  });

  test('an out-of-range stored value is clamped on load', () async {
    final c = await _container({'settings.sidebarWidth': 9999.0});
    addTearDown(c.dispose);
    expect(c.read(settingsProvider).sidebarWidth, AppSettings.maxSidebarWidth);
  });
}
