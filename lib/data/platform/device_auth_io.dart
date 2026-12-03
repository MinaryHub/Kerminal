import 'dart:io';

import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';

import 'device_auth_base.dart';

DeviceAuth createDeviceAuth() => _LocalDeviceAuth();

/// What the unlock is called on this platform; null where it is not offered
/// (Linux has no system API for it).
String? deviceAuthName() {
  if (Platform.isAndroid) return 'fingerprint, face or screen lock';
  if (Platform.isIOS) return 'Face ID or Touch ID';
  if (Platform.isMacOS) return 'Touch ID or your password';
  if (Platform.isWindows) return 'Windows Hello';
  return null;
}

class _LocalDeviceAuth implements DeviceAuth {
  final _auth = LocalAuthentication();

  static const _device = MethodChannel('kerminal/device');

  @override
  Future<bool> isAvailable() async {
    if (deviceAuthName() == null) return false;
    // Android 8 and older show the fingerprint dialog with a theme this app
    // does not use, which crashes; Android 9 brought the system prompt.
    if (Platform.isAndroid) {
      try {
        final sdk = await _device.invokeMethod<int>('sdkInt');
        if (sdk == null || sdk < 28) return false;
      } on PlatformException {
        return false;
      } on MissingPluginException {
        return false;
      }
    }
    try {
      return await _auth.isDeviceSupported();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<DeviceAuthResult> authenticate(String reason) async {
    try {
      // Not biometric-only: the screen PIN or password is a fine fallback,
      // and the only one on a device without a sensor.
      final ok = await _auth.authenticate(
        localizedReason: reason,
        persistAcrossBackgrounding: true,
      );
      return ok ? DeviceAuthResult.success : DeviceAuthResult.failed;
    } on LocalAuthException catch (e) {
      return switch (e.code) {
        LocalAuthExceptionCode.noCredentialsSet ||
        LocalAuthExceptionCode.noBiometricHardware =>
          DeviceAuthResult.unavailable,
        _ => DeviceAuthResult.failed,
      };
    } on PlatformException {
      return DeviceAuthResult.failed;
    } on MissingPluginException {
      return DeviceAuthResult.unavailable;
    }
  }
}
