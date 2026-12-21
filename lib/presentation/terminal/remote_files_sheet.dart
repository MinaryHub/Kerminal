import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/ssh/remote_path.dart';
import '../../data/ssh/sftp_service.dart';

/// Maximum file size offered for in-app text preview / editing (512 KB).
const int kMaxTextPreviewBytes = 512 * 1024;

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

/// Validates a single file or folder name entered in a dialog (no path
/// separators or `.` / `..` traversal). Returns an error message, or null.
String? validateRemoteEntryName(String raw) {
  final name = raw.trim();
  if (name.isEmpty) return 'Enter a name';
  if (name == '.' || name == '..') return 'Reserved folder name';
  if (name.contains('/') || name.contains('\x00')) {
    return 'Name cannot contain "/"';
  }
  return null;
}

/// Heuristic check for binary files (NUL byte within the first 8 KB).
bool looksLikeBinaryBytes(Uint8List bytes) {
  final limit = bytes.length < 8192 ? bytes.length : 8192;
  for (var i = 0; i < limit; i++) {
    if (bytes[i] == 0) return true;
  }
  return false;
}

/// Filters and sorts a directory listing according to user controls.
List<RemoteEntry> filterAndSortEntries(
  List<RemoteEntry> entries, {
  String query = '',
  bool showHidden = true,
  RemoteSort sort = RemoteSort.name,
}) {
  final q = query.trim().toLowerCase();
  final filtered = entries.where((e) {
    if (!showHidden && e.name.startsWith('.')) return false;
    if (q.isNotEmpty && !e.name.toLowerCase().contains(q)) return false;
    return true;
  }).toList();

  filtered.sort((a, b) {
    if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
    switch (sort) {
      case RemoteSort.name:
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      case RemoteSort.size:
        final cmp = (b.size ?? -1).compareTo(a.size ?? -1);
        return cmp != 0
            ? cmp
            : a.name.toLowerCase().compareTo(b.name.toLowerCase());
      case RemoteSort.modified:
        final am = a.modified?.millisecondsSinceEpoch ?? -1;
        final bm = b.modified?.millisecondsSinceEpoch ?? -1;
        final cmp = bm.compareTo(am);
        return cmp != 0
            ? cmp
            : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    }
  });
  return filtered;
}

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

  bool _searchOpen = false;
  final _searchController = TextEditingController();
  String _query = '';
  bool _showHidden = true;
  RemoteSort _sort = RemoteSort.name;

  @override
  void initState() {
    super.initState();
    _open('.');
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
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
        if (_path != resolved) {
          _query = '';
          _searchController.clear();
        }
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
    var dialogOpen = true;
    final dialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _TransferDialog(
        title: title,
        progress: progress,
        onCancel: control.cancel,
      ),
    ).whenComplete(() => dialogOpen = false);
    try {
      return await transfer(
        (done, total) => progress.value = (done, total),
        control,
      );
    } on TransferCancelled {
      return null;
    } finally {
      if (dialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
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
        SnackBar(
          content:
              Text(saved == null ? 'Save cancelled.' : 'Saved to $saved'),
        ),
      );
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not save: $e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _viewText(RemoteEntry entry) async {
    final messenger = ScaffoldMessenger.of(context);
    if (entry.size != null && entry.size! > kMaxTextPreviewBytes) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '${entry.name} is ${_formatSize(entry.size!)} — '
            'download it to view locally.',
          ),
        ),
      );
      return;
    }
    setState(() => _busy = true);
    Uint8List? data;
    try {
      data = await _withProgress(
        'Opening ${entry.name}',
        (onProgress, control) => widget.sftp.readFile(
          entry.path,
          maxBytes: kMaxTextPreviewBytes,
          onProgress: onProgress,
          control: control,
        ),
      );
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (data == null || !mounted) return;
    if (looksLikeBinaryBytes(data)) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '${entry.name} looks like a binary file. Tap Download to save it.',
          ),
        ),
      );
      return;
    }
    final initialText = utf8.decode(data, allowMalformed: true);
    final savedChanged = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _RemoteTextViewerPage(
          entry: entry,
          initialText: initialText,
          sftp: widget.sftp,
          onDownloadBytes: (bytes) => _saveLocally(entry.name, bytes),
        ),
      ),
    );
    if (savedChanged == true && mounted) {
      await _open(_path);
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

  Future<bool> _confirmReplace(String name) async {
    final replace = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Replace "$name"?'),
        content: const Text(
          'A file with this name already exists in this folder on the server.',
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
    return replace == true;
  }

  Future<void> _upload() async {
    final picked = await openFiles();
    if (picked.isEmpty || !mounted) return;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    var uploaded = 0;
    try {
      for (var idx = 0; idx < picked.length; idx++) {
        final file = picked[idx];
        final target = RemotePath.join(_path, file.name);
        if (await widget.sftp.exists(target)) {
          if (await widget.sftp.isDirectory(target)) {
            messenger.showSnackBar(
              SnackBar(
                content: Text(
                  'Skipped "${file.name}": a folder with that name exists.',
                ),
              ),
            );
            continue;
          }
          if (!mounted) return;
          if (!await _confirmReplace(file.name)) continue;
        }
        final total = await file.length();
        final label = picked.length > 1
            ? 'Uploading ${file.name} (${idx + 1}/${picked.length})'
            : 'Uploading ${file.name}';
        final done = await _withProgress(
          label,
          (onProgress, control) async {
            await widget.sftp.writeFile(
              target,
              file.openRead(),
              total: total,
              onProgress: onProgress,
              control: control,
            );
            return true;
          },
        );
        if (done != true) {
          messenger.showSnackBar(
            const SnackBar(content: Text('Upload cancelled.')),
          );
          break;
        }
        uploaded++;
      }
      if (uploaded > 0) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              uploaded == 1
                  ? 'Uploaded ${picked.first.name}'
                  : 'Uploaded $uploaded files',
            ),
          ),
        );
        await _open(_path);
      }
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
    final kindMessage = entry.isSymbolicLink
        ? 'This removes the symbolic link itself; its target is left untouched.'
        : entry.isDirectory
            // rmdir only removes empty directories, and saying so up front
            // beats a cryptic "failure" afterwards.
            ? 'Only empty folders can be deleted. This cannot be undone.'
            : 'This deletes the file on the server. This cannot be undone.';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${entry.name}"?'),
        content: Text(kindMessage),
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
    final target = RemotePath.join(_path, name);
    try {
      if (await widget.sftp.exists(target)) {
        if (await widget.sftp.isDirectory(target)) {
          messenger.showSnackBar(
            SnackBar(
              content: Text('Cannot replace existing folder "$name".'),
            ),
          );
          return;
        }
        if (!mounted || !await _confirmReplace(name)) return;
      }
      await widget.sftp.rename(entry.path, target);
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

  Future<void> _copyPath(RemoteEntry entry) async {
    await Clipboard.setData(ClipboardData(text: entry.path));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 1),
        content: Text('Copied ${entry.path}'),
      ),
    );
  }

  Future<String?> _askName(String title, {String initial = ''}) =>
      showDialog<String>(
        context: context,
        builder: (_) => _EntryNameDialog(title: title, initial: initial),
      );

  Future<void> _goToPath() async {
    final target = await showDialog<String>(
      context: context,
      builder: (_) => _GoToPathDialog(initial: _path == '.' ? '/' : _path),
    );
    if (target == null || !mounted) return;
    await _open(RemotePath.normalize(target));
  }

  Future<void> _showEntryContextMenu(
    Offset position,
    RemoteEntry entry,
    bool canPreview,
  ) async {
    if (_busy) return;
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: _entryMenuItems(entry, canPreview),
    );
    if (choice != null && mounted) _onEntryAction(choice, entry);
  }

  List<PopupMenuEntry<String>> _entryMenuItems(
    RemoteEntry entry,
    bool canPreview,
  ) =>
      [
        if (canPreview)
          const PopupMenuItem(
            value: 'view',
            child: Text('View / edit text'),
          ),
        if (!entry.isDirectory)
          const PopupMenuItem(
            value: 'download',
            child: Text('Download'),
          ),
        const PopupMenuItem(
          value: 'copy_path',
          child: Text('Copy path'),
        ),
        const PopupMenuItem(
          value: 'rename',
          child: Text('Rename'),
        ),
        const PopupMenuItem(
          value: 'delete',
          child: Text('Delete'),
        ),
      ];

  void _onEntryAction(String action, RemoteEntry entry) {
    switch (action) {
      case 'view':
        _viewText(entry);
      case 'download':
        _download(entry);
      case 'copy_path':
        _copyPath(entry);
      case 'rename':
        _rename(entry);
      case 'delete':
        _confirmDelete(entry);
    }
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (!_searchOpen) {
        _query = '';
        _searchController.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final rawEntries = _entries;
    final entries = rawEntries == null
        ? null
        : filterAndSortEntries(
            rawEntries,
            query: _query,
            showHidden: _showHidden,
            sort: _sort,
          );
    return Scaffold(
      appBar: AppBar(
        title: Text('Files · ${widget.title}'),
        actions: [
          IconButton(
            tooltip: _searchOpen ? 'Close filter' : 'Filter folder',
            icon: Icon(_searchOpen ? Icons.search_off : Icons.search),
            onPressed: _toggleSearch,
          ),
          IconButton(
            tooltip: 'New folder',
            icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: _busy ? null : _newFolder,
          ),
          IconButton(
            tooltip: 'Upload files here',
            icon: const Icon(Icons.upload_file),
            onPressed: _busy ? null : _upload,
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: _busy ? null : () => _open(_path),
          ),
          PopupMenuButton<String>(
            tooltip: 'View options',
            onSelected: (v) {
              setState(() {
                switch (v) {
                  case 'hidden':
                    _showHidden = !_showHidden;
                  case 'sort_name':
                    _sort = RemoteSort.name;
                  case 'sort_size':
                    _sort = RemoteSort.size;
                  case 'sort_modified':
                    _sort = RemoteSort.modified;
                }
              });
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                value: 'hidden',
                checked: _showHidden,
                child: const Text('Show hidden files'),
              ),
              const PopupMenuDivider(),
              CheckedPopupMenuItem(
                value: 'sort_name',
                checked: _sort == RemoteSort.name,
                child: const Text('Sort by name'),
              ),
              CheckedPopupMenuItem(
                value: 'sort_size',
                checked: _sort == RemoteSort.size,
                child: const Text('Sort by size'),
              ),
              CheckedPopupMenuItem(
                value: 'sort_modified',
                checked: _sort == RemoteSort.modified,
                child: const Text('Sort by date'),
              ),
            ],
          ),
        ],
        bottom: PreferredSize(
          preferredSize: Size.fromHeight(_searchOpen ? 84 : 40),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _PathBar(
                path: _path,
                onNavigate: _busy ? null : _open,
                onGoToPath: _busy ? null : _goToPath,
              ),
              if (_searchOpen)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                  child: SizedBox(
                    height: 38,
                    child: TextField(
                      controller: _searchController,
                      autofocus: true,
                      autocorrect: false,
                      decoration: InputDecoration(
                        isDense: true,
                        prefixIcon: const Icon(Icons.filter_list, size: 18),
                        hintText: 'Filter current folder',
                        contentPadding: EdgeInsets.zero,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.clear, size: 16),
                                onPressed: () => setState(() {
                                  _query = '';
                                  _searchController.clear();
                                }),
                              ),
                      ),
                      onChanged: (v) => setState(() => _query = v),
                    ),
                  ),
                ),
            ],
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
                    ? Center(
                        child: Text(
                          (rawEntries?.isNotEmpty ?? false)
                              ? 'No matching files in this folder'
                              : 'This folder is empty',
                        ),
                      )
                    : ListView.builder(
                        itemCount: entries.length,
                        itemBuilder: (context, i) {
                          final e = entries[i];
                          final canPreview = !e.isDirectory &&
                              (e.size == null ||
                                  e.size! <= kMaxTextPreviewBytes);
                          return GestureDetector(
                            onSecondaryTapUp: (details) =>
                                _showEntryContextMenu(
                              details.globalPosition,
                              e,
                              canPreview,
                            ),
                            child: ListTile(
                              leading: Icon(_iconFor(e)),
                              title: Text(e.name),
                              subtitle: Text(_describe(e)),
                              onTap: _busy
                                  ? null
                                  : () => e.isDirectory
                                      ? _open(e.path)
                                      : _download(e),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (canPreview)
                                    IconButton(
                                      tooltip: 'View / edit text',
                                      icon: const Icon(
                                        Icons.visibility_outlined,
                                        size: 18,
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      onPressed:
                                          _busy ? null : () => _viewText(e),
                                    ),
                                  PopupMenuButton<String>(
                                    tooltip: 'More actions',
                                    padding: EdgeInsets.zero,
                                    onSelected: (v) => _onEntryAction(v, e),
                                    itemBuilder: (_) =>
                                        _entryMenuItems(e, canPreview),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }

  static IconData _iconFor(RemoteEntry e) {
    if (e.isDirectory && e.isSymbolicLink) return Icons.folder_special_outlined;
    if (e.isDirectory) return Icons.folder_outlined;
    if (e.isSymbolicLink) return Icons.link;
    return Icons.insert_drive_file_outlined;
  }

  String _describe(RemoteEntry e) {
    final link = e.isSymbolicLink
        ? (e.linkTarget == null ? 'Link' : '→ ${e.linkTarget}')
        : null;
    if (e.isDirectory) {
      return [
        'Folder',
        ?link,
      ].join('  ·  ');
    }
    final parts = <String>[
      if (e.size != null) _formatSize(e.size!),
      if (e.modified != null) _formatDate(e.modified!),
      ?link,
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

class _EntryNameDialog extends StatefulWidget {
  const _EntryNameDialog({required this.title, required this.initial});

  final String title;
  final String initial;

  @override
  State<_EntryNameDialog> createState() => _EntryNameDialogState();
}

class _EntryNameDialogState extends State<_EntryNameDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    Navigator.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Form(
        key: _formKey,
        child: TextFormField(
          controller: _controller,
          autofocus: true,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Name'),
          validator: (v) => validateRemoteEntryName(v ?? ''),
          onFieldSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('OK'),
        ),
      ],
    );
  }
}

/// In-app viewer and quick editor for small remote text files (configs, logs).
class _RemoteTextViewerPage extends StatefulWidget {
  const _RemoteTextViewerPage({
    required this.entry,
    required this.initialText,
    required this.sftp,
    required this.onDownloadBytes,
  });

  final RemoteEntry entry;
  final String initialText;
  final SftpService sftp;
  final Future<String?> Function(Uint8List bytes) onDownloadBytes;

  @override
  State<_RemoteTextViewerPage> createState() => _RemoteTextViewerPageState();
}

class _RemoteTextViewerPageState extends State<_RemoteTextViewerPage> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialText);
  late String _savedText = widget.initialText;
  late final ValueNotifier<int> _lineCount =
      ValueNotifier<int>(_countLines(widget.initialText));
  Timer? _lineCountDebounce;
  bool _isDirty = false;
  bool _editing = false;
  bool _saving = false;

  static int _countLines(String text) =>
      text.isEmpty ? 0 : '\n'.allMatches(text).length + 1;

  @override
  void dispose() {
    _lineCountDebounce?.cancel();
    _lineCountDebounce = null;
    _lineCount.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final bytes = Uint8List.fromList(utf8.encode(_controller.text));
      await widget.sftp.writeFile(
        widget.entry.path,
        Stream<Uint8List>.value(bytes),
        total: bytes.length,
      );
      if (!mounted) return;
      _lineCountDebounce?.cancel();
      _lineCountDebounce = null;
      setState(() {
        _savedText = _controller.text;
        _isDirty = false;
        _editing = false;
      });
      _lineCount.value = _countLines(_savedText);
      messenger.showSnackBar(
        SnackBar(content: Text('Saved ${widget.entry.name}')),
      );
    } on SftpFailure catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirmDiscardIfNeeded() async {
    if (!_isDirty) return true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard unsaved changes?'),
        content: Text('Changes to "${widget.entry.name}" have not been saved.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep editing'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    return discard == true;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isDirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmDiscardIfNeeded() && context.mounted) {
          Navigator.pop(context, _savedText != widget.initialText);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(
            onPressed: () async {
              if (await _confirmDiscardIfNeeded() && context.mounted) {
                Navigator.pop(context, _savedText != widget.initialText);
              }
            },
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.entry.name),
              ValueListenableBuilder<int>(
                valueListenable: _lineCount,
                builder: (context, count, _) => Text(
                  '${widget.entry.path} · $count lines',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: 'Copy all',
              icon: const Icon(Icons.copy),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: _controller.text));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      duration: Duration(seconds: 1),
                      content: Text('Copied file contents'),
                    ),
                  );
                }
              },
            ),
            IconButton(
              tooltip: 'Download',
              icon: const Icon(Icons.download_outlined),
              onPressed: () async {
                final messenger = ScaffoldMessenger.of(context);
                final saved = await widget.onDownloadBytes(
                  Uint8List.fromList(utf8.encode(_controller.text)),
                );
                if (saved != null) {
                  messenger.showSnackBar(
                    SnackBar(content: Text('Saved to $saved')),
                  );
                }
              },
            ),
            if (!_editing)
              IconButton(
                tooltip: 'Edit file',
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => setState(() => _editing = true),
              )
            else
              TextButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined, size: 18),
                label: const Text('Save'),
              ),
          ],
        ),
        body: Padding(
          padding: const EdgeInsets.all(12),
          child: _editing
              ? TextField(
                  controller: _controller,
                  expands: true,
                  maxLines: null,
                  minLines: null,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  textAlignVertical: TextAlignVertical.top,
                  onChanged: (value) {
                    final dirty = value != _savedText;
                    if (dirty != _isDirty) setState(() => _isDirty = dirty);
                    _lineCountDebounce?.cancel();
                    _lineCountDebounce =
                        Timer(const Duration(milliseconds: 150), () {
                      _lineCountDebounce = null;
                      if (mounted) _lineCount.value = _countLines(value);
                    });
                  },
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                  ),
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                )
              : Scrollbar(
                  child: SingleChildScrollView(
                    child: SizedBox(
                      width: double.infinity,
                      child: SelectableText(
                        _controller.text,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}

class _GoToPathDialog extends StatefulWidget {
  const _GoToPathDialog({required this.initial});

  final String initial;

  @override
  State<_GoToPathDialog> createState() => _GoToPathDialogState();
}

class _GoToPathDialogState extends State<_GoToPathDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    Navigator.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Go to path'),
      content: Form(
        key: _formKey,
        child: TextFormField(
          controller: _controller,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.go,
          decoration: const InputDecoration(
            labelText: 'Remote path',
            hintText: '/etc/nginx',
          ),
          validator: (v) =>
              (v == null || v.trim().isEmpty) ? 'Enter a path' : null,
          onFieldSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Go')),
      ],
    );
  }
}

/// Breadcrumb bar. Every level is tappable, so getting back up does not mean
/// pressing "up" repeatedly.
class _PathBar extends StatelessWidget {
  const _PathBar({
    required this.path,
    required this.onNavigate,
    this.onGoToPath,
  });

  final String path;
  final ValueChanged<String>? onNavigate;
  final VoidCallback? onGoToPath;

  @override
  Widget build(BuildContext context) {
    // Before the first listing resolves we only know '.', which has no
    // meaningful breadcrumb.
    if (path == '.') {
      return SizedBox(
        height: 40,
        child: Row(
          children: [
            const Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: Text('Home'),
              ),
            ),
            if (onGoToPath != null)
              IconButton(
                tooltip: 'Go to path…',
                icon: const Icon(Icons.edit_outlined, size: 18),
                visualDensity: VisualDensity.compact,
                onPressed: onGoToPath,
              ),
          ],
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
          IconButton(
            tooltip: 'Go to path…',
            icon: const Icon(Icons.edit_outlined, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onGoToPath,
          ),
        ],
      ),
    );
  }
}

/// Progress for one transfer: a bar (indeterminate until the size is known),
/// bytes done of total, and Cancel. Blocks accidental system-back dismissal
/// (cancelling the transfer instead) so the underlying browser route is never
/// popped by mistake when the transfer finishes.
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
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onCancel();
      },
      child: AlertDialog(
        title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: ValueListenableBuilder<(int, int?)>(
          valueListenable: progress,
          builder: (context, value, _) {
            final (done, total) = value;
            final fraction = total != null && total > 0
                ? (done / total).clamp(0.0, 1.0)
                : null;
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
      ),
    );
  }
}
