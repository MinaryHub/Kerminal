import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../application/providers.dart';
import '../../application/ssh_terminal_controller.dart';
import '../../domain/entities/port_forward.dart';
import '../../domain/entities/ssh_connection_request.dart';
import '../hosts/port_forward_dialog.dart';

/// Shows this session's port forwards: what is listening, switches to turn
/// each off for the session, and add/remove (saved back to the server).
Future<void> showPortForwardsSheet(
  BuildContext context, {
  required SshTerminalController controller,
  required SshConnectionRequest request,
}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _ForwardsSheet(controller: controller, request: request),
    );

class _ForwardsSheet extends ConsumerWidget {
  const _ForwardsSheet({required this.controller, required this.request});

  final SshTerminalController controller;
  final SshConnectionRequest request;

  /// Saved hosts I own keep their forwards; a quick connect or a server
  /// shared with me only has them for this session.
  bool _canSave(WidgetRef ref) {
    final id = request.hostId;
    if (id == null) return false;
    return ref.read(shareInfoProvider)[id]?.ownedByMe ?? true;
  }

  Future<void> _save(BuildContext context, WidgetRef ref) async {
    final id = request.hostId;
    if (id == null || !_canSave(ref)) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final host = await ref
          .read(hostServiceProvider)
          .setPortForwards(id, controller.forwardRules);
      if (host != null) {
        try {
          await ref.read(hostSyncServiceProvider)?.pushHost(host);
        } catch (_) {/* offline / locked — reconciled on next sync */}
      }
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not save the forward: $e')),
      );
    }
  }

  Future<void> _add(BuildContext context, WidgetRef ref) async {
    final rule = await showPortForwardDialog(
      context,
      taken: {for (final f in controller.forwards) f.rule.localPort},
    );
    if (rule == null || !context.mounted) return;
    final error = controller.addForward(rule);
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    await _save(context, ref);
  }

  Future<void> _remove(
    BuildContext context,
    WidgetRef ref,
    ForwardState f,
  ) async {
    controller.removeForward(f);
    await _save(context, ref);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canSave = _canSave(ref);
    return ListenableBuilder(
      listenable: controller.forwardsListenable,
      builder: (context, _) {
        final forwards = controller.forwards;
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Port forwarding',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Text(
                canSave
                    ? 'Saved with this server and opened each time you '
                        'connect. The switch turns one off for now only.'
                    : 'For this session only.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              if (forwards.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'No port forwards yet. Add one to reach a database or '
                    'web page that only the server can see.',
                  ),
                ),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.5,
                ),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final f in forwards)
                      _ForwardTile(
                        state: f,
                        onToggle: (on) => controller.setForwardEnabled(f, on),
                        onRemove: () => _remove(context, ref, f),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  onPressed: () => _add(context, ref),
                  icon: const Icon(Icons.add),
                  label: const Text('Add port forward'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ForwardTile extends StatelessWidget {
  const _ForwardTile({
    required this.state,
    required this.onToggle,
    required this.onRemove,
  });

  final ForwardState state;
  final ValueChanged<bool> onToggle;
  final VoidCallback onRemove;

  PortForward get rule => state.rule;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, Color color, String status) = switch (state.status) {
      ForwardStatus.listening => (
          Icons.check_circle,
          Colors.green,
          state.connections == 0
              ? 'Open on localhost:${rule.localPort}'
              : 'Open · ${state.connections} connection'
                  '${state.connections == 1 ? '' : 's'}',
        ),
      ForwardStatus.waiting => (
          Icons.hourglass_empty,
          scheme.onSurfaceVariant,
          'Opens when connected',
        ),
      ForwardStatus.failed => (Icons.error, scheme.error, 'Not open'),
      ForwardStatus.off => (
          Icons.pause_circle_outline,
          scheme.onSurfaceVariant,
          'Off for this session',
        ),
    };
    final address = 'localhost:${rule.localPort}';
    final open = state.status == ForwardStatus.listening;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon, color: color),
      title: Text(rule.title),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [if (rule.label.isNotEmpty) rule.route, status].join('  ·  '),
          ),
          if (state.error != null)
            Text(
              state.error!,
              style: TextStyle(color: scheme.error),
            ),
        ],
      ),
      isThreeLine: state.error != null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Open http://$address in the browser',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.open_in_browser),
            onPressed: open
                ? () => launchUrl(
                      Uri.parse('http://$address'),
                      mode: LaunchMode.externalApplication,
                    )
                : null,
          ),
          Switch(value: state.enabled, onChanged: onToggle),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (v) {
              switch (v) {
                case 'copy':
                  Clipboard.setData(ClipboardData(text: address));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Copied $address')),
                  );
                case 'remove':
                  onRemove();
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'copy', child: Text('Copy $address')),
              const PopupMenuItem(value: 'remove', child: Text('Remove')),
            ],
          ),
        ],
      ),
    );
  }
}
