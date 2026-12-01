import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/snippets.dart';

/// Lists saved commands; tapping one returns it for the terminal to type
/// (without Enter, so it can be checked or edited first). Commands are added,
/// edited and deleted here too.
Future<String?> showSnippetsSheet(BuildContext context) =>
    showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => const _SnippetsSheet(),
    );

class _SnippetsSheet extends ConsumerWidget {
  const _SnippetsSheet();

  Future<String?> _edit(BuildContext context, {String initial = ''}) =>
      showDialog<String>(
        context: context,
        builder: (_) => _EditDialog(initial: initial),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snippets = ref.watch(snippetsProvider);
    final notifier = ref.read(snippetsProvider.notifier);
    final scheme = Theme.of(context).colorScheme;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'Saved commands',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              subtitle: const Text('Tap to type it in — Enter runs it.'),
              trailing: FilledButton.tonalIcon(
                onPressed: () async {
                  final text = await _edit(context);
                  if (text != null) await notifier.add(text);
                },
                icon: const Icon(Icons.add),
                label: const Text('Add'),
              ),
            ),
            const Divider(height: 1),
            if (snippets.isEmpty)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'No saved commands yet. Save the long ones you type '
                  'often — they are kept on this device.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: snippets.length,
                  itemBuilder: (context, i) => ListTile(
                    leading: const Icon(Icons.terminal, size: 20),
                    title: Text(
                      snippets[i],
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                    onTap: () {
                      final text = snippets[i];
                      notifier.markUsed(i);
                      Navigator.pop(context, text);
                    },
                    trailing: PopupMenuButton<String>(
                      tooltip: 'More',
                      onSelected: (action) async {
                        if (action == 'edit') {
                          final text =
                              await _edit(context, initial: snippets[i]);
                          if (text != null) await notifier.replace(i, text);
                        } else if (action == 'delete') {
                          await notifier.remove(i);
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'edit', child: Text('Edit')),
                        PopupMenuItem(value: 'delete', child: Text('Delete')),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _EditDialog extends StatefulWidget {
  const _EditDialog({required this.initial});

  final String initial;

  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.initial.isEmpty ? 'Save a command' : 'Edit command'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        minLines: 1,
        maxLines: 5,
        maxLength: SnippetsController.maxLength,
        style: const TextStyle(fontFamily: 'monospace'),
        decoration: const InputDecoration(
          hintText: 'sudo systemctl restart nginx',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
