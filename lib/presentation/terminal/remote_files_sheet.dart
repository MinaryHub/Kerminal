import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/ssh/remote_path.dart';
import '../../data/ssh/sftp_service.dart';

/// Remote file browser for a connected session (SFTP over the same connection).
///
/// Opened full-screen rather than as a small sheet: browsing a filesystem needs
/// room, and on a phone a half-height list is unusable.
Future<void> showRemoteFiles(
  BuildContext context, {
  required SftpService sftp,
  required String title,
}) =>
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => _RemoteFilesPage(sftp: sftp, title: title),
      ),
    );

class _RemoteFilesPage extends StatefulWidget {
  const _RemoteFilesPage({required this.sftp, required this.title});

  final SftpService sftp;
  final String title;

  @override
  State<_RemoteFilesPage> createState() => _RemoteFilesPageState();
}

class _RemoteFilesPageState extends State<_RemoteFilesPage> {
  /// Starts as '.', which the server resolves to the home directory; replaced
  /// by the absolute path as soon as it is known, so joins and breadcrumbs are
  /// never built on a relative path.
  String _path = '.';
  List<RemoteEntry>? _entries;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _open('.');
  }

  Future<void> _open(String path) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final resolved = await widget.sftp.resolve(path);
      final entries = await widget.sftp.list(resolved);
      if (!mounted) return;
      setState(() {
        _path = resolved;
        _entries = entries;
      });
    } on SftpFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Runs a transfer behind a dialog with a progress bar and a Cancel button.
  /// Returns null when the user cancelled.
  Future<T?> _withProgress<T>(
    String title,
    Future<T> Function(TransferProgress onProgress, TransferControl control)
        transfer,
  ) async {
    final control = TransferControl();
    final progress = ValueNotifier<(int, int?)>((0, null));
    final dialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _TransferDialog(
        title: title,
        progress: progress,
        onCancel: control.cancel,
      ),
    );
    try {
      return await transfer((done, total) => progress.value = (done, total),
          control);
    } on TransferCancelled {
      return null;
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      await dialog;
      progress.dispose();
    }
  }

  Future<void> _download(RemoteEntry entry) async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final data = await _withProgress(
        'Downloading ${entry.name}',
        (onProgress, control) => widget.sftp.readFile(
          entry.path,
          onProgress: onProgress,
          control: control,
        ),
      );
      if (data == null) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Download cancelled.')),
        );
        return;
      }
      final saved = await _saveLocally(entry.name, data);
      messenger.showSnackBar(
        SnackBar(content: Text(saved == null ? 'Save cancelled.' : 'Saved to $saved')),
      );
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not save: $e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Writes [data] locally, returning where it went, or null if cancelled.
  ///
  /// Desktop gets a real save dialog; mobile has no such picker, so the file
  /// goes to the app's documents directory and the path is reported instead of
  /// silently disappearing.
  Future<String?> _saveLocally(String name, Uint8List data) async {
    final isDesktop = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.linux);
    if (isDesktop) {
      final location = await getSaveLocation(suggestedName: name);
      if (location == null) return null;
      await XFile.fromData(data, name: name).saveTo(location.path);
      return location.path;
    }
    final dir = await getApplicationDocumentsDirectory();
    final path = await _freePath(dir.path, name);
    await XFile.fromData(data, name: name).saveTo(path);
    return path;
  }

  /// `dir/name`, or `dir/name (1).ext`, `(2)`… when that file exists, so a
  /// download on a phone (where there is no save dialog) never silently
  /// replaces an earlier one.
  Future<String> _freePath(String dir, String name) async {
    Future<bool> exists(String p) async {
      try {
        await XFile(p).length();
        return true;
      } catch (_) {
        return false;
      }
    }

    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    var candidate = '$dir/$name';
    for (var i = 1; await exists(candidate) && i < 1000; i++) {
      candidate = '$dir/$stem ($i)$ext';
    }
    return candidate;
  }

  Future<void> _upload() async {
    final picked = await openFile();
    if (picked == null || !mounted) return;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final target = RemotePath.join(_path, picked.name);
      if (await widget.sftp.exists(target)) {
        if (!mounted) return;
        final replace = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Replace "${picked.name}"?'),
            content: const Text(
              'A file with this name already exists in this folder on the '
              'server.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Replace'),
              ),
            ],
          ),
        );
        if (replace != true) return;
      }
      final total = await picked.length();
      final done = await _withProgress(
        'Uploading ${picked.name}',
        (onProgress, control) async {
          await widget.sftp.writeFile(
            target,
            picked.openRead(),
            total: total,
            onProgress: onProgress,
            control: control,
          );
          return true;
        },
      );
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            done == true ? 'Uploaded ${picked.name}' : 'Upload cancelled.',
          ),
        ),
      );
      await _open(_path);
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (e) {
      // Reading the local file can fail too (permissions, file gone).
      messenger.showSnackBar(SnackBar(content: Text('Could not upload: $e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmDelete(RemoteEntry entry) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${entry.name}"?'),
        content: Text(
          entry.isDirectory
              // rmdir only removes empty directories, and saying so up front
              // beats a cryptive "failure" afterwards.
              ? 'Only empty folders can be deleted. This cannot be undone.'
              : 'This deletes the file on the server. This cannot be undone.',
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
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await widget.sftp.delete(entry);
      await _open(_path);
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _rename(RemoteEntry entry) async {
    final name = await _askName('Rename', initial: entry.name);
    if (name == null || name == entry.name || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await widget.sftp.rename(entry.path, RemotePath.join(_path, name));
      await _open(_path);
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _newFolder() async {
    final name = await _askName('New folder');
    if (name == null || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await widget.sftp.createDirectory(RemotePath.join(_path, name));
      await _open(_path);
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<String?> _askName(String title, {String initial = ''}) {
    final controller = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Name'),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, controller.text.trim()),
            child: const Text('OK'),
          ),
        ],
      ),
    ).then((v) => (v == null || v.isEmpty) ? null : v);
  }

  @override
  Widget build(BuildContext context) {
    final entries = _entries;
    return Scaffold(
      appBar: AppBar(
        title: Text('Files · ${widget.title}'),
        actions: [
          IconButton(
            tooltip: 'New folder',
            icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: _busy ? null : _newFolder,
          ),
          IconButton(
            tooltip: 'Upload a file here',
            icon: const Icon(Icons.upload_file),
            onPressed: _busy ? null : _upload,
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: _busy ? null : () => _open(_path),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(40),
          child: _PathBar(
            path: _path,
            onNavigate: _busy ? null : _open,
          ),
        ),
      ),
      body: Column(
        children: [
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            MaterialBanner(
              backgroundColor: Theme.of(context).colorScheme.errorContainer,
              leading: const Icon(Icons.error_outline),
              content: Text(_error!),
              actions: [
                TextButton(
                  onPressed: () => _open(_path),
                  child: const Text('Try again'),
                ),
              ],
            ),
          Expanded(
            child: entries == null
                ? const SizedBox()
                : entries.isEmpty
                    ? const Center(child: Text('This folder is empty'))
                    : ListView.builder(
                        itemCount: entries.length,
                        itemBuilder: (context, i) {
                          final e = entries[i];
                          return ListTile(
                            leading: Icon(
                              e.isDirectory
                                  ? Icons.folder_outlined
                                  : Icons.insert_drive_file_outlined,
                            ),
                            title: Text(e.name),
                            subtitle: Text(_describe(e)),
                            onTap: _busy
                                ? null
                                : () => e.isDirectory
                                    ? _open(e.path)
                                    : _download(e),
                            trailing: PopupMenuButton<String>(
                              tooltip: 'More actions',
                              onSelected: (v) {
                                switch (v) {
                                  case 'download':
                                    _download(e);
                                  case 'rename':
                                    _rename(e);
                                  case 'delete':
                                    _confirmDelete(e);
                                }
                              },
                              itemBuilder: (context) => [
                                if (!e.isDirectory)
                                  const PopupMenuItem(
                                    value: 'download',
                                    child: Text('Download'),
                                  ),
                                const PopupMenuItem(
                                  value: 'rename',
                                  child: Text('Rename'),
                                ),
                                const PopupMenuItem(
                                  value: 'delete',
                                  child: Text('Delete'),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }

  String _describe(RemoteEntry e) {
    if (e.isDirectory) return 'Folder';
    final parts = <String>[
      if (e.size != null) _formatSize(e.size!),
      if (e.modified != null) _formatDate(e.modified!),
    ];
    return parts.isEmpty ? 'File' : parts.join('  ·  ');
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var value = bytes / 1024;
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
  }

  static String _formatDate(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }
}

/// Breadcrumb bar. Every level is tappable, so getting back up does not mean
/// pressing "up" repeatedly.
class _PathBar extends StatelessWidget {
  const _PathBar({required this.path, required this.onNavigate});

  final String path;
  final ValueChanged<String>? onNavigate;

  @override
  Widget build(BuildContext context) {
    // Before the first listing resolves we only know '.', which has no
    // meaningful breadcrumb.
    if (path == '.') {
      return const SizedBox(
        height: 40,
        child: Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: Text('Home'),
          ),
        ),
      );
    }
    final crumbs = RemotePath.breadcrumbs(path);
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Up one level',
            icon: const Icon(Icons.arrow_upward, size: 18),
            onPressed: onNavigate == null || path == RemotePath.root
                ? null
                : () => onNavigate!(RemotePath.parent(path)),
          ),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: Row(
                children: [
                  for (final c in crumbs) ...[
                    TextButton(
                      onPressed:
                          onNavigate == null ? null : () => onNavigate!(c.path),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                        visualDensity: VisualDensity.compact,
                      ),
                      child: Text(c.name),
                    ),
                    if (c != crumbs.last)
                      const Icon(Icons.chevron_right, size: 14),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Progress for one transfer: a bar (indeterminate until the size is known),
/// bytes done of total, and Cancel.
class _TransferDialog extends StatelessWidget {
  const _TransferDialog({
    required this.title,
    required this.progress,
    required this.onCancel,
  });

  final String title;
  final ValueListenable<(int, int?)> progress;
  final VoidCallback onCancel;

  static String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
      content: ValueListenableBuilder<(int, int?)>(
        valueListenable: progress,
        builder: (context, value, _) {
          final (done, total) = value;
          final fraction =
              total != null && total > 0 ? (done / total).clamp(0.0, 1.0) : null;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: fraction),
              const SizedBox(height: 12),
              Text(
                total != null && total > 0
                    ? '${_size(done)} of ${_size(total)}'
                        ' · ${(fraction! * 100).toStringAsFixed(0)}%'
                    : _size(done),
              ),
            ],
          );
        },
      ),
      actions: [
        TextButton(onPressed: onCancel, child: const Text('Cancel')),
      ],
    );
  }
}
