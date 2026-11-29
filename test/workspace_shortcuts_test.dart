import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/data/ssh/ssh_service.dart';
import 'package:kerminal/presentation/terminal/workspace_shortcuts.dart';

void main() {
  const k = LogicalKeyboardKey.keyT;

  group('Apple (⌘)', () {
    WorkspaceCommand? mac(
      LogicalKeyboardKey key, {
      bool meta = false,
      bool control = false,
      bool shift = false,
      bool alt = false,
    }) =>
        resolveWorkspaceShortcut(
          key,
          apple: true,
          meta: meta,
          control: control,
          shift: shift,
          alt: alt,
        );

    test('⌘T opens a connection, ⌘W closes', () {
      expect(mac(k, meta: true), isA<NewConnection>());
      expect(mac(LogicalKeyboardKey.keyW, meta: true), isA<CloseTab>());
      expect(
        mac(LogicalKeyboardKey.keyD, meta: true, shift: true),
        isA<DuplicateTab>(),
      );
      // Plain ⌘D is left alone.
      expect(mac(LogicalKeyboardKey.keyD, meta: true), isNull);
    });

    test('⌘1…8 pick a tab, ⌘9 the last', () {
      final one = mac(LogicalKeyboardKey.digit1, meta: true) as SelectTab;
      expect(one.index, 0);
      final eight = mac(LogicalKeyboardKey.digit8, meta: true) as SelectTab;
      expect(eight.index, 7);
      final nine = mac(LogicalKeyboardKey.digit9, meta: true) as SelectTab;
      expect(nine.index, isNull);
    });

    test('⌘⇧] / ⌘⇧[ and Ctrl+Tab cycle', () {
      final next = mac(
        LogicalKeyboardKey.bracketRight,
        meta: true,
        shift: true,
      ) as CycleTab;
      expect(next.step, 1);
      final prev = mac(
        LogicalKeyboardKey.braceLeft,
        meta: true,
        shift: true,
      ) as CycleTab;
      expect(prev.step, -1);
      expect(
        (mac(LogicalKeyboardKey.tab, control: true) as CycleTab).step,
        1,
      );
      expect(
        (mac(LogicalKeyboardKey.tab, control: true, shift: true) as CycleTab)
            .step,
        -1,
      );
    });

    test('Ctrl keys stay with the shell', () {
      expect(mac(k, control: true), isNull);
      expect(mac(LogicalKeyboardKey.keyW, control: true), isNull);
      expect(mac(LogicalKeyboardKey.digit1, control: true), isNull);
    });

    test('font-size keys and Option combos are not tab commands', () {
      expect(mac(LogicalKeyboardKey.digit0, meta: true), isNull);
      expect(mac(LogicalKeyboardKey.equal, meta: true), isNull);
      expect(mac(k, meta: true, alt: true), isNull);
      expect(mac(k), isNull);
    });
  });

  group('Windows / Linux (Ctrl)', () {
    WorkspaceCommand? pc(
      LogicalKeyboardKey key, {
      bool control = false,
      bool shift = false,
    }) =>
        resolveWorkspaceShortcut(
          key,
          apple: false,
          control: control,
          shift: shift,
        );

    test('Ctrl+T / Ctrl+W go to the shell; Ctrl+Shift opens and closes', () {
      expect(pc(k, control: true), isNull);
      expect(pc(LogicalKeyboardKey.keyW, control: true), isNull);
      expect(pc(k, control: true, shift: true), isA<NewConnection>());
      expect(
        pc(LogicalKeyboardKey.keyW, control: true, shift: true),
        isA<CloseTab>(),
      );
      expect(
        pc(LogicalKeyboardKey.keyD, control: true, shift: true),
        isA<DuplicateTab>(),
      );
      // Ctrl+D is the shell's end-of-input.
      expect(pc(LogicalKeyboardKey.keyD, control: true), isNull);
    });

    test('Ctrl+1…9, Ctrl+Tab and Ctrl+PgUp/PgDn switch tabs', () {
      expect(
        (pc(LogicalKeyboardKey.digit3, control: true) as SelectTab).index,
        2,
      );
      expect(
        (pc(LogicalKeyboardKey.tab, control: true) as CycleTab).step,
        1,
      );
      expect(
        (pc(LogicalKeyboardKey.pageDown, control: true) as CycleTab).step,
        1,
      );
      expect(
        (pc(LogicalKeyboardKey.pageUp, control: true) as CycleTab).step,
        -1,
      );
    });

    test('Ctrl+Shift+C / V stay copy and paste', () {
      expect(pc(LogicalKeyboardKey.keyC, control: true, shift: true), isNull);
      expect(pc(LogicalKeyboardKey.keyV, control: true, shift: true), isNull);
    });
  });

  group('isTransientConnectError', () {
    test('network failures are retried', () {
      expect(isTransientConnectError(const SocketException('refused')), isTrue);
      expect(isTransientConnectError(TimeoutException('slow')), isTrue);
    });

    test('credential and host-key failures are not', () {
      expect(isTransientConnectError(SSHAuthFailError('denied')), isFalse);
      expect(isTransientConnectError(SSHAuthAbortError('closed')), isFalse);
      expect(isTransientConnectError(SSHHostkeyError('rejected')), isFalse);
      expect(
        isTransientConnectError(const SshKeyException('bad key')),
        isFalse,
      );
    });
  });
}
