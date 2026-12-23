import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/repositories/settings_repository.dart';

enum AndroidPrintConnection { systemPdf, bluetooth }

enum BluetoothPrintMode { text, raster }

enum RasterCommand { gsV0, gsGraphics }

enum RfcommMode { secure, insecure }

typedef PairedPrinter = ({String name, String address});

class BluetoothTransmission {
  const BluetoothTransmission({
    this.rfcomm = RfcommMode.secure,
    this.chunkBytes = 512,
    this.chunkDelayMs = 8,
    this.closeDelayMs = 300,
  });

  final RfcommMode rfcomm;
  final int chunkBytes;
  final int chunkDelayMs;
  final int closeDelayMs;

  Map<String, Object> toMap() => {
        'rfcomm': rfcomm.name,
        'chunkBytes': chunkBytes,
        'chunkDelayMs': chunkDelayMs,
        'closeDelayMs': closeDelayMs,
      };
}

class AndroidPrinterPreferences {
  const AndroidPrinterPreferences({
    this.connection = AndroidPrintConnection.systemPdf,
    this.preferredPrinter,
    this.paper = PageSize.thermal58,
    this.mode = BluetoothPrintMode.text,
    this.rasterCommand = RasterCommand.gsV0,
    this.dots58 = 384,
    this.dots80 = 576,
    this.transmission = const BluetoothTransmission(),
  });

  final AndroidPrintConnection connection;
  final PairedPrinter? preferredPrinter;
  final PageSize paper;
  final BluetoothPrintMode mode;
  final RasterCommand rasterCommand;
  final int dots58;
  final int dots80;
  final BluetoothTransmission transmission;

  int get printableDots => paper == PageSize.thermal58 ? dots58 : dots80;

  AndroidPrinterPreferences copyWith({
    AndroidPrintConnection? connection,
    PairedPrinter? preferredPrinter,
    bool forgetPrinter = false,
    PageSize? paper,
    BluetoothPrintMode? mode,
    RasterCommand? rasterCommand,
    int? dots58,
    int? dots80,
    BluetoothTransmission? transmission,
  }) =>
      AndroidPrinterPreferences(
        connection: connection ?? this.connection,
        preferredPrinter:
            forgetPrinter ? null : preferredPrinter ?? this.preferredPrinter,
        paper: paper ?? this.paper,
        mode: mode ?? this.mode,
        rasterCommand: rasterCommand ?? this.rasterCommand,
        dots58: dots58 ?? this.dots58,
        dots80: dots80 ?? this.dots80,
        transmission: transmission ?? this.transmission,
      );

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
      int number(String key, int fallback, int min, int max, {int step = 1}) {
        final value = data[key];
        return value is int && value >= min && value <= max && value % step == 0
            ? value
            : fallback;
      }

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
        mode: data['mode'] == BluetoothPrintMode.raster.name
            ? BluetoothPrintMode.raster
            : BluetoothPrintMode.text,
        rasterCommand: data['rasterCommand'] == RasterCommand.gsGraphics.name
            ? RasterCommand.gsGraphics
            : RasterCommand.gsV0,
        dots58: number('dots58', 384, 128, 832, step: 8),
        dots80: number('dots80', 576, 128, 832, step: 8),
        transmission: BluetoothTransmission(
          rfcomm: data['rfcomm'] == RfcommMode.insecure.name
              ? RfcommMode.insecure
              : RfcommMode.secure,
          chunkBytes: number('chunkBytes', 512, 64, 4096),
          chunkDelayMs: number('chunkDelayMs', 8, 0, 100),
          closeDelayMs: number('closeDelayMs', 300, 0, 3000),
        ),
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
          'mode': mode.name,
          'rasterCommand': rasterCommand.name,
          'dots58': dots58,
          'dots80': dots80,
          ...transmission.toMap(),
        }),
      );
}

abstract interface class BluetoothPrinterTransport {
  Future<List<PairedPrinter>> pairedPrinters();
  Future<List<String>> checkConnection(
      String address, BluetoothTransmission transmission);
  Future<List<String>> send(
      String address, Uint8List bytes, BluetoothTransmission transmission);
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
  Future<List<String>> checkConnection(
          String address, BluetoothTransmission transmission) =>
      _transfer('checkConnection', address, transmission);

  @override
  Future<List<String>> send(String address, Uint8List bytes,
          BluetoothTransmission transmission) =>
      _transfer('send', address, transmission, bytes);

  Future<List<String>> _transfer(
          String method, String address, BluetoothTransmission transmission,
          [Uint8List? bytes]) async =>
      await _channel.invokeListMethod<String>(method, {
        'address': address,
        ...transmission.toMap(),
        if (bytes != null) 'bytes': bytes,
      }) ??
      const [];
}

/// Guards the entire job, including asynchronous settings and receipt preparation.
class BluetoothPrintJobs {
  BluetoothPrintJobs(this.transport);

  final BluetoothPrinterTransport transport;
  final _diagnostics = <String>[];
  bool _busy = false;

  String get diagnostics => _diagnostics.join('\n');

  void _log(String event) {
    if (_diagnostics.length >= 200) _diagnostics.removeAt(0);
    _diagnostics.add('${DateTime.now().toIso8601String()} $event');
  }

  Future<void> print(
    Future<AndroidPrinterPreferences> Function() loadPreferences,
    Future<List<int>> Function(AndroidPrinterPreferences preferences) receipt, {
    String? diagnosticTest,
  }) =>
      _run(() async {
        final preferences = await loadPreferences();
        final printer = preferences.preferredPrinter;
        final isRaster = diagnosticTest == 'raster test' ||
            (diagnosticTest == null &&
                preferences.mode == BluetoothPrintMode.raster);
        _log('Bluetooth Classic • ${diagnosticTest ?? preferences.mode.name} '
            '• ${preferences.paper.name}'
            '${isRaster ? ' • ${preferences.printableDots} dots • ${preferences.rasterCommand.name}' : ''}');
        if (printer == null) {
          throw PlatformException(
            code: 'no_printer',
            message: 'Select a paired printer in Settings → Printer.',
          );
        }
        final timer = Stopwatch()..start();
        final bytes = await receipt(preferences);
        _log(
            'Generated ${bytes.length} bytes in ${timer.elapsedMilliseconds} ms');
        await _recordTransfer(transport.send(printer.address,
            Uint8List.fromList(bytes), preferences.transmission));
      });

  Future<void> checkConnection(
          PairedPrinter printer, BluetoothTransmission transmission) =>
      _run(() async {
        _log('Bluetooth Classic • connection check');
        await _recordTransfer(
            transport.checkConnection(printer.address, transmission));
      });

  Future<List<PairedPrinter>> pairedPrinters() async {
    var devices = <PairedPrinter>[];
    await _run(() async {
      devices = await transport.pairedPrinters();
      _log('Bluetooth on • ${devices.length} paired Classic devices');
    });
    return devices;
  }

  Future<void> _recordTransfer(Future<List<String>> transfer) async {
    try {
      (await transfer).forEach(_log);
    } on PlatformException catch (error) {
      // Only the native transport details may be copied into the log.
      if (error.details case final List<Object?> details) {
        details.whereType<String>().forEach(_log);
      }
      rethrow;
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) {
      _log('Rejected overlapping printer operation');
      throw PlatformException(
        code: 'busy',
        message: 'A printer operation is already in progress.',
      );
    }
    _busy = true;
    try {
      await action();
    } catch (error) {
      _log(
          'Error: ${error is PlatformException ? error.code : error.runtimeType}');
      rethrow;
    } finally {
      _busy = false;
    }
  }
}

String printerErrorMessage(Object error) => error is PlatformException
    ? error.message ?? error.code
    : 'Unable to prepare the print job.';

const bluetoothPrintSent =
    'Bluetooth transfer finished. Check the printer for output before printing again.';
