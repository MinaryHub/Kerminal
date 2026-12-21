import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/snippets.dart';
import 'session_palette.dart';

/// Lists saved commands; tapping one returns it for the terminal to type
/// (without Enter, so it can be checked or edited first), while the Run button
/// appends `\r` to execute immediately. Commands are added, edited and deleted
/// here too.
Future<String?> showSnippetsSheet(
  BuildContext context, {
  bool production = false,
}) =>
    showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _SnippetsSheet(production: production),
    );

class _SnippetsSheet extends ConsumerStatefulWidget {
  const _SnippetsSheet({required this.production});

  final bool production;

  @override
  ConsumerState<_SnippetsSheet> createState() => _SnippetsSheetState();
}

class _SnippetsSheetState extends ConsumerState<_SnippetsSheet> {
  String _query = '';

  Future<({String command, String label})?> _edit(
    BuildContext context, {
    String initialCommand = '',
    String initialLabel = '',
  }) =>
      showDialog<({String command, String label})>(
        context: context,
        builder: (_) => _EditDialog(
          initialCommand: initialCommand,
          initialLabel: initialLabel,
        ),
      );

  Future<String?> _resolveCommand(String template) async {
    final vars = extractSnippetVariables(template);
    if (vars.isEmpty) return template;
    final values = await showDialog<Map<String, String>>(
      context: context,
      builder: (_) => _VariablesDialog(template: template, variables: vars),
    );
    if (values == null) return null;
    return fillSnippetVariables(template, values);
  }

  Future<void> _pick(int index, String template, {required bool run}) async {
    final notifier = ref.read(snippetsProvider.notifier);
    final resolved = await _resolveCommand(template);
    if (resolved == null || !mounted) return;
    if (run && widget.production) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Row(
            children: [
              ProductionBadge(),
              SizedBox(width: 8),
              Flexible(child: Text('Run on production?')),
            ],
          ),
          content: SelectableText(
            resolved,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: kProductionRed),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Run'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await notifier.markUsed(index);
    if (!mounted) return;
    Navigator.pop(context, run ? '$resolved\r' : resolved);
  }

  @override
  Widget build(BuildContext context) {
    final snippets = ref.watch(snippetsProvider);
    final notifier = ref.read(snippetsProvider.notifier);
    final labels = notifier.labels;
    final scheme = Theme.of(context).colorScheme;
    final q = _query.trim().toLowerCase();

    final visible = <int>[
      for (var i = 0; i < snippets.length; i++)
        if (q.isEmpty ||
            snippets[i].toLowerCase().contains(q) ||
            (labels[snippets[i]]?.toLowerCase().contains(q) ?? false))
          i,
    ];

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.75,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  'Saved commands',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                subtitle: const Text(
                  'Tap to type it in — or press ▶ to run immediately.',
                ),
                trailing: FilledButton.tonalIcon(
                  onPressed: () async {
                    final res = await _edit(context);
                    if (res != null) {
                      await notifier.add(res.command, label: res.label);
                    }
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('Add'),
                ),
              ),
              if (snippets.length >= 3)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: TextField(
                    autocorrect: false,
                    decoration: InputDecoration(
                      isDense: true,
                      prefixIcon: const Icon(Icons.search, size: 18),
                      hintText: 'Filter saved commands',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
              const Divider(height: 1),
              if (snippets.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'No saved commands yet. Save the long ones you type '
                    'often — use {{name}} or {{port=8080}} for values you '
                    'fill in each time.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                )
              else if (visible.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'Nothing matches "$_query".',
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: visible.length,
                    itemBuilder: (context, pos) {
                      final i = visible[pos];
                      final cmd = snippets[i];
                      final label = labels[cmd];
                      return ListTile(
                        leading: const Icon(Icons.terminal, size: 20),
                        title: label != null
                            ? Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              )
                            : Text(
                                cmd,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontFamily: 'monospace'),
                              ),
                        subtitle: label != null
                            ? Text(
                                cmd,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontFamily: 'monospace'),
                              )
                            : null,
                        onTap: () => _pick(i, cmd, run: false),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: 'Run now',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.play_arrow_outlined),
                              onPressed: () => _pick(i, cmd, run: true),
                            ),
                            PopupMenuButton<String>(
                              tooltip: 'More',
                              onSelected: (action) async {
                                if (action == 'edit') {
                                  final res = await _edit(
                                    context,
                                    initialCommand: cmd,
                                    initialLabel: label ?? '',
                                  );
                                  if (res != null) {
                                    await notifier.replace(
                                      i,
                                      res.command,
                                      label: res.label,
                                    );
                                    if (mounted) setState(() {});
                                  }
                                } else if (action == 'delete') {
                                  await notifier.remove(i);
                                }
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: 'edit',
                                  child: Text('Edit'),
                                ),
                                PopupMenuItem(
                                  value: 'delete',
                                  child: Text('Delete'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EditDialog extends StatefulWidget {
  const _EditDialog({
    required this.initialCommand,
    required this.initialLabel,
  });

  final String initialCommand;
  final String initialLabel;

  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  late final _label = TextEditingController(text: widget.initialLabel);
  late final _command = TextEditingController(text: widget.initialCommand);

  @override
  void dispose() {
    _label.dispose();
    _command.dispose();
    super.dispose();
  }

  void _save() {
    if (_command.text.trim().isEmpty) return;
    Navigator.pop(
      context,
      (command: _command.text, label: _label.text.trim()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.initialCommand.isEmpty ? 'Save a command' : 'Edit command',
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _label,
              decoration: const InputDecoration(
                labelText: 'Name (optional)',
                hintText: 'Restart Nginx',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _command,
              autofocus: true,
              minLines: 1,
              maxLines: 5,
              maxLength: SnippetsController.maxLength,
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: const InputDecoration(
                labelText: 'Command',
                hintText: 'sudo systemctl restart {{service=nginx}}',
                helperText: 'Use {{var}} or {{var=default}} for placeholders',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _save,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _VariablesDialog extends StatefulWidget {
  const _VariablesDialog({required this.template, required this.variables});

  final String template;
  final List<SnippetVariable> variables;

  @override
  State<_VariablesDialog> createState() => _VariablesDialogState();
}

class _VariablesDialogState extends State<_VariablesDialog> {
  late final Map<String, TextEditingController> _controllers = {
    for (final v in widget.variables)
      v.name: TextEditingController(text: v.defaultValue),
  };

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    Navigator.pop(context, {
      for (final e in _controllers.entries) e.key: e.value.text,
    });
  }

  @override
  Widget build(BuildContext context) {
    final preview = fillSnippetVariables(widget.template, {
      for (final e in _controllers.entries) e.key: e.value.text,
    });
    return AlertDialog(
      title: const Text('Fill command parameters'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < widget.variables.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              TextField(
                controller: _controllers[widget.variables[i].name],
                autofocus: i == 0,
                autocorrect: false,
                style: const TextStyle(fontFamily: 'monospace'),
                decoration: InputDecoration(
                  labelText: widget.variables[i].name,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: i == widget.variables.length - 1
                    ? (_) => _submit()
                    : null,
              ),
            ],
            const SizedBox(height: 12),
            Text(
              preview,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                  ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Insert'),
        ),
      ],
    );
  }
}
