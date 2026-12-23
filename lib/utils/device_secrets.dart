import 'package:flutter/services.dart';

class DeviceSecrets {
  static const _channel = MethodChannel('invoiso/device_secrets');

  Future<String?> read(String name) =>
      _channel.invokeMethod<String>('read', {'name': name});

  Future<void> write(String name, String value) =>
      _channel.invokeMethod<void>('write', {'name': name, 'value': value});

  Future<void> delete(String name) =>
      _channel.invokeMethod<void>('delete', {'name': name});
}
