import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'remote_path.dart';

/// One item in a remote directory listing.
class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.isSymbolicLink = false,
    this.linkTarget,
    this.size,
    this.modified,
  });

  final String name;

  /// Absolute remote path, so callers never have to re-join.
  final String path;
  final bool isDirectory;

  /// True when the entry itself is a symbolic link (even if its target is a
  /// directory, in which case [isDirectory] is also true so it can be opened,
  /// while [SftpService.delete] unlinks the link rather than calling `rmdir`).
  final bool isSymbolicLink;

  /// Target path of a symbolic link, when readable.
  final String? linkTarget;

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

/// Lets the UI stop a running transfer immediately, even while waiting on a
/// stalled network operation.
class TransferControl {
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  /// Completes as soon as [cancel] is called.
  Future<void> get cancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }
}

/// Thrown when a transfer was stopped through its [TransferControl].
class TransferCancelled implements Exception {
  const TransferCancelled();
  @override
  String toString() => 'Cancelled';
}

/// Reports transfer progress: bytes done, and the total when known.
typedef TransferProgress = void Function(int done, int? total);

enum RemoteSort { name, size, modified }

/// File transfer over an existing SSH connection.
///
/// Wraps dartssh2's SFTP client in the app's own types so presentation code
/// never imports the SSH library, matching how host-key and prompt handling are
/// kept at the boundary.
class SftpService {
  SftpService(this._sftp);

  final SftpClient _sftp;
  static final _rng = Random();

  static const _writeChunkSize = 32 * 1024;
  static const _maxWriteInFlight = 16;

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
  /// up button, so showing them as entries only invites confusion. Symbolic
  /// links are stat-resolved so links to directories open as folders instead of
  /// failing as file downloads.
  Future<List<RemoteEntry>> list(String path) async {
    final dir = RemotePath.normalize(path);
    final names = await _guard(() => _sftp.listdir(dir), 'List $dir');
    final filtered = [
      for (final n in names)
        if (n.filename != '.' && n.filename != '..') n,
    ];

    final entries = await Future.wait(
      filtered.map((n) async {
        final entryPath = RemotePath.join(dir, n.filename);
        final isLink = n.attr.isSymbolicLink;
        var attr = n.attr;
        String? linkTarget;
        if (isLink) {
          try {
            linkTarget = await _sftp.readlink(entryPath);
          } catch (_) {
            // Unreadable link target is non-fatal.
          }
          try {
            attr = await _sftp.stat(entryPath, followLink: true);
          } catch (_) {
            // Dangling symlink: keep the link's own attributes so it remains
            // visible and removable in the listing.
          }
        }
        final isDir = isLink ? attr.isDirectory : n.attr.isDirectory;
        return RemoteEntry(
          name: n.filename,
          path: entryPath,
          isDirectory: isDir,
          isSymbolicLink: isLink,
          linkTarget: linkTarget,
          size: isDir ? null : attr.size,
          modified: attr.modifyTime == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(attr.modifyTime! * 1000),
        );
      }),
    );

    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  /// Reads [path] fully into memory, reporting progress as it goes.
  ///
  /// When [maxBytes] is set, aborts early if the file exceeds that size so an
  /// in-app text preview never buffers a huge binary into memory.
  Future<Uint8List> readFile(
    String path, {
    int? maxBytes,
    TransferProgress? onProgress,
    TransferControl? control,
  }) {
    return _guard(() async {
      if (control?.isCancelled ?? false) throw const TransferCancelled();
      final file = await _raceCancel(_sftp.open(path), control);
      StreamIterator<Uint8List>? iterator;
      try {
        final total = (await _raceCancel(file.stat(), control)).size;
        if (maxBytes != null && total != null && total > maxBytes) {
          throw SftpFailure(
            '${RemotePath.basename(path)} is too large to preview '
            '(${(total / 1024).toStringAsFixed(0)} KB). Download it instead.',
          );
        }
        final buffer = BytesBuilder(copy: false);
        iterator = StreamIterator<Uint8List>(file.read());
        while (await _raceCancel(iterator.moveNext(), control)) {
          if (control?.isCancelled ?? false) throw const TransferCancelled();
          buffer.add(iterator.current);
          if (maxBytes != null && buffer.length > maxBytes) {
            throw SftpFailure(
              '${RemotePath.basename(path)} is too large to preview. '
              'Download it instead.',
            );
          }
          onProgress?.call(buffer.length, total);
        }
        return buffer.takeBytes();
      } finally {
        if (control?.isCancelled ?? false) {
          iterator?.cancel().ignore();
          file.close().ignore();
        } else {
          await iterator?.cancel();
          await file.close();
        }
      }
    }, 'Download ${RemotePath.basename(path)}');
  }

  /// Streams [data] to [path], replacing any existing file.
  ///
  /// Stages to a temporary sibling file and atomically renames it into place
  /// whenever directory permissions allow, so a cancelled or failed upload
  /// never destroys an existing remote file. Falls back to writing [path]
  /// directly only when creating a sibling file is refused by the server.
  Future<void> writeFile(
    String path,
    Stream<Uint8List> data, {
    int? total,
    TransferProgress? onProgress,
    TransferControl? control,
  }) {
    return _guard(() async {
      if (control?.isCancelled ?? false) throw const TransferCancelled();

      final existedBefore = await exists(path);
      final nonce = _rng.nextInt(0x7fffffff).toRadixString(16);
      final tempPath = RemotePath.join(
        RemotePath.parent(path),
        '.${RemotePath.basename(path)}.kerminal-$nonce.part',
      );

      SftpFile file;
      var staged = true;
      var writePath = tempPath;
      final openMode = SftpFileOpenMode.create |
          SftpFileOpenMode.write |
          SftpFileOpenMode.truncate;
      try {
        file = await _raceCancel(_sftp.open(tempPath, mode: openMode), control);
      } on SftpStatusError {
        // Directory may forbid creating a new entry while the target file itself
        // is writable. Fall back to opening the target directly.
        staged = false;
        writePath = path;
        file = await _raceCancel(_sftp.open(path, mode: openMode), control);
      }

      final inFlight = <Future<void>>[];
      StreamIterator<Uint8List>? iterator;
      var offset = 0;
      var acked = 0;
      var closed = false;

      Future<void> cleanupPartial() async {
        if (!staged && existedBefore) {
          // Direct fallback over an existing file: avoid unlinking their file,
          // though it was truncated when opened.
          return;
        }
        try {
          await _sftp
              .remove(writePath)
              .timeout(const Duration(seconds: 3));
        } catch (_) {/* best effort */}
      }

      try {
        iterator = StreamIterator<Uint8List>(data);
        while (await _raceCancel(iterator.moveNext(), control)) {
          final chunk = iterator.current;
          for (var pos = 0; pos < chunk.length; pos += _writeChunkSize) {
            if (control?.isCancelled ?? false) throw const TransferCancelled();
            final end = (pos + _writeChunkSize < chunk.length)
                ? pos + _writeChunkSize
                : chunk.length;
            final slice = (pos == 0 && end == chunk.length)
                ? chunk
                : Uint8List.sublistView(chunk, pos, end);
            final writeOffset = offset;
            offset += slice.length;

            late final Future<void> op;
            op = file.writeBytes(slice, offset: writeOffset).then((_) {
              inFlight.remove(op);
              acked += slice.length;
              if (!(control?.isCancelled ?? false)) {
                onProgress?.call(acked, total);
              }
            });
            inFlight.add(op);

            if (inFlight.length >= _maxWriteInFlight) {
              await _raceCancel(inFlight.first, control);
            }
          }
        }
        if (inFlight.isNotEmpty) {
          await _raceCancel(Future.wait(List.of(inFlight)), control);
        }
        if (control?.isCancelled ?? false) throw const TransferCancelled();

        await iterator.cancel();
        iterator = null;
        closed = true;
        await file.close();

        if (staged) {
          try {
            await _sftp.rename(tempPath, path);
          } catch (_) {
            await cleanupPartial();
            rethrow;
          }
        }
      } on TransferCancelled {
        for (final op in inFlight) {
          op.ignore();
        }
        iterator?.cancel().ignore();
        if (!closed) {
          closed = true;
          file.close().ignore();
        }
        cleanupPartial().ignore();
        rethrow;
      } catch (_) {
        for (final op in inFlight) {
          op.ignore();
        }
        await iterator?.cancel();
        if (!closed) {
          closed = true;
          try {
            await file.close();
          } catch (_) {}
        }
        await cleanupPartial();
        rethrow;
      }
    }, 'Upload ${RemotePath.basename(path)}');
  }

  static Future<T> _raceCancel<T>(Future<T> op, TransferControl? control) {
    if (control == null) return op;
    if (control.isCancelled) {
      op.ignore();
      return Future<T>.error(const TransferCancelled());
    }
    final completer = Completer<T>();
    op.then(
      (v) {
        if (!completer.isCompleted) completer.complete(v);
      },
      onError: (Object e, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      },
    );
    control.cancelled.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(const TransferCancelled());
      }
    });
    return completer.future;
  }

  /// Whether [path] exists on the server (including a broken symlink itself).
  Future<bool> exists(String path) async {
    try {
      await _sftp.stat(path, followLink: false);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Whether [path] exists and is (or points to) a directory.
  Future<bool> isDirectory(String path) async {
    try {
      return (await _sftp.stat(path, followLink: true)).isDirectory;
    } catch (_) {
      return false;
    }
  }

  Future<void> createDirectory(String path) =>
      _guard(() => _sftp.mkdir(path), 'Create ${RemotePath.basename(path)}');

  Future<void> rename(String from, String to) =>
      _guard(() => _sftp.rename(from, to), 'Rename ${RemotePath.basename(from)}');

  /// Deletes a file, a symbolic link, or an *empty* directory.
  ///
  /// Recursive deletion is deliberately not offered: one mistaken tap could
  /// wipe a server directory tree, and there is no undo over SFTP.
  /// A symbolic link to a directory must be unlinked with `remove`, not `rmdir`.
  Future<void> delete(RemoteEntry entry) => _guard(
        () => (entry.isDirectory && !entry.isSymbolicLink)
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
    } on SftpFailure {
      rethrow;
    } on SftpStatusError catch (e) {
      throw SftpFailure('$what failed: ${e.message}');
    } catch (e) {
      throw SftpFailure('$what failed: $e');
    }
  }
}
