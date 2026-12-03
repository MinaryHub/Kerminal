import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/providers.dart';
import 'package:kerminal/application/ssh_terminal_controller.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/domain/entities/port_forward.dart';
import 'package:kerminal/domain/entities/ssh_connection_request.dart';
import 'package:kerminal/presentation/hosts/add_edit_host_page.dart';
import 'package:kerminal/presentation/terminal/port_forwards_sheet.dart';

void _bigScreen(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('edit page: add a forward from a preset, then remove it',
      (tester) async {
    _bigScreen(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hostsProvider.overrideWith((ref) => Stream.value(const <Host>[])),
        ],
        child: const MaterialApp(home: AddEditHostPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Port forwarding'), findsOneWidget);
    expect(find.textContaining('Opened automatically'), findsOneWidget);

    await tester.tap(find.text('Add forward'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PostgreSQL'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(find.text('PostgreSQL'), findsOneWidget);
    expect(find.text('5432 → localhost:5432'), findsOneWidget);

    // The same local port again is refused in the dialog.
    await tester.tap(find.text('Add forward'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PostgreSQL').last);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(find.text('Already forwarded'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Remove'));
    await tester.pumpAndSettle();
    expect(find.text('5432 → localhost:5432'), findsNothing);
  });

  testWidgets('terminal sheet lists forwards with status and a switch',
      (tester) async {
    // Phone width: the row's controls must fit beside the title.
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = SshTerminalController();
    addTearDown(controller.dispose);
    controller.addForward(
      const PortForward(label: 'Web', localPort: 8080, remotePort: 80),
    );
    controller.addForward(
      const PortForward(
        localPort: 15432,
        remoteHost: 'database.internal.example.com',
        remotePort: 5432,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showPortForwardsSheet(
                  context,
                  controller: controller,
                  request: const SshConnectionRequest(
                    host: 'h',
                    port: 22,
                    username: 'u',
                    authKind: SshAuthKind.password,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Web'), findsOneWidget);
    expect(find.textContaining('Opens when connected'), findsNWidgets(2));
    expect(find.text('For this session only.'), findsOneWidget);

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('Off for this session'), findsOneWidget);
    expect(controller.forwards.first.status, ForwardStatus.off);
  });
}
