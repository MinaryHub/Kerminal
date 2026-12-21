import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
/// Tapping a host switches to its existing open tab if present, or opens a new
/// session. When [navigateAfterConnect] is true the caller is taken to the
/// terminal route; otherwise [onConnected] / [onSelectSession] is invoked.
class HostListView extends ConsumerStatefulWidget {
  const HostListView({
    super.key,
    this.navigateAfterConnect = true,
    this.onConnected,
    this.onSelectSession,
    this.searchFocusNode,
  });

  final bool navigateAfterConnect;
  final VoidCallback? onConnected;

  /// Called with the session index when tapping a host that already has an open
  /// tab (used by the terminal sidebar/drawer). When null, falls back to
  /// [activeSessionIdProvider] + routing to `/terminal`.
  final ValueChanged<int>? onSelectSession;

  /// Focus for the search box, so the terminal workspace can jump to it
  /// (⌘T / Ctrl+Shift+T) to pick the next server from the keyboard.
  final FocusNode? searchFocusNode;

  @override
  ConsumerState<HostListView> createState() => _HostListViewState();
}

sealed class _HostListItem {
  const _HostListItem();
}

class _TypedAddressItem extends _HostListItem {
  const _TypedAddressItem(this.address);
  final ParsedAddress address;
}

class _SectionHeaderItem extends _HostListItem {
  const _SectionHeaderItem(this.icon, this.title);
  final IconData icon;
  final String title;
}

class _DividerItem extends _HostListItem {
  const _DividerItem();
}

class _GroupHeaderItem extends _HostListItem {
  const _GroupHeaderItem({
    required this.name,
    required this.hosts,
    required this.collapsed,
    required this.canShareGroup,
  });
  final String name;
  final List<Host> hosts;
  final bool collapsed;
  final bool canShareGroup;
}

class _HostRowItem extends _HostListItem {
  const _HostRowItem({required this.host, required this.navIndex});
  final Host host;
  final int navIndex;
}

class _HostListViewState extends ConsumerState<HostListView> {
  final _searchController = TextEditingController();
  String _query = '';
  int _highlightedIndex = -1;
  final Set<String> _collapsed = {};

  // Memoization cache for filtered & grouped host list.
  List<Host>? _cachedSource;
  String _cachedQuery = '';
  Map<String, List<Host>> _cachedGrouped = const {};

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() {
      _query = '';
      _highlightedIndex = -1;
    });
  }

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
      if (_query.isNotEmpty && mounted) _clearSearch();
      if (widget.navigateAfterConnect) {
        router.goNamed('terminal');
      } else {
        widget.onConnected?.call();
      }
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Cannot connect: $e')));
    }
  }

  void _activateHost(Host host, {bool forceNewTab = false}) {
    if (!forceNewTab) {
      final sessions = ref.read(sessionsProvider);
      final existingIdx = sessions.indexWhere((s) => s.request.hostId == host.id);
      if (existingIdx >= 0) {
        if (_query.isNotEmpty) _clearSearch();
        if (widget.onSelectSession != null) {
          widget.onSelectSession!(existingIdx);
        } else if (widget.navigateAfterConnect) {
          ref
              .read(activeSessionIdProvider.notifier)
              .set(sessions[existingIdx].id);
          GoRouter.of(context).goNamed('terminal');
        }
        return;
      }
    }
    _connect(host);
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

  List<Host> _visibleHostsInOrder(List<Host> hosts) {
    final grouped = _grouped(hosts);
    final result = <Host>[];
    for (final entry in grouped.entries) {
      if (!_collapsed.contains(entry.key)) {
        result.addAll(entry.value);
      }
    }
    return result;
  }

  KeyEventResult _onSearchKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_query.isNotEmpty || _highlightedIndex >= 0) {
        _clearSearch();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      final hosts = ref.read(hostsProvider).asData?.value ?? const <Host>[];
      final visible = _visibleHostsInOrder(hosts);
      if (visible.isEmpty) return KeyEventResult.ignored;
      final step = event.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1;
      setState(() {
        if (_highlightedIndex < 0) {
          _highlightedIndex = step > 0 ? 0 : visible.length - 1;
        } else {
          _highlightedIndex = (_highlightedIndex + step) % visible.length;
          if (_highlightedIndex < 0) _highlightedIndex += visible.length;
        }
      });
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Enter in the search box: an address opens the quick-connect form; an
  /// arrow-highlighted item connects to it; a search narrowed to exactly one
  /// server connects to it without touching the mouse.
  void _submitSearch() {
    if (parseAddress(_query) != null) {
      _connectTyped();
      return;
    }
    final hosts = ref.read(hostsProvider).asData?.value ?? const <Host>[];
    final matches = _visibleHostsInOrder(hosts);
    if (_highlightedIndex >= 0 && _highlightedIndex < matches.length) {
      _activateHost(matches[_highlightedIndex]);
      return;
    }
    if (_query.trim().isNotEmpty && matches.length == 1) {
      _activateHost(matches.single);
    }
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
      ref
          .read(pendingInvitationsProvider.notifier)
          .removeByHostId(invite.hostId);
      ref.read(shareInfoProvider.notifier).put(
            invite.hostId,
            HostShareInfo(ownedByMe: false, ownerEmail: invite.ownerEmail),
          );
      messenger.showSnackBar(
        SnackBar(content: Text('Added "${invite.summary}" to your hosts.')),
      );
      runSyncPass(ref).ignore();
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not accept: $e')));
    }
  }

  Future<void> _declineInvite(HostInvitation invite) async {
    final sync = ref.read(hostSyncServiceProvider);
    if (sync == null) return;
    try {
      await sync.declineInvitation(invite.hostId);
      ref
          .read(pendingInvitationsProvider.notifier)
          .removeByHostId(invite.hostId);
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
    if (identical(hosts, _cachedSource) && _query == _cachedQuery) {
      return _cachedGrouped;
    }
    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? [...hosts]
        : hosts.where((h) {
            return h.label.toLowerCase().contains(q) ||
                h.hostname.toLowerCase().contains(q) ||
                h.username.toLowerCase().contains(q) ||
                _groupOf(h).toLowerCase().contains(q);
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
    _cachedSource = hosts;
    _cachedQuery = _query;
    _cachedGrouped = map;
    return map;
  }

  @override
  Widget build(BuildContext context) {
    final hosts = ref.watch(hostsProvider);
    final shareInfo = ref.watch(shareInfoProvider);
    final account = ref.watch(accountControllerProvider).value;
    final signedIn = account is AccountLocked || account is AccountUnlocked;
    final invitations = ref.watch(pendingInvitationsProvider);
    final sessions = ref.watch(sessionsProvider);
    final openCountByHostId = <String, int>{};
    for (final s in sessions) {
      final id = s.request.hostId;
      if (id != null) {
        openCountByHostId[id] = (openCountByHostId[id] ?? 0) + 1;
      }
    }

    // Keep realtime sync alive while this list is shown.
    ref.watch(syncRealtimeProvider);

    final syncStatus = ref.watch(syncStatusProvider);

    return LayoutBuilder(
      builder: (context, constraints) {
        final hPad = widget.navigateAfterConnect
            ? math.max(0.0, (constraints.maxWidth - 820) / 2)
            : 0.0;
        return Column(
          children: [
            if (!syncStatus.isHealthy) _SyncWarning(status: syncStatus),
            for (final invite in invitations)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: hPad),
                child: _InvitationCard(
                  invite: invite,
                  onAccept: () => _acceptInvite(invite),
                  onDecline: () => _declineInvite(invite),
                ),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(12 + hPad, 8, 12 + hPad, 8),
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: _onSearchKeyEvent,
                child: TextField(
                  controller: _searchController,
                  focusNode: widget.searchFocusNode,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search),
                    hintText: 'Search by name, address, user or group',
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24),
                    ),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: _clearSearch,
                          ),
                  ),
                  onChanged: (v) => setState(() {
                    _query = v;
                    _highlightedIndex = -1;
                  }),
                  onSubmitted: (_) => _submitSearch(),
                ),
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
                  final byId = {for (final h in list) h.id: h};

                  // Recent hosts only while not searching: a search already
                  // narrows the list, and showing a host twice would confuse.
                  final recent = _query.trim().isEmpty
                      ? recentIds(ref.watch(recentHostsProvider), byId.keys)
                      : const <String>[];

                  if (grouped.isEmpty && typed == null) {
                    return const Center(
                      child: Text('Nothing matches your search.'),
                    );
                  }

                  final items = <_HostListItem>[
                    if (typed != null) _TypedAddressItem(typed),
                    if (recent.isNotEmpty) ...[
                      const _SectionHeaderItem(Icons.history, 'Recent'),
                      for (final id in recent)
                        _HostRowItem(host: byId[id]!, navIndex: -1),
                      const _DividerItem(),
                    ],
                  ];
                  var navIdx = 0;
                  for (final entry in grouped.entries) {
                    final collapsed = _collapsed.contains(entry.key);
                    final canShareGroup = signedIn &&
                        entry.value.any(
                          (h) => shareInfo[h.id]?.ownedByMe ?? true,
                        );
                    items.add(
                      _GroupHeaderItem(
                        name: entry.key,
                        hosts: entry.value,
                        collapsed: collapsed,
                        canShareGroup: canShareGroup,
                      ),
                    );
                    if (!collapsed) {
                      for (final host in entry.value) {
                        items.add(_HostRowItem(host: host, navIndex: navIdx++));
                      }
                    }
                  }

                  return ListView.builder(
                    padding: EdgeInsets.only(
                      left: hPad,
                      right: hPad,
                      bottom: widget.navigateAfterConnect ? 88 : 12,
                    ),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final item = items[index];
                      return switch (item) {
                        _TypedAddressItem(:final address) => _ConnectTypedTile(
                            address: address,
                            onTap: _connectTyped,
                          ),
                        _SectionHeaderItem(:final icon, :final title) =>
                          _SectionHeader(icon: icon, title: title),
                        _DividerItem() => const Divider(height: 16),
                        _GroupHeaderItem(
                          :final name,
                          :final hosts,
                          :final collapsed,
                          :final canShareGroup,
                        ) =>
                          _GroupHeader(
                            name: name,
                            count: hosts.length,
                            collapsed: collapsed,
                            onTap: () => setState(() {
                              if (!_collapsed.remove(name)) {
                                _collapsed.add(name);
                              }
                            }),
                            onShareGroup: canShareGroup
                                ? () => showShareGroupSheet(
                                      context,
                                      name,
                                      hosts
                                          .where(
                                            (h) =>
                                                shareInfo[h.id]?.ownedByMe ??
                                                true,
                                          )
                                          .toList(),
                                    )
                                : null,
                          ),
                        _HostRowItem(:final host, :final navIndex) => _HostTile(
                            host: host,
                            share: shareInfo[host.id],
                            signedIn: signedIn,
                            jumpHostLabel: host.jumpHostId == null
                                ? null
                                : byId[host.jumpHostId]?.label,
                            hasMissingJump: host.jumpHostId != null &&
                                !byId.containsKey(host.jumpHostId),
                            openCount: openCountByHostId[host.id] ?? 0,
                            compactRow: !widget.navigateAfterConnect,
                            highlighted:
                                navIndex >= 0 && navIndex == _highlightedIndex,
                            onTap: () => _activateHost(host),
                            onOpenNewTab: () =>
                                _activateHost(host, forceNewTab: true),
                            onEdit: () =>
                                context.pushNamed('editHost', extra: host),
                            onDelete: () => _confirmDelete(host),
                            onShare: () => showShareHostSheet(context, host),
                            onCopy: () => _copyHost(host),
                            onHistory: () => showHistorySheet(context, host),
                          ),
                      };
                    },
                  );
                },
              ),
            ),
          ],
        );
      },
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

class _HostTile extends StatelessWidget {
  const _HostTile({
    required this.host,
    required this.onTap,
    required this.onOpenNewTab,
    required this.onEdit,
    required this.onDelete,
    required this.onShare,
    required this.onCopy,
    required this.onHistory,
    this.share,
    this.signedIn = false,
    this.jumpHostLabel,
    this.hasMissingJump = false,
    this.openCount = 0,
    this.compactRow = false,
    this.highlighted = false,
  });

  final Host host;
  final HostShareInfo? share;
  final bool signedIn;
  final String? jumpHostLabel;
  final bool hasMissingJump;
  final int openCount;
  final bool compactRow;
  final bool highlighted;
  final VoidCallback onTap;
  final VoidCallback onOpenNewTab;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onShare;
  final VoidCallback onCopy;
  final VoidCallback onHistory;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sharedIn = share != null && !share!.ownedByMe;
    final address = host.username.isEmpty
        ? '${host.hostname}:${host.port}'
        : '${host.username}@${host.hostname}:${host.port}';
    var subtitle = address;
    if (host.jumpHostId != null) {
      subtitle = hasMissingJump
          ? '$address  ·  via missing jump host'
          : '$address  ·  via ${jumpHostLabel ?? 'missing jump host'}';
    }
    if (host.persistentSession) subtitle += '  ·  tmux';

    final hasBadges = sharedIn || signedIn;
    final tile = ListTile(
      dense: compactRow,
      contentPadding: compactRow
          ? const EdgeInsets.only(left: 12, right: 4)
          : const EdgeInsets.symmetric(horizontal: 16),
      tileColor:
          highlighted ? scheme.primaryContainer.withValues(alpha: 0.38) : null,
      // Tapping the row switches to an open tab or opens a new connection.
      onTap: onTap,
      leading: Icon(
        host.authMethod == AuthMethod.sshKey ? Icons.key : Icons.dns_outlined,
        color: host.production ? kProductionRed : null,
      ),
      title: Row(
        children: [
          Flexible(child: Text(host.label, overflow: TextOverflow.ellipsis)),
          if (host.production) ...[
            const SizedBox(width: 6),
            const ProductionBadge(),
          ],
          if (openCount > 0) ...[
            const SizedBox(width: 6),
            _OpenBadge(count: openCount),
          ],
        ],
      ),
      subtitle: hasBadges
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(subtitle, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (sharedIn)
                      _ShareChip(
                        icon: Icons.people_alt_outlined,
                        label:
                            'Shared by ${share!.ownerEmail ?? 'a colleague'}',
                      )
                    else ...[
                      const _OwnerMark(),
                      if (share?.sharedOut ?? false)
                        const _ShareChip(icon: Icons.ios_share, label: 'Shared'),
                    ],
                  ],
                ),
              ],
            )
          : Text(subtitle, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!compactRow)
            IconButton(
              tooltip: openCount > 0 ? 'Switch to tab' : 'Connect',
              icon: const Icon(Icons.play_arrow),
              visualDensity: VisualDensity.compact,
              onPressed: onTap,
            ),
          PopupMenuButton<String>(
            tooltip: 'More actions',
            onSelected: (v) {
              switch (v) {
                case 'new_tab':
                  onOpenNewTab();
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
            itemBuilder: (context) => [
              if (openCount > 0)
                const PopupMenuItem(
                  value: 'new_tab',
                  child: _MenuRow(
                    icon: Icons.add_box_outlined,
                    label: 'Open in new tab',
                  ),
                ),
              if (sharedIn)
                const PopupMenuItem(
                  value: 'copy',
                  child: _MenuRow(
                    icon: Icons.copy_all_outlined,
                    label: 'Copy to my hosts',
                  ),
                )
              else ...[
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
                    color: scheme.error,
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );

    return MouseRegion(cursor: SystemMouseCursors.click, child: tile);
  }
}

/// Compact indicator showing that one or more tabs are already open for a host.
class _OpenBadge extends StatelessWidget {
  const _OpenBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: count == 1 ? 'Connected' : '$count open tabs',
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: count > 1 ? 5 : 0, vertical: 1),
        decoration: BoxDecoration(
          color: Colors.green.withValues(alpha: count > 1 ? 0.18 : 0.0),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(
                color: Colors.green,
                shape: BoxShape.circle,
              ),
            ),
            if (count > 1) ...[
              const SizedBox(width: 3),
              Text(
                '$count',
                style: const TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: Colors.green,
                ),
              ),
            ],
          ],
        ),
      ),
    );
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
