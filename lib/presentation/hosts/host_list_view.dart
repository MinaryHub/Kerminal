import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../application/account_providers.dart';
import '../../application/known_hosts.dart';
import '../../application/providers.dart';
import '../../application/recent_hosts.dart';
import '../../application/sessions.dart';
import '../../core/address_parser.dart';
import '../../data/remote/host_sync_service.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/ssh_connection_request.dart';
import '../terminal/host_key_prompt.dart';
import '../terminal/session_palette.dart';
import '../terminal/user_info_prompt.dart';
import 'history_sheets.dart';
import 'share_group_sheet.dart';
import 'share_host_sheet.dart';

/// The searchable, grouped host list. Reused both as the main screen body
/// (full page) and as the collapsible sidebar on the terminal workspace.
///
/// Tapping a host connects it (opens a session). When [navigateAfterConnect] is
/// true the caller is taken to the terminal route; otherwise [onConnected] is
/// invoked (used by the sidebar, which is already on the terminal screen).
class HostListView extends ConsumerStatefulWidget {
  const HostListView({
    super.key,
    this.navigateAfterConnect = true,
    this.onConnected,
    this.searchFocusNode,
  });

  final bool navigateAfterConnect;
  final VoidCallback? onConnected;

  /// Focus for the search box, so the terminal workspace can jump to it
  /// (⌘T / Ctrl+Shift+T) to pick the next server from the keyboard.
  final FocusNode? searchFocusNode;

  @override
  ConsumerState<HostListView> createState() => _HostListViewState();
}

class _HostListViewState extends ConsumerState<HostListView> {
  String _query = '';
  final Set<String> _collapsed = {};

  Future<void> _connect(Host host) async {
    final messenger = ScaffoldMessenger.of(context);
    final router = GoRouter.of(context);
    final verifier = buildHostKeyVerifier(ref.read(knownHostsProvider));
    try {
      final request = await ref.read(hostServiceProvider).buildRequest(host);
      ref
          .read(sessionsProvider.notifier)
          .open(
            request,
            verifyHostKey: verifier,
            respondToPrompts: buildUserInfoResponder(),
          );
      // Best effort: a failed write must not block the connection.
      ref.read(recentHostsProvider.notifier).markUsed(host.id).ignore();
      if (widget.navigateAfterConnect) {
        router.goNamed('terminal');
      } else {
        widget.onConnected?.call();
      }
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Cannot connect: $e')));
    }
  }

  /// Opens the quick-connect form filled in from an address typed into the
  /// search box (`user@host:port`, or a pasted `ssh …` command). Only the
  /// password or key is left to enter.
  void _connectTyped() {
    final typed = parseAddress(_query);
    if (typed == null) return;
    context.pushNamed(
      'connect',
      extra: SshConnectionRequest(
        host: typed.host,
        port: typed.port,
        username: typed.username ?? '',
        authKind: SshAuthKind.password,
      ),
    );
  }

  /// Enter in the search box: an address opens the quick-connect form; a
  /// search that has narrowed to exactly one server connects to it, so ⌘T,
  /// a few letters and Enter opens a tab without touching the mouse. Several
  /// matches are ambiguous and do nothing.
  void _submitSearch() {
    if (parseAddress(_query) != null) {
      _connectTyped();
      return;
    }
    if (_query.trim().isEmpty) return;
    final hosts = ref.read(hostsProvider).value ?? const <Host>[];
    final matches = _grouped(hosts).values.expand((g) => g).toList();
    if (matches.length == 1) _connect(matches.single);
  }

  Future<void> _confirmDelete(Host host) async {
    // Servers that connect through this one stop working without it; say so
    // before, not at the next connect.
    final dependents = await ref
        .read(hostServiceProvider)
        .hostsJumpingThrough(host.id);
    if (!mounted) return;
    final names = dependents.map((h) => '"${h.label}"').join(', ');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${host.label}"?'),
        content: Text(
          'The saved password or SSH key is removed from this device too. '
          'This cannot be undone from here — deleted servers can be restored '
          'from the menu on the server list.'
          '${dependents.isEmpty ? '' : '\n\n$names connect${dependents.length == 1 ? 's' : ''} through this server and will not connect until '
                    'it is restored or they are given another jump host.'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final ownedByMe = ref.read(shareInfoProvider)[host.id]?.ownedByMe ?? true;
      await ref.read(hostServiceProvider).deleteHost(host);
      if (ownedByMe) {
        try {
          await ref.read(hostSyncServiceProvider)?.pushDelete(host.id);
        } catch (_) {
          /* offline / locked */
        }
      }
    }
  }

  Future<void> _acceptInvite(HostInvitation invite) async {
    final messenger = ScaffoldMessenger.of(context);
    final sync = ref.read(hostSyncServiceProvider);
    if (sync == null) return;
    try {
      await sync.acceptInvitation(invite.hostId);
      messenger.showSnackBar(
        SnackBar(content: Text('Added "${invite.summary}" to your hosts.')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not accept: $e')));
    }
  }

  Future<void> _declineInvite(HostInvitation invite) async {
    final sync = ref.read(hostSyncServiceProvider);
    if (sync == null) return;
    try {
      await sync.declineInvitation(invite.hostId);
    } catch (_) {
      /* transient */
    }
  }

  Future<void> _copyHost(Host host) async {
    final messenger = ScaffoldMessenger.of(context);
    final svc = ref.read(hostServiceProvider);
    final p = await svc.readPayload(host);
    final saved = await svc.saveHost(
      label: '${host.label} (copy)',
      hostname: p.hostname,
      port: p.port,
      username: p.username,
      groupName: host.groupName,
      authMethod: p.authMethod,
      password: p.password,
      privateKeyPem: p.privateKeyPem,
      passphrase: p.passphrase,
      portForwards: p.portForwards,
      persistentSession: p.persistentSession,
      production: p.production,
      startupCommand: p.startupCommand,
      // Keep going through the same bastion, when this device has it (a
      // copy of a shared server may point at one only its owner has).
      jumpHostId: (ref.read(hostsProvider).asData?.value ?? const <Host>[])
              .any((h) => h.id == p.jumpHostId)
          ? p.jumpHostId
          : null,
    );
    try {
      await ref.read(hostSyncServiceProvider)?.pushHost(saved);
    } catch (_) {
      /* offline / locked — reconciled on next sync */
    }
    messenger.showSnackBar(
      SnackBar(content: Text('Copied "${saved.label}" to your hosts.')),
    );
  }

  String _groupOf(Host h) => displayGroup(h.groupName);

  Map<String, List<Host>> _grouped(List<Host> hosts) {
    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? [...hosts]
        : hosts.where((h) {
            return h.label.toLowerCase().contains(q) ||
                h.hostname.toLowerCase().contains(q) ||
                h.username.toLowerCase().contains(q);
          }).toList();

    filtered.sort((a, b) {
      final g = _groupOf(a).compareTo(_groupOf(b));
      return g != 0
          ? g
          : a.label.toLowerCase().compareTo(b.label.toLowerCase());
    });

    final map = <String, List<Host>>{};
    for (final h in filtered) {
      map.putIfAbsent(_groupOf(h), () => []).add(h);
    }
    return map;
  }

  @override
  Widget build(BuildContext context) {
    final hosts = ref.watch(hostsProvider);
    final shareInfo = ref.watch(shareInfoProvider);
    final account = ref.watch(accountControllerProvider).value;
    final signedIn = account is AccountLocked || account is AccountUnlocked;

    final invitations = ref.watch(pendingInvitationsProvider);

    // Keep realtime sync alive while this list is shown.
    ref.watch(syncRealtimeProvider);

    final syncStatus = ref.watch(syncStatusProvider);

    return Column(
      children: [
        if (!syncStatus.isHealthy) _SyncWarning(status: syncStatus),
        for (final invite in invitations)
          _InvitationCard(
            invite: invite,
            onAccept: () => _acceptInvite(invite),
            onDecline: () => _declineInvite(invite),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: TextField(
            focusNode: widget.searchFocusNode,
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.search),
              hintText: 'Search by name, address or user',
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(24),
              ),
            ),
            onChanged: (v) => setState(() => _query = v),
            onSubmitted: (_) => _submitSearch(),
          ),
        ),
        Expanded(
          child: hosts.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('Error: $e')),
            data: (list) {
              final typed = parseAddress(_query);
              if (list.isEmpty && typed == null) return const _EmptyState();
              final grouped = _grouped(list);

              Widget tile(Host host) => _HostTile(
                host: host,
                share: shareInfo[host.id],
                signedIn: signedIn,
                onTap: () => _connect(host),
                onEdit: () => context.pushNamed('editHost', extra: host),
                onDelete: () => _confirmDelete(host),
                onShare: () => showShareHostSheet(context, host),
                onCopy: () => _copyHost(host),
                onHistory: () => showHistorySheet(context, host),
              );

              // Recent hosts only while not searching: a search already
              // narrows the list, and showing a host twice would confuse.
              final byId = {for (final h in list) h.id: h};
              final recent = _query.trim().isEmpty
                  ? recentIds(ref.watch(recentHostsProvider), byId.keys)
                  : const <String>[];

              if (grouped.isEmpty && typed == null) {
                return const Center(
                  child: Text('Nothing matches your search.'),
                );
              }
              return ListView(
                children: [
                  if (typed != null)
                    _ConnectTypedTile(address: typed, onTap: _connectTyped),
                  if (recent.isNotEmpty) ...[
                    const _SectionHeader(icon: Icons.history, title: 'Recent'),
                    for (final id in recent) tile(byId[id]!),
                    const Divider(height: 16),
                  ],
                  for (final entry in grouped.entries) ...[
                    _GroupHeader(
                      name: entry.key,
                      count: entry.value.length,
                      collapsed: _collapsed.contains(entry.key),
                      onTap: () => setState(() {
                        if (!_collapsed.remove(entry.key)) {
                          _collapsed.add(entry.key);
                        }
                      }),
                      // Share every host in this group that the user owns.
                      onShareGroup:
                          (signedIn &&
                              entry.value.any(
                                (h) => shareInfo[h.id]?.ownedByMe ?? true,
                              ))
                          ? () => showShareGroupSheet(
                              context,
                              entry.key,
                              entry.value
                                  .where(
                                    (h) => shareInfo[h.id]?.ownedByMe ?? true,
                                  )
                                  .toList(),
                            )
                          : null,
                    ),
                    if (!_collapsed.contains(entry.key))
                      for (final host in entry.value) tile(host),
                  ],
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Sync trouble, shown above the list. Cloud sync used to fail silently — a
/// permanently broken state looked exactly like being offline — so say what
/// happened rather than letting servers quietly stop updating.
class _SyncWarning extends StatelessWidget {
  const _SyncWarning({required this.status});

  final SyncStatus status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final skipped = status.undecryptableCount;
    final text = status.error != null
        ? 'Sync is not working right now. Your servers on this device are '
              'unaffected.'
        : '$skipped server(s) could not be decrypted and were skipped. They '
              'may have been encrypted with a different key.';
    return Container(
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          Icon(Icons.cloud_off, size: 18, color: scheme.onErrorContainer),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 12.5, color: scheme.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}

/// A pending share invitation shown as a message at the top of the host list.
/// The host is NOT in the list until the user taps Accept.
class _InvitationCard extends StatelessWidget {
  const _InvitationCard({
    required this.invite,
    required this.onAccept,
    required this.onDecline,
  });

  final HostInvitation invite;
  final VoidCallback onAccept;
  final VoidCallback onDecline;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      color: scheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.mail_outline,
                  size: 18,
                  color: scheme.onSecondaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${invite.ownerEmail} shared a host with you',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: scheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 26),
              child: Text(
                invite.summary,
                style: TextStyle(
                  fontSize: 12.5,
                  color: scheme.onSecondaryContainer.withValues(alpha: 0.85),
                ),
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: onDecline, child: const Text('Decline')),
                const SizedBox(width: 4),
                FilledButton(onPressed: onAccept, child: const Text('Accept')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Low-emphasis "owned by me" marker — most hosts are mine, so this stays
/// quiet (muted icon + small text, no filled background) to avoid clutter.
class _OwnerMark extends StatelessWidget {
  const _OwnerMark();

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(
      context,
    ).colorScheme.onSurfaceVariant.withValues(alpha: 0.55);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.verified_user_outlined, size: 13, color: color),
        const SizedBox(width: 3),
        Text('Owner', style: TextStyle(fontSize: 10.5, color: color)),
      ],
    );
  }
}

class _ShareChip extends StatelessWidget {
  const _ShareChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: scheme.onSecondaryContainer),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(fontSize: 11, color: scheme.onSecondaryContainer),
          ),
        ],
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({
    required this.name,
    required this.count,
    required this.collapsed,
    required this.onTap,
    this.onShareGroup,
  });

  final String name;
  final int count;
  final bool collapsed;
  final VoidCallback onTap;

  /// Shares the whole group; null hides the button (nothing to share here).
  final VoidCallback? onShareGroup;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: EdgeInsets.fromLTRB(8, 12, onShareGroup != null ? 4 : 16, 4),
        child: Row(
          children: [
            Icon(collapsed ? Icons.chevron_right : Icons.expand_more, size: 20),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                '${name.toUpperCase()}  ($count)',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
            if (onShareGroup != null)
              IconButton(
                tooltip: 'Share group',
                icon: const Icon(Icons.ios_share, size: 18),
                visualDensity: VisualDensity.compact,
                onPressed: onShareGroup,
              ),
          ],
        ),
      ),
    );
  }
}

class _HostTile extends ConsumerWidget {
  const _HostTile({
    required this.host,
    required this.onTap,
    required this.onEdit,
    required this.onDelete,
    required this.onShare,
    required this.onCopy,
    required this.onHistory,
    this.share,
    this.signedIn = false,
  });

  final Host host;
  final HostShareInfo? share;
  final bool signedIn;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onShare;
  final VoidCallback onCopy;
  final VoidCallback onHistory;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sharedIn = share != null && !share!.ownedByMe;
    final address = host.username.isEmpty
        ? '${host.hostname}:${host.port}'
        : '${host.username}@${host.hostname}:${host.port}';
    final jumpId = host.jumpHostId;
    String subtitle;
    if (jumpId == null) {
      subtitle = address;
    } else {
      final hosts = ref.watch(hostsProvider).asData?.value ?? const <Host>[];
      final jump = hosts.where((h) => h.id == jumpId).firstOrNull;
      subtitle = '$address  ·  via ${jump?.label ?? 'missing jump host'}';
    }
    if (host.persistentSession) subtitle += '  ·  tmux';

    final tile = ListTile(
      // Tapping the row connects. It used to require a double-tap to avoid
      // accidental connects, but nothing on screen said so — a single tap did
      // nothing and the list looked broken. A stray connect just opens a tab the
      // user can close, so discoverability wins.
      onTap: onTap,
      leading: Icon(
        host.authMethod == AuthMethod.sshKey ? Icons.key : Icons.dns_outlined,
        color: host.production ? kProductionRed : null,
      ),
      title: Row(
        children: [
          Flexible(child: Text(host.label, overflow: TextOverflow.ellipsis)),
          if (host.production) ...[
            const SizedBox(width: 8),
            const ProductionBadge(),
          ],
          if (sharedIn) ...[
            const SizedBox(width: 8),
            _ShareChip(
              icon: Icons.people_alt_outlined,
              label: 'Shared by ${share!.ownerEmail ?? 'a colleague'}',
            ),
          ] else if (signedIn) ...[
            const SizedBox(width: 8),
            const _OwnerMark(),
            if (share?.sharedOut ?? false) ...[
              const SizedBox(width: 6),
              const _ShareChip(icon: Icons.ios_share, label: 'Shared'),
            ],
          ],
        ],
      ),
      subtitle: Text(subtitle),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // A visible Connect action, so the primary thing you can do with a
          // host is obvious from the row itself instead of having to be guessed.
          IconButton(
            tooltip: 'Connect',
            icon: const Icon(Icons.play_arrow),
            // Compact so the row still fits the 300px terminal sidebar.
            visualDensity: VisualDensity.compact,
            onPressed: onTap,
          ),
          PopupMenuButton<String>(
            tooltip: 'More actions',
            onSelected: (v) {
              switch (v) {
                case 'edit':
                  onEdit();
                case 'share':
                  onShare();
                case 'copy':
                  onCopy();
                case 'history':
                  onHistory();
                default:
                  onDelete();
              }
            },
            // Icons let the menu be scanned by shape rather than read word by
            // word, and make the destructive entry stand out.
            itemBuilder: (context) => sharedIn
                ? const [
                    PopupMenuItem(
                      value: 'copy',
                      child: _MenuRow(
                        icon: Icons.copy_all_outlined,
                        label: 'Copy to my hosts',
                      ),
                    ),
                  ]
                : [
                    const PopupMenuItem(
                      value: 'edit',
                      child: _MenuRow(icon: Icons.edit_outlined, label: 'Edit'),
                    ),
                    const PopupMenuItem(
                      value: 'share',
                      child: _MenuRow(
                        icon: Icons.person_add_alt,
                        label: 'Share with a colleague…',
                      ),
                    ),
                    const PopupMenuItem(
                      value: 'copy',
                      child: _MenuRow(
                        icon: Icons.copy_all_outlined,
                        label: 'Duplicate',
                      ),
                    ),
                    const PopupMenuItem(
                      value: 'history',
                      child: _MenuRow(
                        icon: Icons.history,
                        label: 'Change history',
                      ),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: _MenuRow(
                        icon: Icons.delete_outline,
                        label: 'Delete',
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
          ),
        ],
      ),
    );

    return MouseRegion(cursor: SystemMouseCursors.click, child: tile);
  }
}

/// Icon + label row for a popup menu entry, so entries read at a glance.
class _MenuRow extends StatelessWidget {
  const _MenuRow({required this.icon, required this.label, this.color});

  final IconData icon;
  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 12),
        Text(label, style: TextStyle(color: color)),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final subtle = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    // Two ways in, and they are not interchangeable — say which is which
    // instead of leaving the user to guess what "Quick Connect" means.
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.dns_outlined, size: 48),
            const SizedBox(height: 12),
            Text(
              'No servers yet',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () => context.pushNamed('newHost'),
              icon: const Icon(Icons.add),
              label: const Text('Add a server'),
            ),
            const SizedBox(height: 4),
            Text(
              'Save it once, connect with one tap',
              style: subtle,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            OutlinedButton.icon(
              onPressed: () => context.pushNamed('connect'),
              icon: const Icon(Icons.bolt),
              label: const Text('Connect without saving'),
            ),
            const SizedBox(height: 4),
            Text(
              'For a one-off session',
              style: subtle,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

/// "Connect to user@host" — shown when the search text is an address.
class _ConnectTypedTile extends StatelessWidget {
  const _ConnectTypedTile({required this.address, required this.onTap});

  final ParsedAddress address;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(Icons.bolt, color: scheme.primary),
      title: Text('Connect to $address'),
      subtitle: const Text('Without saving · Enter to continue'),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

/// A small heading above a list section (e.g. "Recent").
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.icon, required this.title});

  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Text(
            title,
            style: Theme.of(
              context,
            ).textTheme.labelMedium?.copyWith(color: color),
          ),
        ],
      ),
    );
  }
}
