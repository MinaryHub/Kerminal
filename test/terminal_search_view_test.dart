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

void main() {
  late SshTerminalController controller;

  Future<void> pump(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    controller = SshTerminalController();
    addTearDown(controller.dispose);
    controller.terminal.write(
      [for (var i = 0; i < 200; i++) 'line $i ${i % 50 == 7 ? 'ERROR' : 'ok'}']
          .join('\r\n'),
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
  }

  testWidgets('search finds hits, steps through them and closes',
      (tester) async {
    await pump(tester);
    await tester.tap(find.byIcon(Icons.search));
    await tester.pump();
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'error');
    await tester.pump();
    // Lines 7, 57, 107, 157; the newest is selected first.
    expect(find.text('4/4'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pump();
    expect(find.text('3/4'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pump();
    expect(find.text('1/4'), findsOneWidget, reason: 'wraps around');

    await tester.enterText(find.byType(TextField), 'nothing-here');
    await tester.pump();
    expect(find.text('No matches'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('a server copy (OSC 52) reaches the clipboard', (tester) async {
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
    await pump(tester);
    controller.terminal.write('\x1b]52;c;aGVsbG8=\x07');
    await tester.pump();
    expect(copied, 'hello');
    expect(find.text('Copied from the server'), findsOneWidget);
  });
}
