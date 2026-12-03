import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/platform/device_auth.dart';
import 'settings.dart';

/// The device check behind app lock. Overridden in tests.
final deviceAuthProvider = Provider<DeviceAuth>((ref) => createDeviceAuth());

/// Whether this device can use app lock at all.
final appLockAvailableProvider = FutureProvider<bool>(
  (ref) => ref.watch(deviceAuthProvider).isAvailable(),
);

class AppLockState {
  const AppLockState({
    this.locked = false,
    this.checking = false,
    this.message,
  });

  /// The lock screen is up.
  final bool locked;

  /// The device prompt is showing.
  final bool checking;

  /// Something to tell the user on the lock screen.
  final String? message;
}

/// Keeps the app behind the device lock (fingerprint, face, PIN, Touch ID,
/// Windows Hello) when the user has turned app lock on.
///
/// It locks on start, and again when the app comes back after being in the
/// background for at least [AppSettings.lockAfter]. Open connections keep
/// running behind the lock screen.
class AppLockController extends Notifier<AppLockState> {
  /// Clock, replaceable in tests.
  DateTime Function() now = DateTime.now;

  DateTime? _hiddenAt;

  @override
  AppLockState build() =>
      AppLockState(locked: ref.read(settingsProvider).appLock);

  bool get _enabled => ref.read(settingsProvider).appLock;

  /// The app left the screen (minimised, switched away, phone locked).
  void wentToBackground() {
    // The device prompt itself can take the app off screen on some systems;
    // that must not count as leaving.
    if (state.checking) return;
    _hiddenAt ??= now();
  }

  /// The app is back on screen.
  void cameBack() {
    final hiddenAt = _hiddenAt;
    _hiddenAt = null;
    if (!_enabled || state.locked || hiddenAt == null) return;
    final away = now().difference(hiddenAt);
    if (away >= ref.read(settingsProvider).lockAfter) {
      state = const AppLockState(locked: true);
    }
  }

  /// Shows the device prompt and opens the app when it succeeds.
  Future<void> unlock() async {
    if (!state.locked || state.checking) return;
    state = const AppLockState(locked: true, checking: true);
    final result =
        await ref.read(deviceAuthProvider).authenticate('Unlock Kerminal');
    switch (result) {
      case DeviceAuthResult.success:
        state = const AppLockState();
      case DeviceAuthResult.failed:
        state = const AppLockState(locked: true);
      case DeviceAuthResult.unavailable:
        // The device lock was removed: there is nothing left to check
        // against, and keeping the app shut would lock the owner out of
        // their own servers. Turn app lock off and say so.
        await ref.read(settingsProvider.notifier).setAppLock(false);
        state = const AppLockState(
          message: 'App lock was turned off because this device no longer '
              'has a screen lock.',
        );
    }
  }

  /// Turns app lock on after checking the user once, so nobody switches it
  /// on with a lock they cannot open. Returns why it could not, or null.
  Future<String?> enable() async {
    final auth = ref.read(deviceAuthProvider);
    if (!await auth.isAvailable()) {
      return 'Set up a screen lock on this device first.';
    }
    state = const AppLockState(checking: true);
    final result = await auth.authenticate('Turn on app lock');
    state = const AppLockState();
    switch (result) {
      case DeviceAuthResult.success:
        await ref.read(settingsProvider.notifier).setAppLock(true);
        return null;
      case DeviceAuthResult.failed:
        return 'App lock was not turned on.';
      case DeviceAuthResult.unavailable:
        return 'Set up a screen lock on this device first.';
    }
  }

  Future<void> disable() =>
      ref.read(settingsProvider.notifier).setAppLock(false);
}

final appLockProvider =
    NotifierProvider<AppLockController, AppLockState>(AppLockController.new);
