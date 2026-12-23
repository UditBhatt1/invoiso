import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/services/android_invoice_printing.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';

void main() {
  const bluetooth = AndroidPrinterPreferences(
    connection: AndroidPrintConnection.bluetooth,
    paper: PageSize.thermal80,
  );

  Future<BuildContext> mount(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: Builder(builder: (value) {
        context = value;
        return const SizedBox();
      })),
    ));
    return context;
  }

  for (final (code, message) in [
    ('bluetooth_off', 'Bluetooth is turned off'),
    ('permission_denied', 'Bluetooth permission is required'),
    ('no_printer', 'No printer selected'),
    ('not_paired', 'The selected printer is no longer paired'),
    ('connect_failed', 'Could not connect to your printer'),
  ]) {
    testWidgets('$code waits for an explicit system print choice',
        (tester) async {
      final context = await mount(tester);
      final printing = AndroidInvoicePrinting();
      var attempts = 0;
      AndroidPrinterPreferences? used;
      final systemPapers = <PageSize?>[];
      final job = printing.print(context,
          document: 'invoice',
          loadPreferences: () async => bluetooth,
          sendBluetooth: (preferences) async {
            used = preferences;
            attempts++;
            throw PlatformException(code: code, message: 'internal details');
          },
          printSystem: (paper) async => systemPapers.add(paper));
      await tester.pumpAndSettle();
      expect(find.textContaining(message), findsOneWidget,
          reason: tester
              .widgetList<Text>(find.byType(Text))
              .map((widget) => widget.data)
              .join(', '));
      expect(used, same(bluetooth));
      expect(find.textContaining('internal details'), findsNothing);
      expect(find.text('Retry Bluetooth'), findsOneWidget);
      expect(systemPapers, isEmpty);
      expect(attempts, 1);
      await tester.tap(find.text('Use System Printing'));
      await tester.pumpAndSettle();
      await job;
      expect(systemPapers, [PageSize.thermal80]);
      expect(attempts, 1);
    });
  }

  for (final code in ['write_failed', 'write_timeout']) {
    testWidgets('$code requires confirmation even after closing the warning',
        (tester) async {
      final context = await mount(tester);
      final printing = AndroidInvoicePrinting();
      var attempts = 0;
      var system = 0;
      Future<void> start() => printing.print(context,
          document: 'invoice',
          loadPreferences: () async => bluetooth,
          sendBluetooth: (_) async {
            attempts++;
            if (attempts == 1) throw PlatformException(code: code);
          },
          printSystem: (_) async => system++);

      final first = start();
      await tester.pumpAndSettle();
      await start(); // A second tap while the recovery dialog is up.
      expect(attempts, 1);
      expect(find.textContaining('may have printed partially or completely'),
          findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await first;
      expect(system, 0);

      final next = start();
      await tester.pumpAndSettle();
      expect(attempts, 1);
      await tester.tap(find.text('Retry Bluetooth'));
      await tester.pumpAndSettle();
      await next;
      expect(attempts, 2);
      expect(system, 0);
    });
  }

  testWidgets('system preference and system-only jobs use the print framework',
      (tester) async {
    final context = await mount(tester);
    final printing = AndroidInvoicePrinting();
    for (final systemOnly in [false, true]) {
      var opened = false;
      await printing.print(context,
          document: 'invoice',
          systemOnly: systemOnly,
          loadPreferences: () async =>
              systemOnly ? bluetooth : const AndroidPrinterPreferences(),
          sendBluetooth: (_) async =>
              fail('System print does not open Bluetooth'),
          printSystem: (paper) async {
            expect(paper, isNull);
            opened = true;
          });
      expect(opened, isTrue);
    }
  });
}
