import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../domain/entities/port_forward.dart';

/// Common things people forward, so the usual case is one tap.
const _presets = [
  PortForward(label: 'Web', localPort: 8080, remotePort: 80),
  PortForward(label: 'PostgreSQL', localPort: 5432, remotePort: 5432),
  PortForward(label: 'MySQL', localPort: 3306, remotePort: 3306),
  PortForward(label: 'Redis', localPort: 6379, remotePort: 6379),
];

/// Asks for a port forward. Returns null when cancelled.
///
/// [taken] are local ports already used by other forwards of the same host,
/// refused here so the clash is caught before connecting.
Future<PortForward?> showPortForwardDialog(
  BuildContext context, {
  PortForward? initial,
  Set<int> taken = const {},
}) =>
    showDialog<PortForward>(
      context: context,
      builder: (_) => _PortForwardDialog(initial: initial, taken: taken),
    );

class _PortForwardDialog extends StatefulWidget {
  const _PortForwardDialog({
    required this.initial,
    required this.taken,
  });

  final PortForward? initial;
  final Set<int> taken;

  @override
  State<_PortForwardDialog> createState() => _PortForwardDialogState();
}

class _PortForwardDialogState extends State<_PortForwardDialog> {
  final _form = GlobalKey<FormState>();
  late final _label = TextEditingController(text: widget.initial?.label);
  late final _local =
      TextEditingController(text: widget.initial?.localPort.toString());
  late final _host = TextEditingController(
    text: widget.initial?.remoteHost ?? 'localhost',
  );
  late final _remote =
      TextEditingController(text: widget.initial?.remotePort.toString());

  @override
  void dispose() {
    for (final c in [_label, _local, _host, _remote]) {
      c.dispose();
    }
    super.dispose();
  }

  void _apply(PortForward p) => setState(() {
        _label.text = p.label;
        _local.text = '${p.localPort}';
        _host.text = p.remoteHost;
        _remote.text = '${p.remotePort}';
      });

  String? _port(String? v, {bool local = false}) {
    final n = int.tryParse(v?.trim() ?? '');
    if (!PortForward.validPort(n)) return '1–65535';
    if (local && widget.taken.contains(n)) return 'Already forwarded';
    return null;
  }

  void _submit() {
    if (!_form.currentState!.validate()) return;
    Navigator.pop(
      context,
      PortForward(
        label: _label.text.trim(),
        localPort: int.parse(_local.text.trim()),
        remoteHost:
            _host.text.trim().isEmpty ? 'localhost' : _host.text.trim(),
        remotePort: int.parse(_remote.text.trim()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final digits = [FilteringTextInputFormatter.digitsOnly];
    return AlertDialog(
      title: Text(widget.initial == null ? 'Add port forward' : 'Edit port forward'),
      content: SizedBox(
        width: 420,
        child: Form(
          key: _form,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Open a port on this device that leads to a port the '
                  'server can reach — e.g. a database that only listens on '
                  "the server's localhost.",
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (widget.initial == null) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final p in _presets)
                        ActionChip(
                          label: Text(p.label),
                          onPressed: () => _apply(p),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                TextFormField(
                  controller: _label,
                  decoration: const InputDecoration(
                    labelText: 'Name (optional)',
                    hintText: 'Postgres',
                  ),
                ),
                const SizedBox(height: 8),
                TextFormField(
                  controller: _local,
                  autofocus: widget.initial == null,
                  keyboardType: TextInputType.number,
                  inputFormatters: digits,
                  decoration: const InputDecoration(
                    labelText: 'Local port (this device)',
                    hintText: '8080',
                    prefixText: 'localhost:',
                  ),
                  validator: (v) => _port(v, local: true),
                ),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextFormField(
                        controller: _host,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: 'Destination (from the server)',
                          helperText: 'localhost = the server itself',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: TextFormField(
                        controller: _remote,
                        keyboardType: TextInputType.number,
                        inputFormatters: digits,
                        decoration: const InputDecoration(
                          labelText: 'Port',
                          hintText: '80',
                        ),
                        validator: _port,
                        onFieldSubmitted: (_) => _submit(),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.initial == null ? 'Add' : 'Save'),
        ),
      ],
    );
  }
}
