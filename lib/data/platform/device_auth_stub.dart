import 'device_auth_base.dart';

/// The browser has no access to the device lock.
DeviceAuth createDeviceAuth() => _NoDeviceAuth();

/// What the unlock is called on this platform; null where it is not offered.
String? deviceAuthName() => null;

class _NoDeviceAuth implements DeviceAuth {
  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<DeviceAuthResult> authenticate(String reason) async =>
      DeviceAuthResult.unavailable;
}
