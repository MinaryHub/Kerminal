import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:xterm/xterm.dart';

import '../../domain/entities/ssh_connection_request.dart';
import 'sftp_service.dart';
import 'startup_command.dart';
import 'tmux.dart';

/// Verifies a server's host key. Returns true to accept the connection.
/// [fingerprint] is the OpenSSH `SHA256:...` fingerprint of the host key.
typedef HostKeyVerifier = Future<bool> Function(
  String host,
  int port,
  String keyType,
  String fingerprint,
);

/// One thing the server is asking the user for during keyboard-interactive
/// authentication — typically a one-time code.
class SshPrompt {
  const SshPrompt({required this.text, required this.echo});

  /// The server's prompt, e.g. `Verification code: `.
  final String text;

  /// Whether the typed answer may be shown. False for passwords.
  final bool echo;
}

/// Answers a server's keyboard-interactive challenge (2FA/OTP, expired
/// password, …). Returns one answer per prompt in order, or null to give up.
///
/// Mirrors dartssh2's handler but in the app's own types, so presentation code
/// can build the dialog without importing the SSH library.
typedef SshUserInfoResponder = Future<List<String>?> Function(
  String name,
  String instruction,
  List<SshPrompt> prompts,
);

/// A live SSH shell bound to an [xterm] [Terminal].
///
/// [connect] establishes the transport, authenticates, opens a PTY-backed
/// shell and wires it bidirectionally to the terminal. It completes only once
/// authentication succeeds; any failure throws so the caller can surface it.
class SshSession {
  SshSession._(this._client, this._session);

  final SSHClient _client;
  final SSHSession _session;

  /// Completes when the connection is torn down (remote close, error, or
  /// [close]). Ending the shell (`exit`) also completes it: the client is
  /// closed as soon as the shell channel ends.
  Future<void> get done => _client.done;

  /// The remote shell's exit status, once it has exited normally.
  int? get exitCode => _session.exitCode;

  static Future<SshSession> connect({
    required Terminal terminal,
    required SshConnectionRequest request,
    HostKeyVerifier? verifyHostKey,
    SshUserInfoResponder? respondToPrompts,
    bool bindTerminalInput = true,
    Duration timeout = const Duration(seconds: 15),
    // How long the server may go without progress during key exchange and
    // login. Time spent waiting for the user (host-key or 2FA dialogs) is not
    // counted, so a slow answer never aborts the login.
    Duration loginTimeout = const Duration(seconds: 30),
    // Mobile carriers and NAT gateways drop idle TCP flows within a minute or
    // so, which is exactly what happens while the app sits in the background.
    Duration keepAliveInterval = const Duration(seconds: 20),
  }) async {
    final client = await _openClient(
      request,
      verifyHostKey: verifyHostKey,
      respondToPrompts: respondToPrompts,
      timeout: timeout,
      loginTimeout: loginTimeout,
      keepAliveInterval: keepAliveInterval,
    );

    final SSHSession session;
    String? startup;
    try {
      final pty = SSHPtyConfig(
        width: terminal.viewWidth,
        height: terminal.viewHeight,
      );
      final tmux = request.tmuxSession;
      startup = startupKeystrokes(request.startupCommand);
      // Reattaching to a shell that is already running: it had the startup
      // command when it began, and typing it again would land in whatever
      // is running there now (an editor, a log tail).
      if (startup != null && tmux != null &&
          await _tmuxSessionExists(client, tmux, timeout)) {
        startup = null;
      }
      // With tmux the shell lives on the server and this channel only shows
      // it: when the channel goes, the shell stays for the next attach.
      session = await (tmux == null
              ? client.shell(pty: pty)
              : client.execute(tmuxAttachCommand(tmux), pty: pty))
          .timeout(
            timeout,
            onTimeout: () => throw TimeoutException(
              'The server did not open a shell.',
              timeout,
            ),
          );
    } catch (_) {
      client.close();
      rethrow;
    }

    final sshSession = SshSession._(client, session);

    // `exit` ends the shell channel, but OpenSSH keeps the connection itself
    // open, so without this the tab would stay "connected" to nothing.
    // ignore(): a channel error must not surface as an unhandled exception.
    session.done.whenComplete(client.close).ignore();

    // SSH output -> terminal.
    final firstOutput = Completer<void>();
    session.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((text) {
      if (!firstOutput.isCompleted) firstOutput.complete();
      terminal.write(text);
    });
    session.stderr
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((text) {
      if (!firstOutput.isCompleted) firstOutput.complete();
      terminal.write(text);
    });

    // Terminal input -> SSH (when not multiplexed by SshTerminalController).
    if (bindTerminalInput) {
      void onOut(String data) => sshSession.writeInput(data);
      void onRes(int w, int h, int pw, int ph) =>
          sshSession.resize(w, h, pw, ph);
      terminal.onOutput = onOut;
      terminal.onResize = onRes;
      session.done.whenComplete(() {
        if (identical(terminal.onOutput, onOut)) terminal.onOutput = null;
        if (identical(terminal.onResize, onRes)) terminal.onResize = null;
      }).ignore();
    }

    if (startup != null) {
      _typeWhenReady(session, startup, firstOutput.future).ignore();
    }

    return sshSession;
  }

  /// Sends terminal input to the remote shell if the connection is still open.
  void writeInput(String data) {
    if (_client.isClosed) return;
    try {
      _session.write(utf8.encode(data));
    } catch (_) {
      // Channel closed concurrently.
    }
  }

  /// Informs the remote PTY of a window size change if still connected.
  void resize(int width, int height, int pixelWidth, int pixelHeight) {
    if (_client.isClosed || width <= 0 || height <= 0) return;
    try {
      _session.resizeTerminal(
        width,
        height,
        pixelWidth < 0 ? 0 : pixelWidth,
        pixelHeight < 0 ? 0 : pixelHeight,
      );
    } catch (_) {
      // Channel closed concurrently.
    }
  }

  /// Types [keys] once the shell has started talking (its prompt), or after
  /// a short wait for one that prints nothing. Typed earlier, some shells
  /// drop it while they load their start-up files.
  static Future<void> _typeWhenReady(
    SSHSession session,
    String keys,
    Future<void> firstOutput,
  ) async {
    await firstOutput.timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    try {
      session.write(utf8.encode(keys));
    } catch (_) {
      // The channel closed in the meantime: nothing to type into.
    }
  }

  /// Whether tmux session [name] is already running on the server. Any
  /// failure counts as "no", which at worst runs the startup command again.
  static Future<bool> _tmuxSessionExists(
    SSHClient client,
    String name,
    Duration timeout,
  ) async {
    try {
      final out = await client
          .run(tmuxHasSessionCommand(name), stderr: false)
          .timeout(timeout);
      return utf8.decode(out, allowMalformed: true).contains(tmuxExistsMarker);
    } catch (_) {
      return false;
    }
  }

  /// Dials [request] and logs in, returning the authenticated client.
  ///
  /// With a jump host, the jump host is opened first (recursively, for a
  /// chain) and the connection to [request] runs through it as a forwarded
  /// channel — what `ssh -J` does. Closing the returned client closes the
  /// jump hosts under it, and a jump host dropping ends the client.
  static Future<SSHClient> _openClient(
    SshConnectionRequest request, {
    required HostKeyVerifier? verifyHostKey,
    required SshUserInfoResponder? respondToPrompts,
    required Duration timeout,
    required Duration loginTimeout,
    required Duration keepAliveInterval,
  }) async {
    // Parse the key before dialling: a wrong passphrase or a bad key must not
    // leave an open socket behind, and deserves a message the user can act on.
    final identities = request.authKind == SshAuthKind.key
        ? _parseKey(request.privateKeyPem, request.passphrase)
        : null;

    final jumpRequest = request.jump;
    SSHClient? jumpClient;
    final SSHSocket socket;
    if (jumpRequest == null) {
      socket = await SSHSocket.connect(
        request.host,
        request.port,
        timeout: timeout,
      );
    } else {
      try {
        jumpClient = await _openClient(
          jumpRequest,
          verifyHostKey: verifyHostKey,
          respondToPrompts: respondToPrompts,
          timeout: timeout,
          loginTimeout: loginTimeout,
          keepAliveInterval: keepAliveInterval,
        );
      } on SshJumpException {
        rethrow; // Already names the hop that failed.
      } catch (e) {
        throw SshJumpException(jumpRequest.displayName, e);
      }
      try {
        socket = await jumpClient
            .forwardLocal(request.host, request.port)
            .timeout(
              timeout,
              onTimeout: () => throw TimeoutException(
                'No answer from ${request.host}:${request.port}.',
                timeout,
              ),
            );
      } catch (e) {
        jumpClient.close();
        throw SshJumpException(
          jumpRequest.displayName,
          'could not reach ${request.host}:${request.port} from there ($e)',
        );
      }
    }

    // Login watchdog. dartssh2's own handshake/auth timeouts also run while a
    // host-key or 2FA dialog is open, so they would abort a user who is simply
    // reading the prompt. This one is paused for the duration of each dialog.
    final stalled = Completer<void>();
    Timer? watchdog;
    var waitingOnUser = 0;
    void arm() {
      watchdog?.cancel();
      if (waitingOnUser > 0 || stalled.isCompleted) return;
      watchdog = Timer(loginTimeout, () {
        if (!stalled.isCompleted) stalled.complete();
      });
    }

    Future<T> askUser<T>(Future<T> Function() ask) async {
      waitingOnUser++;
      watchdog?.cancel();
      try {
        return await ask();
      } finally {
        waitingOnUser--;
        arm();
      }
    }

    final client = SSHClient(
      socket,
      username: request.username,
      keepAliveInterval: keepAliveInterval,
      // dartssh2 passes (keyType, fingerprintBytes); the fingerprint is the
      // OpenSSH "SHA256:..." string.
      //
      // With no verifier the connection is refused rather than trusting any
      // key: every call site supplies one, and a future caller forgetting it
      // should fail loudly instead of silently losing MITM protection.
      onVerifyHostKey: verifyHostKey == null
          ? (type, fingerprint) => false
          : (type, fingerprint) => askUser(
                () => verifyHostKey(
                  request.host,
                  request.port,
                  type,
                  utf8.decode(fingerprint),
                ),
              ),
      identities: identities,
      onPasswordRequest: request.authKind == SshAuthKind.password
          ? () => request.password ?? ''
          : null,
      // Servers that require a one-time code (or force a password change) use
      // keyboard-interactive. Without a handler those servers simply cannot be
      // reached — authentication fails with no way for the user to answer.
      // The request/prompt types are not exported by dartssh2, so the
      // parameter type comes from its handler typedef by inference.
      onUserInfoRequest: respondToPrompts == null
          ? null
          : (req) => askUser(
                () => respondToPrompts(
                  req.name,
                  req.instruction,
                  [
                    for (final p in req.prompts)
                      SshPrompt(text: p.promptText, echo: p.echo),
                  ],
                ),
              ),
    );
    if (jumpClient != null) {
      // The jump host lives exactly as long as the connection through it.
      final jump = jumpClient;
      client.done.whenComplete(jump.close).ignore();
    }

    arm();
    try {
      await Future.any([
        client.authenticated,
        stalled.future.then<void>(
          (_) => throw TimeoutException(
            'The server stopped responding during login.',
            loginTimeout,
          ),
        ),
      ]);
      watchdog?.cancel();
    } catch (_) {
      watchdog?.cancel();
      client.close();
      jumpClient?.close();
      rethrow;
    }
    return client;
  }

  bool get isClosed => _client.isClosed;

  static List<SSHKeyPair> _parseKey(String? pem, String? passphrase) {
    if (pem == null || pem.trim().isEmpty) {
      throw const SshKeyException('No private key is saved for this server.');
    }
    final hasPassphrase = passphrase != null && passphrase.isNotEmpty;
    try {
      return SSHKeyPair.fromPem(pem, hasPassphrase ? passphrase : null);
    } catch (e) {
      var encrypted = false;
      try {
        encrypted = SSHKeyPair.isEncryptedPem(pem);
      } catch (_) {
        // Not a key format we can inspect — report it as unreadable below.
      }
      if (encrypted && !hasPassphrase) {
        throw const SshKeyException(
          'This private key is protected by a passphrase. '
          'Edit the server and enter the passphrase.',
        );
      }
      if (encrypted) {
        throw const SshKeyException(
          'Wrong passphrase for this private key.',
        );
      }
      throw SshKeyException('The private key could not be read: $e');
    }
  }

  /// Opens a channel from the server to [host]:[port] for a port forward.
  Future<SSHSocket> openTunnel(String host, int port) =>
      _client.forwardLocal(host, port);

  /// Opens an SFTP channel on this connection for file transfer.
  ///
  /// Reuses the authenticated session rather than dialling again, so the user is
  /// not asked for credentials (or a 2FA code) a second time.
  Future<SftpService> openSftp() async => SftpService(await _client.sftp());

  /// Round-trips a keep-alive to find out whether the link is *really* alive.
  ///
  /// A socket killed while the app was suspended often looks open from this
  /// side until the next write times out, so [done] may not have fired yet.
  /// Returns false when the server doesn't answer within [timeout].
  Future<bool> isAlive({Duration timeout = const Duration(seconds: 5)}) async {
    if (_client.isClosed) return false;
    try {
      await _client.ping().timeout(timeout);
      return !_client.isClosed;
    } catch (_) {
      return false;
    }
  }

  void close() {
    _session.close();
    _client.close();
  }
}

/// The saved private key could not be used; [message] is safe to show.
class SshKeyException implements Exception {
  const SshKeyException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Whether a failed connection attempt may succeed if simply tried again.
///
/// Network trouble (refused, unreachable, timed out, reset) usually clears up
/// on its own. A rejected password or key, an unusable private key, or a
/// host-key refusal fail the same way every time, and retrying them only
/// hammers the server — enough failed logins can get the client IP banned.
bool isTransientConnectError(Object error) {
  if (error is SshJumpException) {
    final cause = error.cause;
    // A target the jump host cannot reach is reported as text; treat it like
    // any other network failure.
    return cause is String || isTransientConnectError(cause);
  }
  return error is! SSHAuthError &&
      error is! SSHHostkeyError &&
      error is! SshKeyException;
}

/// Connecting through a jump host failed at the jump host (or at the hop from
/// it to the next server). Names the hop so the user knows which server's
/// password, key or address to fix.
class SshJumpException implements Exception {
  const SshJumpException(this.jumpName, this.cause);

  /// Display name of the jump host.
  final String jumpName;

  /// The underlying error, or a description when it is not an exception.
  final Object cause;

  @override
  String toString() {
    final text = cause.toString();
    return 'Jump host $jumpName: '
        '${text.startsWith('Exception: ') ? text.substring(11) : text}';
  }
}
