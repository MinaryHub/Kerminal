/// Unlocking the app with the device's own lock: fingerprint, face, the
/// screen PIN, Touch ID or Windows Hello.
library;

export 'device_auth_base.dart';
export 'device_auth_stub.dart'
    if (dart.library.io) 'device_auth_io.dart';
