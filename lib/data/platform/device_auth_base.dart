/// How an unlock attempt ended.
enum DeviceAuthResult {
  /// The user proved who they are.
  success,

  /// Cancelled or not recognised; asking again may work.
  failed,

  /// The device has no lock set up (or no longer has one), so there is
  /// nothing to check against.
  unavailable,
}

/// Checks the device owner with the platform's lock screen.
abstract class DeviceAuth {
  /// Whether this device can check its owner at all.
  Future<bool> isAvailable();

  Future<DeviceAuthResult> authenticate(String reason);
}
