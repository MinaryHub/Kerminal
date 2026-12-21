import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../application/providers.dart';
import '../../data/ssh/key_generator.dart';
import '../../data/ssh/port_forwarder.dart' show portForwardingSupported;
import '../../domain/entities/host.dart';
import '../../domain/entities/port_forward.dart';
import '../../domain/entities/ssh_connection_request.dart';
import '../terminal/session_palette.dart';
import 'port_forward_dialog.dart';

/// Create or edit a saved host. Secrets entered here are written to the secure
/// vault by [HostService]; only non-secret metadata reaches the database.
class AddEditHostPage extends ConsumerStatefulWidget {
  const AddEditHostPage({this.existing, this.prefill, super.key});

  final Host? existing;

  /// Optional connection details from a running quick-connect tab ("Save
  /// server…"), so the user can keep a working ad-hoc session without retyping.
  final SshConnectionRequest? prefill;

  bool get isEditing => existing != null;

  @override
  ConsumerState<AddEditHostPage> createState() => _AddEditHostPageState();
}

class _AddEditHostPageState extends ConsumerState<AddEditHostPage> {
  final _formKey = GlobalKey<FormState>();

  late final TextEditingController _label;
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _user;
  late final TextEditingController _group;
  final _password = TextEditingController();
  final _privateKey = TextEditingController();
  final _passphrase = TextEditingController();
  final _groupFocus = FocusNode();

  late AuthMethod _authMethod;

  /// The host to connect through; null connects directly.
  String? _jumpHostId;

  /// Port forwards opened whenever this server is connected.
  late List<PortForward> _forwards;

  /// Run the shell in tmux so it survives disconnects.
  late bool _persistent;

  /// Production server: red warning colour.
  late bool _production;

  /// Typed into the shell after connecting.
  late final TextEditingController _startup;
  bool _obscure = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    final p = widget.prefill;
    _label = TextEditingController(
      text: e?.label ?? p?.label ?? p?.host ?? '',
    );
    _host = TextEditingController(text: e?.hostname ?? p?.host ?? '');
    _port = TextEditingController(text: (e?.port ?? p?.port ?? 22).toString());
    _user = TextEditingController(text: e?.username ?? p?.username ?? '');
    _group = TextEditingController(text: e?.groupName ?? '');
    _authMethod = e?.authMethod ??
        (p?.authKind == SshAuthKind.key
            ? AuthMethod.sshKey
            : AuthMethod.password);
    _jumpHostId = e?.jumpHostId;
    _forwards = [...?(e?.portForwards ?? p?.forwards)];
    _persistent = e?.persistentSession ?? p?.persistentSession ?? false;
    _production = e?.production ?? p?.production ?? false;
    _startup = TextEditingController(
      text: e?.startupCommand ?? p?.startupCommand ?? '',
    );
    if (e == null && p != null) {
      if (p.password != null) _password.text = p.password!;
      if (p.privateKeyPem != null) _privateKey.text = p.privateKeyPem!;
      if (p.passphrase != null) _passphrase.text = p.passphrase!;
    }
  }

  Future<void> _editForward([int? index]) async {
    final current = index == null ? null : _forwards[index];
    final result = await showPortForwardDialog(
      context,
      initial: current,
      taken: {
        for (final f in _forwards)
          if (f != current) f.localPort,
      },
    );
    if (result == null || !mounted) return;
    setState(() {
      if (index == null) {
        _forwards = [..._forwards, result];
      } else {
        _forwards = [..._forwards]..[index] = result;
      }
    });
  }

  @override
  void dispose() {
    for (final c in [
      _label,
      _host,
      _port,
      _user,
      _group,
      _password,
      _privateKey,
      _passphrase,
      _startup,
    ]) {
      c.dispose();
    }
    _groupFocus.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    try {
      final saved = await ref.read(hostServiceProvider).saveHost(
            existing: widget.existing,
            label: _label.text.trim(),
            hostname: _host.text.trim(),
            port: int.parse(_port.text.trim()),
            username: _user.text.trim(),
            groupName: _group.text.trim(),
            authMethod: _authMethod,
            password: _password.text,
            privateKeyPem: _privateKey.text,
            passphrase: _passphrase.text,
            jumpHostId: _jumpHostId,
            portForwards: _forwards,
            persistentSession: _persistent,
            production: _production,
            startupCommand: _startup.text.trim(),
          );
      // Best-effort end-to-end-encrypted upload; local save already succeeded.
      // Only owned hosts sync — shared-in hosts are read-only (copy to edit),
      // so this path only ever runs for hosts I own.
      final ownedByMe = ref.read(shareInfoProvider)[saved.id]?.ownedByMe ?? true;
      if (ownedByMe) {
        try {
          await ref.read(hostSyncServiceProvider)?.pushHost(saved);
        } catch (_) {/* offline / locked — reconciled on next sync */}
      }
      // Return to wherever the editor was opened from (the host list or a
      // terminal's sidebar); replacing the stack threw the user out of the
      // terminal.
      if (mounted) {
        if (context.canPop()) {
          context.pop();
        } else {
          context.goNamed('hosts');
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    }
  }

  Future<void> _generateKey() async {
    final comment = _user.text.trim().isEmpty
        ? 'kerminal'
        : '${_user.text.trim()}@kerminal';
    final key = const SshKeyGenerator().generateEd25519(comment: comment);
    setState(() => _privateKey.text = key.privateKeyPem);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Key generated'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'The private key was filled in below. Install this public key '
              "on the server's ~/.ssh/authorized_keys:",
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(6),
              ),
              child: SelectableText(
                key.publicKeyLine,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
          ],
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: key.publicKeyLine));
              if (context.mounted) Navigator.pop(context);
            },
            icon: const Icon(Icons.copy),
            label: const Text('Copy public key'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Future<void> _loadKeyFile() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final file = await openFile();
      if (file == null || !mounted) return;
      final text = await file.readAsString();
      if (!mounted) return;
      setState(() => _privateKey.text = text);
      messenger.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text('Loaded private key from ${file.name}'),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not read key file: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.isEditing;
    // The saved secret belongs to the saved auth method (when a credentialId
    // was actually assigned). After switching method there is nothing to keep.
    final keepSecret = editing &&
        widget.existing!.credentialId != null &&
        widget.existing!.authMethod == _authMethod;
    final secretHint =
        keepSecret ? 'Leave blank to keep the saved secret' : null;

    return Scaffold(
      appBar: AppBar(
        title: Text(editing ? 'Edit server' : 'Add server'),
        // The private-key field can push the save button well below the fold,
        // leaving no visible way to finish. Keep one in the bar as well.
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: Text(editing ? 'Save' : 'Add'),
          ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final hPad = math.max(16.0, (constraints.maxWidth - 680) / 2);
            return ListView(
              padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 24),
              children: [
                TextFormField(
                  controller: _label,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: 'Name',
                    hintText: 'Production web server',
                    helperText: 'Shown in your list — call it whatever you like',
                  ),
                  validator: (v) =>
                      (v == null || v.trim().isEmpty) ? 'Required' : null,
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextFormField(
                        controller: _host,
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(
                          labelText: 'Address',
                          hintText: 'example.com or 192.168.0.10',
                        ),
                        autocorrect: false,
                        validator: (v) => (v == null || v.trim().isEmpty)
                            ? 'Required'
                            : null,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextFormField(
                        controller: _port,
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(labelText: 'Port'),
                        keyboardType: TextInputType.number,
                        validator: (v) {
                          final n = int.tryParse(v?.trim() ?? '');
                          if (n == null || n < 1 || n > 65535) return '1-65535';
                          return null;
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _user,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: 'Username (optional)',
                    hintText: 'Defaults to the current user',
                  ),
                  autocorrect: false,
                ),
                const SizedBox(height: 20),
                SegmentedButton<AuthMethod>(
                  segments: const [
                    ButtonSegment(
                      value: AuthMethod.password,
                      label: Text('Password'),
                      icon: Icon(Icons.password),
                    ),
                    ButtonSegment(
                      value: AuthMethod.sshKey,
                      label: Text('SSH Key'),
                      icon: Icon(Icons.key),
                    ),
                  ],
                  selected: {_authMethod},
                  onSelectionChanged: (s) =>
                      setState(() => _authMethod = s.first),
                ),
                const SizedBox(height: 16),
                if (_authMethod == AuthMethod.password)
                  TextFormField(
                    controller: _password,
                    obscureText: _obscure,
                    decoration: InputDecoration(
                      labelText: 'Password (optional for 2FA / prompt login)',
                      hintText: secretHint,
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscure ? Icons.visibility : Icons.visibility_off,
                        ),
                        onPressed: () => setState(() => _obscure = !_obscure),
                      ),
                    ),
                  )
                else ...[
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: _loadKeyFile,
                        icon: const Icon(Icons.file_open_outlined),
                        label: const Text('Load key file…'),
                      ),
                      TextButton.icon(
                        onPressed: _generateKey,
                        icon: const Icon(Icons.auto_awesome),
                        label: const Text('Create a new key for me'),
                      ),
                    ],
                  ),
                  TextFormField(
                    controller: _privateKey,
                    decoration: InputDecoration(
                      labelText: 'Private key (PEM)',
                      hintText: secretHint ??
                          '-----BEGIN OPENSSH PRIVATE KEY-----',
                      alignLabelWithHint: true,
                    ),
                    minLines: 4,
                    maxLines: 8,
                    validator: (v) {
                      if (!keepSecret && (v == null || v.trim().isEmpty)) {
                        return 'Paste a private key';
                      }
                      return null;
                    },
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _passphrase,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'Passphrase (optional)',
                    ),
                  ),
                ],
                const Divider(height: 32),
                Text(
                  'Advanced options',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 12),
                RawAutocomplete<String>(
                  textEditingController: _group,
                  focusNode: _groupFocus,
                  optionsBuilder: (value) {
                    final groups = ref.read(groupsProvider);
                    final q = value.text.trim().toLowerCase();
                    if (q.isEmpty) return groups;
                    return groups.where((g) => g.toLowerCase().contains(q));
                  },
                  fieldViewBuilder:
                      (context, controller, focusNode, onFieldSubmitted) {
                    return TextFormField(
                      controller: controller,
                      focusNode: focusNode,
                      decoration: const InputDecoration(
                        labelText: 'Group (optional)',
                        hintText: 'Leave empty for "$kDefaultGroup"',
                        suffixIcon: Icon(Icons.arrow_drop_down),
                      ),
                      onFieldSubmitted: (_) => onFieldSubmitted(),
                    );
                  },
                  optionsViewBuilder: (context, onSelected, options) {
                    return Align(
                      alignment: Alignment.topLeft,
                      child: Material(
                        elevation: 4,
                        borderRadius: BorderRadius.circular(8),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxHeight: 220,
                            maxWidth: 560,
                          ),
                          child: ListView(
                            shrinkWrap: true,
                            padding: EdgeInsets.zero,
                            children: [
                              for (final o in options)
                                ListTile(
                                  dense: true,
                                  leading: const Icon(Icons.folder_outlined),
                                  title: Text(o),
                                  onTap: () => onSelected(o),
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 12),
                _JumpHostField(
                  selfId: widget.existing?.id,
                  value: _jumpHostId,
                  onChanged: (id) => setState(() => _jumpHostId = id),
                ),
                const SizedBox(height: 12),
                _ForwardsSection(
                  forwards: _forwards,
                  onAdd: () => _editForward(),
                  onEdit: _editForward,
                  onRemove: (i) =>
                      setState(() => _forwards = [..._forwards]..removeAt(i)),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _startup,
                  minLines: 1,
                  maxLines: 4,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.multiline,
                  style: const TextStyle(fontFamily: 'monospace'),
                  decoration: const InputDecoration(
                    labelText: 'Run after connecting (optional)',
                    hintText: 'cd /srv/app && git status',
                    helperText: 'Typed into the shell once it starts. With '
                        '"Keep session alive" it runs only in a new session.',
                    helperMaxLines: 2,
                    prefixIcon: Icon(Icons.play_arrow_outlined),
                  ),
                ),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  secondary: const Icon(Icons.all_inclusive),
                  title: const Text('Keep session alive (tmux)'),
                  subtitle: const Text(
                    'Your shell keeps running on the server when the connection '
                    'drops or the tab closes; connecting again picks up where '
                    'you left off. Needs tmux on the server.',
                  ),
                  value: _persistent,
                  onChanged: (v) => setState(() => _persistent = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    Icons.warning_amber_rounded,
                    color: _production ? kProductionRed : null,
                  ),
                  title: const Text('Production server'),
                  subtitle: const Text(
                    'Shown in red with a PROD label in the list, the tab and the '
                    'terminal, so you always know when a command counts.',
                  ),
                  value: _production,
                  onChanged: (v) => setState(() => _production = v),
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _saving ? null : _save,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save),
                  label: Text(editing ? 'Save changes' : 'Add server'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Picks another saved server to connect through (a bastion), or Direct.
///
/// Servers that already connect through this one are left out: choosing one
/// would make a loop that can never connect.
class _JumpHostField extends ConsumerWidget {
  const _JumpHostField({
    required this.selfId,
    required this.value,
    required this.onChanged,
  });

  final String? selfId;
  final String? value;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hosts = ref.watch(hostsProvider).asData?.value ?? const <Host>[];
    final byId = {for (final h in hosts) h.id: h};

    bool goesThroughSelf(Host h) {
      if (selfId == null) return false;
      String? id = h.id;
      for (var hop = 0; id != null && hop <= 8; hop++) {
        if (id == selfId) return true;
        id = byId[id]?.jumpHostId;
      }
      return false;
    }

    final choices = hosts.where((h) => !goesThroughSelf(h)).toList()
      ..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));
    final missing = value != null && !byId.containsKey(value);

    String address(Host h) => h.username.isEmpty
        ? '${h.hostname}:${h.port}'
        : '${h.username}@${h.hostname}:${h.port}';

    return DropdownButtonFormField<String?>(
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: 'Connect through (jump host)',
        helperText: missing
            ? 'The saved jump host is not on this device — pick another'
            : 'For servers reachable only via a bastion (ssh -J)',
        helperStyle: missing
            ? TextStyle(color: Theme.of(context).colorScheme.error)
            : null,
        prefixIcon: const Icon(Icons.alt_route),
      ),
      items: [
        const DropdownMenuItem<String?>(
          value: null,
          child: Text('Direct (no jump host)'),
        ),
        if (missing)
          DropdownMenuItem<String?>(
            value: value,
            child: const Text('Missing jump host'),
          ),
        for (final h in choices)
          DropdownMenuItem<String?>(
            value: h.id,
            child: Text(
              '${h.label}  ·  ${address(h)}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: onChanged,
    );
  }
}

/// The server's port forwards, opened automatically on every connect.
class _ForwardsSection extends StatelessWidget {
  const _ForwardsSection({
    required this.forwards,
    required this.onAdd,
    required this.onEdit,
    required this.onRemove,
  });

  final List<PortForward> forwards;
  final VoidCallback onAdd;
  final ValueChanged<int> onEdit;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.swap_horiz, color: scheme.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'Port forwarding',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            TextButton.icon(
              onPressed: onAdd,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('Add forward'),
            ),
          ],
        ),
        if (forwards.isEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 36),
            child: Text(
              portForwardingSupported
                  ? 'None. Opened automatically each time you connect.'
                  : 'Opened on desktop and mobile apps; not in the browser.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        for (var i = 0; i < forwards.length; i++)
          ListTile(
            dense: true,
            contentPadding: const EdgeInsets.only(left: 36),
            title: Text(forwards[i].title),
            subtitle: forwards[i].label.isEmpty
                ? null
                : Text(forwards[i].route),
            onTap: () => onEdit(i),
            trailing: IconButton(
              tooltip: 'Remove',
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => onRemove(i),
            ),
          ),
      ],
    );
  }
}
