import 'package:flutter/services.dart';

import 'core_api.dart';

/// The iOS app controls the system Packet Tunnel through a small native
/// channel. The Go daemon and its authenticated dashboard live in the
/// extension process and share their data folder through the App Group.
class IOSCore {
  IOSCore(this._dataDir);

  static const _channel = MethodChannel('arman_vpn/ios');
  final String _dataDir;

  static Future<String> dataDir() async {
    final path = await _channel.invokeMethod<String>('sharedContainerPath');
    if (path == null || path.isEmpty) {
      throw const CoreUnavailable(CoreProblem.notAnswering, 'App Group container unavailable');
    }
    return path;
  }

  /// Ensures the Packet Tunnel is running, then connects to the core API
  /// exposed on loopback by the extension's Go daemon.
  Future<CoreApi> connect() async {
    try {
      await _channel.invokeMethod<void>('ensureVPN');
      final api = CoreApi(await CoreLocator.locate(_dataDir));
      try {
        await api.status();
        return api;
      } on Exception {
        api.close();
        rethrow;
      }
    } on PlatformException catch (error) {
      throw CoreUnavailable(CoreProblem.exited, error.message ?? error.code);
    }
  }

  /// Turns packet routing on or off inside the already-running extension.
  static Future<void> setOn(bool on) async {
    try {
      await _channel.invokeMethod<void>('setProxyOn', {'on': on});
    } on PlatformException catch (error) {
      throw CoreApiException(0, error.message ?? error.code);
    }
  }
}
