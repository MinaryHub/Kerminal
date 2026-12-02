import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/providers.dart';
import 'package:kerminal/domain/entities/host.dart';
import 'package:kerminal/presentation/hosts/add_edit_host_page.dart';

Host _host(String id, {String? jump}) => Host(
      id: id,
      label: id,
      hostname: '$id.example.com',
      port: 22,
      username: 'me',
      authMethod: AuthMethod.password,
      jumpHostId: jump,
    );

Future<void> _pump(WidgetTester tester, Host? editing, List<Host> hosts) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [hostsProvider.overrideWith((ref) => Stream.value(hosts))],
      child: MaterialApp(home: AddEditHostPage(existing: editing)),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('offers other servers, hiding ones that go through this one',
      (tester) async {
    final self = _host('db');
    await _pump(tester, self, [
      self,
      _host('bastion'),
      _host('child', jump: 'db'), // goes through db: would loop
      _host('grandchild', jump: 'child'),
    ]);
    expect(find.text('Direct (no jump host)'), findsOneWidget);
    await tester.tap(find.text('Direct (no jump host)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('bastion  ·'), findsWidgets);
    expect(find.textContaining('child  ·'), findsNothing);
    expect(find.textContaining('db  ·'), findsNothing);
  });

  testWidgets('a jump host that is not on this device is flagged',
      (tester) async {
    final self = _host('db', jump: 'gone');
    await _pump(tester, self, [self, _host('bastion')]);
    expect(find.text('Missing jump host'), findsOneWidget);
    expect(
      find.text('The saved jump host is not on this device — pick another'),
      findsOneWidget,
    );
  });
}
