import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';

enum _PrintChoice { retry, system, settings }

/// Serializes Android document printing across screens, including recovery
/// dialogs. The native transport owns the actual Bluetooth connection.
class AndroidInvoicePrinting {
  bool _busy = false;
  final _uncertain = <Object>{};

  Future<void> print(
    BuildContext context, {
    required Object document,
    required Future<AndroidPrinterPreferences> Function() loadPreferences,
    required Future<void> Function(AndroidPrinterPreferences) sendBluetooth,
    required Future<void> Function(PageSize?) printSystem,
    bool systemOnly = false,
  }) async {
    if (_busy) return;
    _busy = true;
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final l10n = AppLocalizations.of(context)!;
      final preferences = await loadPreferences();
      if (!context.mounted) return;
      var system = systemOnly ||
          preferences.connection == AndroidPrintConnection.systemPdf;
      var fallback = false;
      if (_uncertain.contains(document)) {
        final choice = await _ask(context,
            uncertain: true,
            allowRetry: !system,
            message: l10n.printerUncertainMessage);
        if (choice == null || !context.mounted) return;
        _uncertain.remove(document);
        system = choice == _PrintChoice.system;
        fallback = system &&
            !systemOnly &&
            preferences.connection == AndroidPrintConnection.bluetooth;
      }
      while (!system && context.mounted) {
        try {
          await sendBluetooth(preferences);
          if (context.mounted) {
            _notice(context, l10n.printerTransferCompleteMessage);
          }
          return;
        } catch (error) {
          final code = error is PlatformException ? error.code : null;
          if (code == 'busy') {
            if (context.mounted) _notice(context, l10n.printerBusyMessage);
            return;
          }
          final message = switch (code) {
            'bluetooth_off' => l10n.printerBluetoothOffMessage,
            'no_printer' => l10n.printerNotSelectedMessage,
            'not_paired' => l10n.printerUnpairedMessage,
            'permission_denied' => l10n.printerPermissionMessage,
            'connect_failed' ||
            'connect_timeout' ||
            'stream_failed' ||
            'unsupported' ||
            'bluetooth_error' =>
              l10n.printerConnectMessage,
            'receipt_preparation_failed' ||
            'invalid_job' =>
              l10n.printerPrepareMessage,
            _ => null,
          };
          // Unknown transport errors are also treated as potentially sent.
          final uncertain = message == null;
          if (uncertain) _uncertain.add(document);
          if (!context.mounted) return;
          final choice = await _ask(context,
              uncertain: uncertain,
              allowRetry: true,
              message: message ?? l10n.printerUncertainMessage,
              offerBluetoothSettings:
                  code == 'bluetooth_off' || code == 'not_paired');
          if (!context.mounted || choice == null) return;
          if (choice == _PrintChoice.settings) {
            try {
              await const MethodChannel('invoiso/android_settings')
                  .invokeMethod<void>('bluetooth');
            } catch (_) {
              if (context.mounted) {
                _notice(context, l10n.printerBluetoothSettingsFailed);
              }
            }
            return;
          }
          _uncertain.remove(document);
          system = choice == _PrintChoice.system;
          fallback = system;
        }
      }
      if (context.mounted) {
        await printSystem(fallback ? preferences.paper : null);
      }
    } catch (_) {
      if (context.mounted) {
        _notice(
            context, AppLocalizations.of(context)!.printerSystemFailedMessage);
      }
    } finally {
      _busy = false;
    }
  }

  Future<_PrintChoice?> _ask(
    BuildContext context, {
    required bool uncertain,
    required bool allowRetry,
    required String message,
    bool offerBluetoothSettings = false,
  }) =>
      showDialog<_PrintChoice>(
        context: context,
        builder: (context) {
          final l10n = AppLocalizations.of(context)!;
          return AlertDialog(
            scrollable: true,
            title: Text(uncertain
                ? l10n.printerUncertainTitle
                : l10n.printerBluetoothFailedTitle),
            content: Text(message),
            actions: [
              if (offerBluetoothSettings)
                TextButton(
                  onPressed: () =>
                      Navigator.pop(context, _PrintChoice.settings),
                  child: Text(l10n.printerOpenBluetoothSettings),
                ),
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l10n.actionCancel)),
              if (allowRetry)
                TextButton(
                  onPressed: () => Navigator.pop(context, _PrintChoice.retry),
                  child: Text(l10n.printerRetryBluetooth),
                ),
              TextButton(
                onPressed: () => Navigator.pop(context, _PrintChoice.system),
                child: Text(l10n.printerUseSystem),
              ),
            ],
          );
        },
      );

  void _notice(BuildContext context, String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
}
