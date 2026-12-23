import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';
import 'package:invoiso/services/thermal_printer_service_v1.dart';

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
        final devices = await _jobs.transport.pairedPrinters();
        _devices = devices;
        if (devices.isEmpty) {
          return 'No paired Classic devices. Pair the printer in Android settings.';
        }
        final address = _preferences?.preferredPrinter?.address;
        return address != null && !devices.any((p) => p.address == address)
            ? 'Preferred printer is no longer paired. Choose another device.'
            : 'Choose your printer from the paired devices.';
      });

  @override
  Widget build(BuildContext context) {
    final preferences = _preferences;
    final printer = preferences?.preferredPrinter;
    final direct = preferences?.connection == AndroidPrintConnection.bluetooth;

    return Scaffold(
      appBar: AppBar(title: const Text('Printer')),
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
                      if (value == null) return;
                      _save(AndroidPrinterPreferences(
                        connection: value,
                        preferredPrinter: printer,
                        paper: preferences.paper,
                      ));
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
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  OutlinedButton(
                    onPressed: _busy ? null : _list,
                    child: const Text('List paired devices'),
                  ),
                  if (printer != null)
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _save(AndroidPrinterPreferences(
                                connection: preferences.connection,
                                paper: preferences.paper,
                              )),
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
                      : () => _save(AndroidPrinterPreferences(
                            connection: preferences.connection,
                            preferredPrinter: device,
                            paper: preferences.paper,
                          )),
                ),
              const SizedBox(height: 12),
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
                        if (value == null) return;
                        _save(AndroidPrinterPreferences(
                          connection: preferences.connection,
                          preferredPrinter: printer,
                          paper: value,
                        ));
                      },
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  OutlinedButton(
                    onPressed: _busy || printer == null
                        ? null
                        : () => _run('Connecting…', () async {
                              await _jobs.checkConnection(printer);
                              return 'Connection succeeded. Disconnected after check.';
                            }),
                    child: const Text('Check connection'),
                  ),
                  FilledButton(
                    onPressed: _busy || printer == null
                        ? null
                        : () => _run('Sending test receipt…', () async {
                              await _jobs.print(() async => preferences,
                                  ThermalPrinterService.buildTestReceipt);
                              return bluetoothPrintSent;
                            }),
                    child: const Text('Test print'),
                  ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 16),
          if (_busy) const LinearProgressIndicator(),
          if (_status != null)
            Semantics(liveRegion: true, child: Text(_status!)),
          if (preferences == null && !_busy)
            TextButton(onPressed: _load, child: const Text('Reload settings')),
        ],
      ),
    );
  }
}
