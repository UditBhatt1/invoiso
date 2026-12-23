import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';
import 'package:invoiso/services/thermal_printer_service_v1.dart';
import 'package:invoiso/services/thermal_raster.dart';

class PrinterSettingsScreen extends ConsumerStatefulWidget {
  const PrinterSettingsScreen({super.key, this.printJobs});

  final BluetoothPrintJobs? printJobs;

  @override
  ConsumerState<PrinterSettingsScreen> createState() =>
      _PrinterSettingsScreenState();
}

class _PrinterSettingsScreenState extends ConsumerState<PrinterSettingsScreen> {
  AndroidPrinterPreferences? _preferences;
  List<PairedPrinter>? _devices;
  bool _busy = false;
  String? _status;

  BluetoothPrintJobs get _jobs =>
      widget.printJobs ?? ThermalPrinterService.bluetooth;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() => _run('Loading printer settings…', () async {
        _preferences = await AndroidPrinterPreferences.load(
            ref.read(settingsRepositoryProvider));
        return 'Ready';
      });

  Future<void> _run(String status, Future<String> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = status;
    });
    try {
      final message = await operation();
      if (mounted) setState(() => _status = message);
    } catch (error) {
      if (mounted) setState(() => _status = printerErrorMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save(AndroidPrinterPreferences preferences) =>
      _run('Saving printer settings…', () async {
        await preferences.save(ref.read(settingsRepositoryProvider));
        _preferences = preferences;
        return 'Printer settings saved.';
      });

  Future<void> _list() => _run('Checking paired devices…', () async {
        _devices = null;
        final devices = await _jobs.pairedPrinters();
        _devices = devices;
        if (devices.isEmpty) {
          return 'No paired Classic devices. Pair the printer in Android settings.';
        }
        final address = _preferences?.preferredPrinter?.address;
        return address != null && !devices.any((p) => p.address == address)
            ? 'Preferred printer is no longer paired. Choose another device.'
            : 'Choose your printer from the paired devices.';
      });

  Future<void> _test(String label,
          Future<List<int>> Function(AndroidPrinterPreferences) prepare) =>
      _run('Sending $label…', () async {
        await _jobs.print(() async => _preferences!, prepare,
            diagnosticTest: label);
        return bluetoothPrintSent;
      });

  Future<void> _showDiagnostics() {
    final log = _jobs.diagnostics;
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Bluetooth diagnostics'),
        scrollable: true,
        content: SizedBox(
          width: 480,
          child:
              SelectableText(log.isEmpty ? 'No printer operations yet.' : log),
        ),
        actions: [
          TextButton(
            onPressed: log.isEmpty
                ? null
                : () async {
                    await Clipboard.setData(ClipboardData(text: log));
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('Printer diagnostics copied.')));
                    }
                  },
            child: const Text('Copy diagnostics'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _editAdvanced(AndroidPrinterPreferences preferences) async {
    final form = GlobalKey<FormState>();
    final options = preferences.transmission;
    var chunkBytes = options.chunkBytes;
    var chunkDelay = options.chunkDelayMs;
    var closeDelay = options.closeDelayMs;
    var dots = preferences.printableDots;
    var rfcomm = options.rfcomm;
    var raster = preferences.rasterCommand;

    Widget numberField(
            String label, int value, int min, int max, void Function(int) save,
            {int step = 1}) =>
        TextFormField(
          initialValue: '$value',
          decoration: InputDecoration(labelText: label),
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          validator: (text) {
            final number = int.tryParse(text ?? '');
            if (number != null &&
                number >= min &&
                number <= max &&
                number % step == 0) {
              return null;
            }
            return 'Enter ${step == 1 ? 'a value' : 'a multiple of $step'} from $min to $max.';
          },
          onSaved: (text) => save(int.parse(text!)),
        );

    final updated = await showDialog<AndroidPrinterPreferences>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Bluetooth transmission'),
        scrollable: true,
        content: SizedBox(
          width: 400,
          child: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<RfcommMode>(
                  value: rfcomm,
                  decoration: const InputDecoration(labelText: 'RFCOMM socket'),
                  items: const [
                    DropdownMenuItem(
                        value: RfcommMode.secure, child: Text('Secure')),
                    DropdownMenuItem(
                        value: RfcommMode.insecure, child: Text('Insecure')),
                  ],
                  onChanged: (value) => rfcomm = value ?? rfcomm,
                ),
                numberField('Chunk size (bytes)', chunkBytes, 64, 4096,
                    (value) => chunkBytes = value),
                numberField('Delay between chunks (ms)', chunkDelay, 0, 100,
                    (value) => chunkDelay = value),
                numberField('Delay before closing (ms)', closeDelay, 0, 3000,
                    (value) => closeDelay = value),
                numberField('Printable width (dots)', dots, 128, 832,
                    (value) => dots = value,
                    step: 8),
                DropdownButtonFormField<RasterCommand>(
                  value: raster,
                  decoration:
                      const InputDecoration(labelText: 'Raster command'),
                  items: const [
                    DropdownMenuItem(
                        value: RasterCommand.gsV0, child: Text('GS v 0')),
                    DropdownMenuItem(
                        value: RasterCommand.gsGraphics, child: Text('GS ( L')),
                  ],
                  onChanged: (value) => raster = value ?? raster,
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              if (!form.currentState!.validate()) return;
              form.currentState!.save();
              Navigator.pop(
                  dialogContext,
                  preferences.copyWith(
                    rasterCommand: raster,
                    dots58:
                        preferences.paper == PageSize.thermal58 ? dots : null,
                    dots80:
                        preferences.paper == PageSize.thermal80 ? dots : null,
                    transmission: BluetoothTransmission(
                        rfcomm: rfcomm,
                        chunkBytes: chunkBytes,
                        chunkDelayMs: chunkDelay,
                        closeDelayMs: closeDelay),
                  ));
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (updated != null && mounted) await _save(updated);
  }

  @override
  Widget build(BuildContext context) {
    final preferences = _preferences;
    final printer = preferences?.preferredPrinter;
    final direct = preferences?.connection == AndroidPrintConnection.bluetooth;

    return Scaffold(
      appBar: AppBar(title: const Text('Printer')),
      bottomNavigationBar: _status == null
          ? null
          : SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_busy) const LinearProgressIndicator(),
                    Semantics(liveRegion: true, child: Text(_status!)),
                  ],
                ),
              ),
            ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (preferences != null) ...[
            DropdownButtonFormField<AndroidPrintConnection>(
              value: preferences.connection,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Connection type'),
              items: const [
                DropdownMenuItem(
                  value: AndroidPrintConnection.systemPdf,
                  child: Text('Android system print (PDF)'),
                ),
                DropdownMenuItem(
                  value: AndroidPrintConnection.bluetooth,
                  child: Text('Bluetooth Classic (ESC/POS)'),
                ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) {
                        _save(preferences.copyWith(connection: value));
                      }
                    },
            ),
            if (direct) ...[
              const SizedBox(height: 16),
              Text(printer == null
                  ? 'No preferred printer'
                  : 'Preferred printer: ${printer.name} (${printer.address})'),
              const SizedBox(height: 8),
              const Text(
                  'Pair the printer in Android Bluetooth settings first.'),
              Wrap(
                spacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: _busy ? null : _list,
                    child: const Text('List paired devices'),
                  ),
                  if (printer != null)
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () =>
                              _save(preferences.copyWith(forgetPrinter: true)),
                      child: const Text('Forget preferred printer'),
                    ),
                ],
              ),
              for (final device in _devices ?? const <PairedPrinter>[])
                ListTile(
                  title: Text(device.name),
                  subtitle: Text(device.address),
                  selected: device.address == printer?.address,
                  trailing: device.address == printer?.address
                      ? const Icon(Icons.check)
                      : null,
                  onTap: _busy
                      ? null
                      : () =>
                          _save(preferences.copyWith(preferredPrinter: device)),
                ),
              DropdownButtonFormField<PageSize>(
                value: preferences.paper,
                decoration: const InputDecoration(labelText: 'Paper width'),
                items: const [
                  DropdownMenuItem(
                      value: PageSize.thermal58, child: Text('58 mm')),
                  DropdownMenuItem(
                      value: PageSize.thermal80, child: Text('80 mm')),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          _save(preferences.copyWith(paper: value));
                        }
                      },
              ),
              DropdownButtonFormField<BluetoothPrintMode>(
                value: preferences.mode,
                isExpanded: true,
                decoration:
                    const InputDecoration(labelText: 'Bluetooth print mode'),
                items: const [
                  DropdownMenuItem(
                      value: BluetoothPrintMode.text,
                      child: Text('ESC/POS text')),
                  DropdownMenuItem(
                      value: BluetoothPrintMode.raster,
                      child: Text('ESC/POS raster image')),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          _save(preferences.copyWith(mode: value));
                        }
                      },
              ),
            ],
          ],
          if (preferences == null && !_busy)
            TextButton(onPressed: _load, child: const Text('Reload settings')),
          if (preferences != null)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Advanced printer settings'),
              children: [
                if (direct) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Bluetooth transmission'),
                    subtitle: Text(
                        '${preferences.transmission.rfcomm.name} RFCOMM · '
                        '${preferences.printableDots} dots · ${preferences.transmission.chunkBytes} bytes per chunk'),
                    trailing: const Icon(Icons.tune),
                    onTap: _busy ? null : () => _editAdvanced(preferences),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        OutlinedButton(
                          onPressed: _busy || printer == null
                              ? null
                              : () => _run('Connecting…', () async {
                                    await _jobs.checkConnection(
                                        printer, preferences.transmission);
                                    return 'RFCOMM connection opened and closed successfully.';
                                  }),
                          child: const Text('Check connection'),
                        ),
                        OutlinedButton(
                          onPressed: _busy || printer == null
                              ? null
                              : () => _test(
                                  'basic text test',
                                  (_) async => ThermalPrinterService
                                      .buildBasicTextTest()),
                          child: const Text('Basic text test'),
                        ),
                        OutlinedButton(
                          onPressed: _busy || printer == null
                              ? null
                              : () => _test(
                                  'raster test',
                                  (options) async =>
                                      thermalRasterTest(options)),
                          child: const Text('Raster image test'),
                        ),
                        OutlinedButton(
                          onPressed: _busy || printer == null
                              ? null
                              : () => _test(
                                  'standard receipt test',
                                  (options) =>
                                      ThermalPrinterService.buildTestReceipt(
                                          options.paper,
                                          printableDots:
                                              options.printableDots)),
                          child: const Text('Standard receipt test'),
                        ),
                      ],
                    ),
                  ),
                ],
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('View or copy diagnostics'),
                  trailing: const Icon(Icons.receipt_long_outlined),
                  onTap: _busy ? null : _showDiagnostics,
                ),
              ],
            ),
        ],
      ),
    );
  }
}
