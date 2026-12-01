import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'remote_path.dart';

/// One item in a remote directory listing.
class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size,
    this.modified,
  });

  final String name;

  /// Absolute remote path, so callers never have to re-join.
  final String path;
  final bool isDirectory;

  /// Null when the server did not report a size (common for directories).
  final int? size;
  final DateTime? modified;
}

/// Thrown for remote file operations that failed, with a message safe to show.
class SftpFailure implements Exception {
  const SftpFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Lets the UI stop a running transfer.
class TransferControl {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// Thrown when a transfer was stopped through its [TransferControl].
class TransferCancelled implements Exception {
  const TransferCancelled();
  @override
  String toString() => 'Cancelled';
}

/// Reports transfer progress: bytes done, and the total when known.
typedef TransferProgress = void Function(int done, int? total);

/// File transfer over an existing SSH connection.
///
/// Wraps dartssh2's SFTP client in the app's own types so presentation code
/// never imports the SSH library, matching how host-key and prompt handling are
/// kept at the boundary.
class SftpService {
  SftpService(this._sftp);

  final SftpClient _sftp;

  /// The absolute form of [path] as the server resolves it (`.` → the home
  /// directory). Browsing starts from this so every path shown is absolute.
  Future<String> resolve(String path) async => RemotePath.normalize(
        await _guard(() => _sftp.absolute(path), 'Open $path'),
      );

  /// Closes the SFTP channel. Each [SSHClient.sftp] call opens a new channel
  /// and servers cap channels per connection (OpenSSH: 10), so a browser that
  /// never closed its channel stopped opening after a handful of visits.
  Future<void> close() => _sftp.close();

  /// Lists [path], directories first then names, case-insensitively.
  ///
  /// `.` and `..` are dropped: navigation is done with the breadcrumb and the
  /// up button, so showing them as entries only invites confusion.
  Future<List<RemoteEntry>> list(String path) async {
    final dir = RemotePath.normalize(path);
    final names = await _guard(() => _sftp.listdir(dir), 'List $dir');
    final entries = <RemoteEntry>[];
    for (final n in names) {
      if (n.filename == '.' || n.filename == '..') continue;
      entries.add(
        RemoteEntry(
          name: n.filename,
          path: RemotePath.join(dir, n.filename),
          isDirectory: n.attr.isDirectory,
          size: n.attr.isDirectory ? null : n.attr.size,
          modified: n.attr.modifyTime == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(n.attr.modifyTime! * 1000),
        ),
      );
    }
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  /// Reads [path] fully into memory, reporting progress as it goes.
  ///
  /// Callers must keep this for reasonably sized files — the whole content is
  /// buffered so it can be handed to the platform's save dialog in one piece.
  Future<Uint8List> readFile(
    String path, {
    TransferProgress? onProgress,
    TransferControl? control,
  }) {
    return _guard(() async {
      final file = await _sftp.open(path);
      try {
        final total = (await file.stat()).size;
        final buffer = BytesBuilder(copy: false);
        await for (final chunk in file.read()) {
          if (control?.isCancelled ?? false) throw const TransferCancelled();
          buffer.add(chunk);
          onProgress?.call(buffer.length, total);
        }
        return buffer.takeBytes();
      } finally {
        await file.close();
      }
    }, 'Download ${RemotePath.basename(path)}');
  }

  /// Streams [data] to [path], replacing any existing file. A cancelled upload
  /// removes the partial file rather than leave a truncated copy behind.
  Future<void> writeFile(
    String path,
    Stream<Uint8List> data, {
    int? total,
    TransferProgress? onProgress,
    TransferControl? control,
  }) {
    return _guard(() async {
      final file = await _sftp.open(
        path,
        mode: SftpFileOpenMode.create |
            SftpFileOpenMode.write |
            SftpFileOpenMode.truncate,
      );
      var cancelled = false;
      try {
        late final SftpFileWriter writer;
        writer = file.write(
          data,
          onProgress: (sent) {
            onProgress?.call(sent, total);
            if (!cancelled && (control?.isCancelled ?? false)) {
              cancelled = true;
              writer.abort();
            }
          },
        );
        await writer.done;
      } finally {
        await file.close();
      }
      if (cancelled || (control?.isCancelled ?? false)) {
        try {
          await _sftp.remove(path);
        } catch (_) {/* best effort */}
        throw const TransferCancelled();
      }
    }, 'Upload ${RemotePath.basename(path)}');
  }

  /// Whether [path] exists on the server.
  Future<bool> exists(String path) async {
    try {
      await _sftp.stat(path);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> createDirectory(String path) =>
      _guard(() => _sftp.mkdir(path), 'Create ${RemotePath.basename(path)}');

  Future<void> rename(String from, String to) =>
      _guard(() => _sftp.rename(from, to), 'Rename ${RemotePath.basename(from)}');

  /// Deletes a file, or an *empty* directory.
  ///
  /// Recursive deletion is deliberately not offered: one mistaken tap could
  /// wipe a server directory tree, and there is no undo over SFTP.
  Future<void> delete(RemoteEntry entry) => _guard(
        () => entry.isDirectory
            ? _sftp.rmdir(entry.path)
            : _sftp.remove(entry.path),
        'Delete ${entry.name}',
      );

  /// Turns library errors into a message the UI can show as-is. Raw
  /// `SftpStatusError` text ("SftpStatusError(3, ...)") means nothing to a user.
  Future<T> _guard<T>(Future<T> Function() op, String what) async {
    try {
      return await op();
    } on TransferCancelled {
      rethrow;
    } on SftpStatusError catch (e) {
      throw SftpFailure('$what failed: ${e.message}');
    } catch (e) {
      throw SftpFailure('$what failed: $e');
    }
  }
}
