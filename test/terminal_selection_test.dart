import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/sessions.dart';
import 'package:kerminal/application/settings.dart';
import 'package:kerminal/application/ssh_terminal_controller.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';
import 'package:kerminal/presentation/terminal/terminal_session_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

/// Pumps a terminal with some text and returns its selection controller.
Future<(TerminalController, Offset)> _pump(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final controller = SshTerminalController();
  addTearDown(controller.dispose);
  controller.terminal.write(
    [for (var i = 0; i < 40; i++) 'line $i hello world'].join('\r\n'),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      child: MaterialApp(
        home: Scaffold(
          body: TerminalSessionView(
            session: TerminalSession(
              id: 's1',
              request: const SshConnectionRequest(
                host: 'example.com',
                port: 22,
                username: 'root',
                authKind: SshAuthKind.password,
              ),
              controller: controller,
            ),
            active: true,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  final view = find.byType(TerminalView);
  return (
    tester.widget<TerminalView>(view).controller!,
    tester.getTopLeft(view),
  );
}

/// Drags with the mouse from [from] to [to], in small steps.
Future<void> _drag(WidgetTester tester, Offset from, Offset to) async {
  final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  for (var i = 1; i <= 10; i++) {
    await g.moveTo(Offset.lerp(from, to, i / 10)!);
    await tester.pump(const Duration(milliseconds: 16));
  }
  await g.up();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  // Desktop: mouse selection and hardware-keyboard shortcuts.
  final desktop = TargetPlatformVariant.only(TargetPlatform.linux);

  testWidgets('a click that wobbles a few pixels still drops the selection',
      (tester) async {
    final (sel, tl) = await _pump(tester);
    await _drag(tester, tl + const Offset(10, 20), tl + const Offset(160, 40));
    expect(sel.selection, isNotNull);

    // Moves 3px while pressed: xterm reads it as a drag, which used to leave
    // a one-character block selected until the next keystroke.
    final click = await tester.startGesture(
      tl + const Offset(200, 120),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 30));
    await click.moveTo(tl + const Offset(203, 121));
    await tester.pump(const Duration(milliseconds: 30));
    await click.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(sel.selection, isNull);
  }, variant: desktop);

  testWidgets('a plain click drops it; a real drag still selects',
      (tester) async {
    final (sel, tl) = await _pump(tester);
    await _drag(tester, tl + const Offset(10, 20), tl + const Offset(160, 40));
    await tester.tapAt(tl + const Offset(200, 120),
        kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 400));
    expect(sel.selection, isNull);

    await _drag(tester, tl + const Offset(10, 60), tl + const Offset(80, 60));
    expect(sel.selection, isNotNull);
  }, variant: desktop);

  testWidgets('a right click keeps the selection for the menu',
      (tester) async {
    final (sel, tl) = await _pump(tester);
    await _drag(tester, tl + const Offset(10, 20), tl + const Offset(160, 40));
    await tester.tapAt(
      tl + const Offset(50, 30),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    expect(sel.selection, isNotNull);
  }, variant: desktop);

  testWidgets('Ctrl+Shift+C copies and drops the selection', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    final (sel, tl) = await _pump(tester);
    await _drag(tester, tl + const Offset(10, 20), tl + const Offset(160, 40));
    expect(sel.selection, isNotNull);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(copied, contains('line'));
    expect(sel.selection, isNull);
  }, variant: desktop);
}
