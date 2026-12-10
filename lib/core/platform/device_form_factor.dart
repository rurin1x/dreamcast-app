import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _deviceChannel = MethodChannel('dream_cast/device');

/// Hardware form factor of the current device, detected once at startup.
final class DeviceFormFactor {
  const DeviceFormFactor({required this.isTelevision});

  final bool isTelevision;

  static const phone = DeviceFormFactor(isTelevision: false);

  static Future<DeviceFormFactor> detect() async {
    if (kIsWeb || !Platform.isAndroid) return phone;
    try {
      final isTv = await _deviceChannel.invokeMethod<bool>('isTv');
      return DeviceFormFactor(isTelevision: isTv ?? false);
    } on MissingPluginException {
      return phone;
    } on PlatformException {
      return phone;
    }
  }
}
