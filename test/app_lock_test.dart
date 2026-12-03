import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/app_lock.dart';
import 'package:kerminal/application/settings.dart';
import 'package:kerminal/data/platform/device_auth.dart';
import 'package:kerminal/presentation/lock/app_lock_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuth implements DeviceAuth {
  bool available = true;
  DeviceAuthResult next = DeviceAuthResult.success;
  int asked = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<DeviceAuthResult> authenticate(String reason) async {
    asked++;
    return next;
  }
}

Future<(ProviderContainer, _FakeAuth)> _container({
  bool appLock = false,
  int? lockAfterSeconds,
}) async {
  SharedPreferences.setMockInitialValues({
    if (appLock) 'settings.appLock': true,
    'settings.lockAfterSeconds': ?lockAfterSeconds,
  });
  final prefs = await SharedPreferences.getInstance();
  final auth = _FakeAuth();
  final c = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      deviceAuthProvider.overrideWithValue(auth),
    ],
  );
  addTearDown(c.dispose);
  return (c, auth);
}

void main() {
  group('AppLockController', () {
    test('off by default: never locked', () async {
      final (c, _) = await _container();
      final lock = c.read(appLockProvider.notifier);
      expect(c.read(appLockProvider).locked, isFalse);
      lock.wentToBackground();
      lock.cameBack();
      expect(c.read(appLockProvider).locked, isFalse);
    });

    test('on: locked at start, opens after the device check', () async {
      final (c, auth) = await _container(appLock: true);
      expect(c.read(appLockProvider).locked, isTrue);

      auth.next = DeviceAuthResult.failed;
      await c.read(appLockProvider.notifier).unlock();
      expect(c.read(appLockProvider).locked, isTrue, reason: 'cancelled');

      auth.next = DeviceAuthResult.success;
      await c.read(appLockProvider.notifier).unlock();
      expect(c.read(appLockProvider).locked, isFalse);
      expect(auth.asked, 2);
    });

    test('locks again only after being away for the chosen time', () async {
      final (c, auth) = await _container(appLock: true);
      final lock = c.read(appLockProvider.notifier);
      await lock.unlock();
      var t = DateTime(2026, 1, 1, 12);
      lock.now = () => t;

      lock.wentToBackground();
      t = t.add(const Duration(seconds: 30));
      lock.cameBack();
      expect(c.read(appLockProvider).locked, isFalse, reason: '30s < 1 min');

      lock.wentToBackground();
      t = t.add(const Duration(minutes: 1));
      lock.cameBack();
      expect(c.read(appLockProvider).locked, isTrue);
      expect(auth.asked, 1);
    });

    test('"Immediately" locks on any return', () async {
      final (c, _) = await _container(appLock: true, lockAfterSeconds: 0);
      final lock = c.read(appLockProvider.notifier);
      await lock.unlock();
      lock.wentToBackground();
      lock.cameBack();
      expect(c.read(appLockProvider).locked, isTrue);
    });

    test('coming back without having left does not lock', () async {
      final (c, _) = await _container(appLock: true, lockAfterSeconds: 0);
      final lock = c.read(appLockProvider.notifier);
      await lock.unlock();
      // e.g. resumed after a dialog or the device prompt (inactive only).
      lock.cameBack();
      expect(c.read(appLockProvider).locked, isFalse);
    });

    test('a removed device lock turns app lock off instead of shutting the '
        'owner out', () async {
      final (c, auth) = await _container(appLock: true);
      auth.next = DeviceAuthResult.unavailable;
      await c.read(appLockProvider.notifier).unlock();
      expect(c.read(appLockProvider).locked, isFalse);
      expect(c.read(appLockProvider).message, contains('turned off'));
      expect(c.read(settingsProvider).appLock, isFalse);
    });

    test('turning it on needs a successful check first', () async {
      final (c, auth) = await _container();
      final lock = c.read(appLockProvider.notifier);

      auth.next = DeviceAuthResult.failed;
      expect(await lock.enable(), isNotNull);
      expect(c.read(settingsProvider).appLock, isFalse);

      auth.available = false;
      expect(await lock.enable(), contains('screen lock'));
      expect(c.read(settingsProvider).appLock, isFalse);

      auth
        ..available = true
        ..next = DeviceAuthResult.success;
      expect(await lock.enable(), isNull);
      expect(c.read(settingsProvider).appLock, isTrue);
      // Turning it on does not lock the app the user is looking at.
      expect(c.read(appLockProvider).locked, isFalse);

      await lock.disable();
      expect(c.read(settingsProvider).appLock, isFalse);
    });

    test('lock-after setting persists', () async {
      final (c, _) = await _container();
      expect(c.read(settingsProvider).lockAfter, const Duration(minutes: 1));
      await c
          .read(settingsProvider.notifier)
          .setLockAfter(const Duration(minutes: 5));
      final again = ProviderContainer(
        overrides: [
          sharedPreferencesProvider
              .overrideWithValue(c.read(sharedPreferencesProvider)),
        ],
      );
      addTearDown(again.dispose);
      expect(again.read(settingsProvider).lockAfter,
          const Duration(minutes: 5));
    });
  });

  group('AppLockGate', () {
    Future<_FakeAuth> pump(WidgetTester tester, {required bool locked}) async {
      SharedPreferences.setMockInitialValues({'settings.appLock': locked});
      final prefs = await SharedPreferences.getInstance();
      final auth = _FakeAuth()..next = DeviceAuthResult.failed;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            deviceAuthProvider.overrideWithValue(auth),
          ],
          child: MaterialApp(
            builder: (context, child) => AppLockGate(child: child!),
            home: const Scaffold(body: TextField(autofocus: true)),
          ),
        ),
      );
      await tester.pump();
      return auth;
    }

    testWidgets('covers the app and asks right away; Unlock asks again',
        (tester) async {
      final auth = await pump(tester, locked: true);
      expect(find.text('Kerminal is locked'), findsOneWidget);
      expect(auth.asked, 1, reason: 'prompted on start');
      // Typing cannot reach the page behind the lock.
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
        isFalse,
      );

      auth.next = DeviceAuthResult.success;
      await tester.tap(find.text('Unlock'));
      await tester.pump();
      expect(auth.asked, 2);
      expect(find.text('Kerminal is locked'), findsNothing);
    });

    testWidgets('the keyboard goes back where it was after unlocking',
        (tester) async {
      final auth = await pump(tester, locked: false);
      final field = find.byType(EditableText);
      bool focused() =>
          tester.widget<EditableText>(field).focusNode.hasFocus;
      expect(focused(), isTrue);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(AppLockGate)),
      );
      final settings = container.read(settingsProvider.notifier);
      await settings.setAppLock(true);
      await settings.setLockAfter(Duration.zero);
      container.read(appLockProvider.notifier)
        ..wentToBackground()
        ..cameBack();
      await tester.pump();
      expect(find.text('Kerminal is locked'), findsOneWidget);
      expect(focused(), isFalse);

      auth.next = DeviceAuthResult.success;
      await tester.tap(find.text('Unlock'));
      await tester.pump();
      await tester.pump();
      expect(focused(), isTrue);
    });

    testWidgets('nothing shown when app lock is off', (tester) async {
      final auth = await pump(tester, locked: false);
      expect(find.text('Kerminal is locked'), findsNothing);
      expect(auth.asked, 0);
    });
  });
}
