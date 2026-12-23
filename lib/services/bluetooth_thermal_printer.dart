import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/repositories/settings_repository.dart';

enum AndroidPrintConnection { systemPdf, bluetooth }

typedef PairedPrinter = ({String name, String address});

class AndroidPrinterPreferences {
  const AndroidPrinterPreferences({
    this.connection = AndroidPrintConnection.systemPdf,
    this.preferredPrinter,
    this.paper = PageSize.thermal58,
  });

  final AndroidPrintConnection connection;
  final PairedPrinter? preferredPrinter;
  final PageSize paper;

  static Future<AndroidPrinterPreferences> load(SettingsRepository repo) async {
    final raw = await repo.getSetting(SettingKey.androidPrinterPreferences);
    if (raw == null) return const AndroidPrinterPreferences();
    try {
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic>) {
        return const AndroidPrinterPreferences();
      }
      final address = data['address'];
      final name = data['name'];
      return AndroidPrinterPreferences(
        connection: data['connection'] == AndroidPrintConnection.bluetooth.name
            ? AndroidPrintConnection.bluetooth
            : AndroidPrintConnection.systemPdf,
        preferredPrinter: address is String && address.isNotEmpty
            ? (address: address, name: name is String ? name : address)
            : null,
        paper: data['paper'] == PageSize.thermal80.name
            ? PageSize.thermal80
            : PageSize.thermal58,
      );
    } on FormatException {
      return const AndroidPrinterPreferences();
    }
  }

  Future<void> save(SettingsRepository repo) => repo.setSetting(
        SettingKey.androidPrinterPreferences,
        jsonEncode({
          'connection': connection.name,
          'paper': paper.name,
          'address': preferredPrinter?.address,
          'name': preferredPrinter?.name,
        }),
      );
}

abstract interface class BluetoothPrinterTransport {
  Future<List<PairedPrinter>> pairedPrinters();
  Future<void> checkConnection(String address);
  Future<void> send(String address, Uint8List bytes);
}

class AndroidBluetoothPrinterTransport implements BluetoothPrinterTransport {
  const AndroidBluetoothPrinterTransport();

  static const _channel = MethodChannel('invoiso/paired_thermal_printer');

  @override
  Future<List<PairedPrinter>> pairedPrinters() async {
    final devices = await _channel
        .invokeListMethod<Map<Object?, Object?>>('pairedPrinters');
    return [
      for (final device in devices ?? const [])
        (name: device['name'] as String, address: device['address'] as String),
    ];
  }

  @override
  Future<void> checkConnection(String address) =>
      _channel.invokeMethod<void>('checkConnection', {'address': address});

  @override
  Future<void> send(String address, Uint8List bytes) =>
      _channel.invokeMethod<void>('send', {'address': address, 'bytes': bytes});
}

/// Guards the entire job, including asynchronous settings and receipt preparation.
class BluetoothPrintJobs {
  BluetoothPrintJobs(this.transport);

  final BluetoothPrinterTransport transport;
  bool _busy = false;

  Future<void> print(
    Future<AndroidPrinterPreferences> Function() loadPreferences,
    Future<List<int>> Function(PageSize paper) receipt,
  ) =>
      _run(() async {
        final preferences = await loadPreferences();
        final printer = preferences.preferredPrinter;
        if (printer == null) {
          throw PlatformException(
            code: 'no_printer',
            message: 'Select a paired printer in Settings → Printer.',
          );
        }
        final bytes = await receipt(preferences.paper);
        await transport.send(printer.address, Uint8List.fromList(bytes));
      });

  Future<void> checkConnection(PairedPrinter printer) =>
      _run(() => transport.checkConnection(printer.address));

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) {
      throw PlatformException(
        code: 'busy',
        message: 'A printer operation is already in progress.',
      );
    }
    _busy = true;
    try {
      await action();
    } finally {
      _busy = false;
    }
  }
}

String printerErrorMessage(Object error) =>
    error is PlatformException ? error.message ?? error.code : error.toString();

const bluetoothPrintSent = 'Data sent to printer. Check the printed receipt.';
