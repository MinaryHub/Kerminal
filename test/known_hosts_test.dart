import 'package:flutter_test/flutter_test.dart';
import 'package:kerminal/application/known_hosts.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<KnownHostsService> makeService() async {
    SharedPreferences.setMockInitialValues({});
    return KnownHostsService(await SharedPreferences.getInstance());
  }

  test('unknown host, then matched after trust', () async {
    final svc = await makeService();
    const fp = 'SHA256:abc123';

    expect(svc.check('h', 22, fp), HostKeyStatus.unknown);
    await svc.trust('h', 22, fp);
    expect(svc.check('h', 22, fp), HostKeyStatus.matched);
    expect(svc.fingerprintFor('h', 22), fp);
  });

  test('changed fingerprint is detected', () async {
    final svc = await makeService();
    await svc.trust('h', 22, 'SHA256:original');
    expect(svc.check('h', 22, 'SHA256:different'), HostKeyStatus.changed);
  });

  test('port is part of the identity', () async {
    final svc = await makeService();
    await svc.trust('h', 22, 'SHA256:a');
    expect(svc.check('h', 2222, 'SHA256:a'), HostKeyStatus.unknown);
  });

  test('forget removes a trusted host', () async {
    final svc = await makeService();
    await svc.trust('h', 22, 'SHA256:a');
    await svc.forget('h', 22);
    expect(svc.check('h', 22, 'SHA256:a'), HostKeyStatus.unknown);
  });

  test('normalizes hostname case and IPv6 brackets, keeping legacy reads',
      () async {
    SharedPreferences.setMockInitialValues({
      'known_hosts': '{"Legacy.Example.COM:22":"SHA256:old"}',
    });
    final svc = KnownHostsService(await SharedPreferences.getInstance());
    expect(
      svc.check('legacy.example.com', 22, 'SHA256:old'),
      HostKeyStatus.matched,
    );

    await svc.trust('Server.Example.COM', 22, 'SHA256:fp1');
    expect(
      svc.check('server.example.com', 22, 'SHA256:fp1'),
      HostKeyStatus.matched,
    );

    await svc.trust('[2001:DB8::1]', 2222, 'SHA256:v6');
    expect(
      svc.check('2001:db8::1', 2222, 'SHA256:v6'),
      HostKeyStatus.matched,
    );

    final all = svc.entries();
    expect(all.keys, containsAll(['server.example.com:22', '[2001:db8::1]:2222']));
    await svc.forgetKey('server.example.com:22');
    expect(svc.check('server.example.com', 22, 'SHA256:fp1'), HostKeyStatus.unknown);
    await svc.clearAll();
    expect(svc.entries(), isEmpty);
  });
}
