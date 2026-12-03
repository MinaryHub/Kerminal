import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/app_lock.dart';

/// Puts the lock screen over the whole app while it is locked, and tells
/// [AppLockController] when the app leaves and returns to the screen.
///
/// The app stays alive underneath (open connections keep running); it just
/// cannot be seen or typed into.
class AppLockGate extends ConsumerStatefulWidget {
  const AppLockGate({required this.child, super.key});

  final Widget child;

  @override
  ConsumerState<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends ConsumerState<AppLockGate>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Locked at start: ask straight away rather than wait for a tap.
    WidgetsBinding.instance.addPostFrameCallback((_) => _promptIfLocked());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final lock = ref.read(appLockProvider.notifier);
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        lock.wentToBackground();
      case AppLifecycleState.resumed:
        lock.cameBack();
        _promptIfLocked();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  void _promptIfLocked() {
    if (!mounted) return;
    final s = ref.read(appLockProvider);
    // Only while on screen: a prompt raised from the background fails.
    final visible = WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (s.locked && !s.checking && visible) {
      ref.read(appLockProvider.notifier).unlock();
    }
  }

  /// What had the keyboard when the lock came up, to give it back after.
  FocusNode? _focusBeforeLock;

  @override
  Widget build(BuildContext context) {
    final lock = ref.watch(appLockProvider);
    ref.listen(appLockProvider.select((s) => s.locked), (was, locked) {
      if (locked && was != true) {
        _focusBeforeLock = FocusManager.instance.primaryFocus;
      } else if (!locked && was == true) {
        final node = _focusBeforeLock;
        _focusBeforeLock = null;
        // After the rebuild lifts ExcludeFocus, so the node can take focus.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (node != null && node.context != null) node.requestFocus();
        });
      }
    });
    ref.listen(appLockProvider.select((s) => s.message), (_, message) {
      if (message == null) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(message)));
    });
    return Stack(
      children: [
        // Keyboard input must not reach a terminal hidden behind the lock.
        ExcludeFocus(excluding: lock.locked, child: widget.child),
        if (lock.locked)
          Positioned.fill(
            child: _LockScreen(
              checking: lock.checking,
              onUnlock: () => ref.read(appLockProvider.notifier).unlock(),
            ),
          ),
      ],
    );
  }
}

class _LockScreen extends StatelessWidget {
  const _LockScreen({required this.checking, required this.onUnlock});

  final bool checking;
  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      child: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.lock_outline,
                  size: 56,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(height: 16),
                Text('Kerminal is locked', style: theme.textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(
                  'Your connections are still running.',
                  style: theme.textTheme.bodyMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  autofocus: true,
                  onPressed: checking ? null : onUnlock,
                  icon: const Icon(Icons.fingerprint),
                  label: const Text('Unlock'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
