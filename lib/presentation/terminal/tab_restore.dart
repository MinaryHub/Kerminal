import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/known_hosts.dart';
import '../../application/providers.dart';
import '../../application/sessions.dart';
import '../../application/settings.dart';
import 'host_key_prompt.dart';
import 'user_info_prompt.dart';

bool _restoredThisRun = false;

/// Reopens the tabs that were open when the app last closed, once per run.
/// Returns how many were reopened (0 when off, already done, or nothing to
/// reopen). Servers deleted since, or that cannot be built, are skipped.
Future<int> restoreOpenTabs(WidgetRef ref) async {
  if (_restoredThisRun) return 0;
  _restoredThisRun = true;
  if (!ref.read(settingsProvider).reopenTabs) return 0;
  final sessions = ref.read(sessionsProvider.notifier);
  if (ref.read(sessionsProvider).isNotEmpty) return 0;
  final saved = sessions.savedTabs();
  if (saved.isEmpty) return 0;

  final service = ref.read(hostServiceProvider);
  final verifier = buildHostKeyVerifier(ref.read(knownHostsProvider));
  var opened = 0;
  for (final tab in saved) {
    try {
      final host = await service.getHost(tab.hostId);
      if (host == null) continue;
      final request = await service.buildRequest(host);
      sessions.open(
        request,
        verifyHostKey: verifier,
        respondToPrompts: buildUserInfoResponder(),
        tmuxSession: tab.tmuxSession,
      );
      opened++;
    } catch (_) {
      // A broken jump chain or unreadable secret: leave that tab closed.
    }
  }
  return opened;
}

/// Lets a test run the restore again.
void resetTabRestoreForTest() => _restoredThisRun = false;
