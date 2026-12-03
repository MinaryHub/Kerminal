import '../../domain/entities/port_forward.dart';
import 'port_forwarder_base.dart';

/// Browsers cannot listen on a local port.
const bool portForwardingSupported = false;

Future<LocalForwardListener> listenLocalForward(
  PortForward rule,
  TunnelDialer dial, {
  void Function()? onChange,
  void Function(Object error)? onConnectionError,
}) async =>
    throw const PortForwardException(
      'Port forwarding is not available in the browser.',
    );
