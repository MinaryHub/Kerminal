import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../application/update_providers.dart';
import '../../data/ssh/ssh_config_reader.dart';
import '../terminal/tab_restore.dart';
import 'history_sheets.dart';
import 'host_list_view.dart';
import 'import_ssh_config_sheet.dart';

/// Home screen: the saved-host list (search, groups, one-click connect).
/// Connecting opens a terminal session and switches to the terminal workspace,
/// where this list is available as a collapsible left sidebar.
class HostListPage extends ConsumerStatefulWidget {
  const HostListPage({super.key});

  @override
  ConsumerState<HostListPage> createState() => _HostListPageState();
}

class _HostListPageState extends ConsumerState<HostListPage> {
  @override
  void initState() {
    super.initState();
    // The app starts here, so this is where last run's tabs come back.
    WidgetsBinding.instance.addPostFrameCallback((_) => _restoreTabs());
  }

  Future<void> _restoreTabs() async {
    final n = await restoreOpenTabs(ref);
    if (n == 0 || !mounted) return;
    GoRouter.of(context).goNamed('terminal');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Servers'),
        actions: [
          IconButton(
            tooltip: 'Connect without saving',
            icon: const Icon(Icons.bolt),
            onPressed: () => context.pushNamed('connect'),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: ref.watch(updateCheckProvider).maybeWhen(
                  data: (info) => (info?.updateAvailable ?? false)
                      ? const Badge(child: Icon(Icons.settings_outlined))
                      : const Icon(Icons.settings_outlined),
                  orElse: () => const Icon(Icons.settings_outlined),
                ),
            onPressed: () => context.pushNamed('settings'),
          ),
          // "Recently deleted" used to be a bare trash icon in the bar, which
          // reads as "delete something" — the opposite of what it does. In a
          // labelled menu the wording carries the meaning, and tooltips are
          // invisible on touch anyway.
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (v) {
              switch (v) {
                case 'trash':
                  showTrashSheet(context);
                case 'import':
                  showImportSshConfigSheet(context);
              }
            },
            itemBuilder: (context) => [
              // Only on desktop: phones have no accessible ~/.ssh, so the entry
              // would lead to a dead end.
              if (sshConfigImportSupported)
                const PopupMenuItem(
                  value: 'import',
                  child: Row(
                    children: [
                      Icon(Icons.download_outlined, size: 18),
                      SizedBox(width: 12),
                      Text('Import from ~/.ssh/config'),
                    ],
                  ),
                ),
              const PopupMenuItem(
                value: 'trash',
                child: Row(
                  children: [
                    Icon(Icons.restore_from_trash_outlined, size: 18),
                    SizedBox(width: 12),
                    Text('Restore a deleted server'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: const HostListView(navigateAfterConnect: true),
      // Labelled rather than a bare "+": the main action on an empty-ish list
      // should say what it adds.
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => context.pushNamed('newHost'),
        icon: const Icon(Icons.add),
        label: const Text('Add server'),
      ),
    );
  }
}
