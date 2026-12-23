import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_item.dart';
import 'package:invoiso/models/invoice_payment.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/repositories/settings_repository.dart';
import 'package:invoiso/screens/settings/printer_settings_screen.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';
import 'package:invoiso/services/pdf/pdf_service.dart';
import 'package:invoiso/services/pdf/pdf_settings.dart';
import 'package:invoiso/services/pdf/pdf_template_thermal.dart';
import 'package:invoiso/services/thermal_printer_service_v1.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

const _ezo = (name: 'EZO', address: '00:11:22:33:44:55');
const _preferred = AndroidPrinterPreferences(
  connection: AndroidPrintConnection.bluetooth,
  preferredPrinter: _ezo,
);

class _Settings extends Fake implements SettingsRepository {
  final values = <SettingKey, String>{};

  @override
  Future<String?> getSetting(SettingKey key) async => values[key];

  @override
  Future<void> setSetting(SettingKey key, String value) async {
    values[key] = value;
  }
}

class _Printer implements BluetoothPrinterTransport {
  String? address;
  Uint8List? bytes;
  Object? failure;
  int sends = 0;

  @override
  Future<List<PairedPrinter>> pairedPrinters() async => [_ezo];

  @override
  Future<void> checkConnection(String address) async {
    if (failure case final error?) throw error;
    this.address = address;
  }

  @override
  Future<void> send(String address, Uint8List bytes) async {
    sends++;
    this.address = address;
    this.bytes = bytes;
    if (failure case final error?) throw error;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('printer preferences round trip and malformed data defaults to 58 mm',
      () async {
    final repo = _Settings();
    expect(
        (await AndroidPrinterPreferences.load(repo)).paper, PageSize.thermal58);
    await const AndroidPrinterPreferences(
      connection: AndroidPrintConnection.bluetooth,
      preferredPrinter: _ezo,
      paper: PageSize.thermal80,
    ).save(repo);
    final saved = await AndroidPrinterPreferences.load(repo);
    expect(saved.connection, AndroidPrintConnection.bluetooth);
    expect(saved.preferredPrinter, _ezo);
    expect(saved.paper, PageSize.thermal80);
    repo.values[SettingKey.androidPrinterPreferences] = '{invalid';
    expect(
        (await AndroidPrinterPreferences.load(repo)).preferredPrinter, isNull);
  });

  test(
      'duplicate jobs are rejected during preparation and failed writes are not retried',
      () async {
    final transport = _Printer();
    final jobs = BluetoothPrintJobs(transport);
    final prepare = Completer<List<int>>();
    final first = jobs.print(() async => _preferred, (_) => prepare.future);
    await expectLater(
      jobs.print(() async => _preferred, (_) async => [1]),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'busy')),
    );
    prepare.complete([1, 2, 3]);
    await first;
    expect(transport.address, _ezo.address);
    expect(transport.bytes, [1, 2, 3]);
    expect(transport.sends, 1);
    transport.failure = PlatformException(code: 'write_failed');
    await expectLater(
      jobs.print(() async => _preferred, (_) async => [4]),
      throwsA(isA<PlatformException>()
          .having((e) => e.code, 'code', 'write_failed')),
    );
    expect(transport.sends, 2);
    transport.failure = null;
    await jobs.print(() async => _preferred, (_) async => [5]);
    expect(transport.sends, 3);
  });

  test('no preferred printer prevents rendering and sending', () async {
    final transport = _Printer();
    final jobs = BluetoothPrintJobs(transport);
    await expectLater(
      jobs.print(() async => const AndroidPrinterPreferences(),
          (_) async => fail('No receipt should be generated')),
      throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'no_printer')),
    );
    expect(transport.sends, 0);
  });

  test('58 mm diagnostic receipt uses a 32-column rule and forward feed only',
      () async {
    final bytes =
        await ThermalPrinterService.buildTestReceipt(PageSize.thermal58);
    final raw = latin1.decode(bytes);
    expect(raw, contains('58 mm / 384 dots'));
    expect(raw, contains('-' * 32));
    expect(raw, isNot(contains('-' * 33)));
    expect(raw, isNot(contains('\x1dV'))); // GS V cutter
    expect(raw, isNot(contains('\x1be'))); // ESC e reverse feed
    expect(bytes.sublist(bytes.length - 3), [0x1b, 0x64, 3]);
  });

  test(
      'ESC/POS wraps names, retains totals and payments, and omits cutter commands',
      () async {
    final paper = PDFService.pageSizeToFormat(PageSize.thermal58);
    final day = DateTime(2026, 12, 22);
    final product = Product(
        id: 'p',
        name: 'ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890',
        description: '',
        price: 100,
        stock: 4,
        hsncode: '1101',
        tax_rate: 18);
    final invoice = Invoice(
      id: '1',
      invoiceNumber: '123',
      date: day,
      type: 'Invoice',
      customer: Customer(
          id: 'c',
          name: 'Customer',
          email: '',
          phone: '',
          address: '',
          gstin: ''),
      items: [
        InvoiceItem(product: product, quantity: 2.5, discount: 10),
        InvoiceItem(product: product, quantity: 1),
      ],
      taxMode: TaxMode.perItem,
      payments: [
        InvoicePayment(
            id: 'paid',
            invoiceId: '1',
            invoiceNumber: '123',
            receiptNumber: '1',
            amountPaid: 100,
            taxAmountPaid: 0,
            previouslyPaid: 0,
            balanceAfter: 100,
            datePaid: day,
            paymentMethod: 'Cash'),
      ],
    );
    final settings = PdfGenerationSettings(
      company: null,
      template: InvoiceTemplate.thermal,
      invoicePrefix: 'INV-',
      showGst: true,
      showQuantity: true,
      showDiscount: true,
      showTypeTag: true,
      businessType: BusinessType.both,
      upiEntries: const [],
      showQrStr: null,
      showBankDetails: false,
      bankAccounts: const [],
      logoPosition: LogoPosition.left,
      logoSizePx: 0,
      logoBytes: null,
      thankYouNote: 'Thank you',
      datePattern: 'dd/MM/yyyy',
      showFooterBranding: true,
      themeColor: null,
      showPreviousBalance: false,
      pageFormat: paper,
      pageSize: PageSize.thermal58,
      showTotalQuantity: true,
      pdfTheme: pw.ThemeData.base(),
      showCgstSgst: true,
    );
    final before = invoice.total;
    final data = await ThermalPrinterService.encodeReceipt(
      invoice,
      settings,
      manualTear: true,
      margin: -9,
    );
    final raw = latin1.decode(data);
    expect(raw, contains('ABCDEFGHIJKLMNOPQRSTUVWXYZ123456'));
    expect(raw, contains('7890'));
    expect(raw, isNot(contains(product.name)));
    expect(raw, contains('Qty:2.50'));
    expect(raw, contains('Disc:'));
    expect(raw, contains('GST'));
    expect(raw, contains('TOTAL'));
    expect(raw, contains('INR'));
    expect(raw, contains('Cash'));
    expect(raw, isNot(contains('\x1dV')));
    expect(raw, isNot(contains('\x1be')));
    expect(invoice.total, before);
  });

  test('thermal PDF uses the roll width and grows with its contents', () async {
    final day = DateTime(2026, 12, 22);
    final product = Product(
        id: 'p',
        name: 'Extra long product name with GST',
        description: 'Additional item details',
        price: 1234.50,
        stock: 4,
        hsncode: '1101',
        tax_rate: 18);
    Future<PdfPageFormat> format(PageSize paper, int count) async {
      final invoice = Invoice(
        id: '1',
        invoiceNumber: '123',
        date: day,
        type: 'Invoice',
        customer: Customer(
            id: 'c',
            name: 'Customer with a long name',
            email: '',
            phone: '',
            address: '',
            gstin: ''),
        items: List.generate(count,
            (_) => InvoiceItem(product: product, quantity: 2.5, discount: 10)),
        taxMode: TaxMode.perItem,
        currencySymbol: 'Rs.',
        payments: [
          InvoicePayment(
              id: 'paid',
              invoiceId: '1',
              invoiceNumber: '123',
              receiptNumber: '1',
              amountPaid: 100,
              taxAmountPaid: 0,
              previouslyPaid: 0,
              balanceAfter: 100,
              datePaid: day,
              paymentMethod: 'Cash'),
        ],
      );
      final totalBefore = invoice.total;
      final pdf = pw.Document();
      pdf.addPage(buildThermalTemplate(invoice, null, 'Rs.', 'INV-',
          pageFormat: PDFService.pageSizeToFormat(paper),
          pageSize: paper,
          showDescription: true,
          showCgstSgst: true));
      expect(await pdf.save(), isNotEmpty);
      expect(invoice.total, totalBefore);
      return pdf.document.pdfPageList.pages.single.pageFormat;
    }

    final short = await format(PageSize.thermal58, 1);
    final long = await format(PageSize.thermal58, 12);
    final wide = await format(PageSize.thermal80, 3);
    expect(short.width, closeTo(58 * PdfPageFormat.mm, 0.1));
    expect(wide.width, closeTo(80 * PdfPageFormat.mm, 0.1));
    expect(long.height.isFinite, isTrue);
    expect(long.height, greaterThan(short.height));
  });

  testWidgets(
      'preferred selection, change, test failure and forget are visible',
      (tester) async {
    final repo = _Settings();
    final transport = _Printer();
    await const AndroidPrinterPreferences(
      connection: AndroidPrintConnection.bluetooth,
    ).save(repo);
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [settingsRepositoryProvider.overrideWithValue(repo)],
      child: MaterialApp(
        home: PrinterSettingsScreen(printJobs: BluetoothPrintJobs(transport)),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('No preferred printer'), findsOneWidget);
    await tester.tap(find.text('List paired devices'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('EZO'));
    await tester.pumpAndSettle();
    expect((await AndroidPrinterPreferences.load(repo)).preferredPrinter, _ezo);
    transport.failure = PlatformException(
        code: 'bluetooth_off', message: 'Turn on Bluetooth and try again.');
    await tester.ensureVisible(find.text('Check connection'));
    await tester.tap(find.text('Check connection'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Turn on Bluetooth and try again.'));
    expect(find.text('Turn on Bluetooth and try again.'), findsOneWidget);
    await tester.ensureVisible(find.text('Forget preferred printer'));
    await tester.tap(find.text('Forget preferred printer'));
    await tester.pumpAndSettle();
    expect(
        (await AndroidPrinterPreferences.load(repo)).preferredPrinter, isNull);
    expect(tester.takeException(), isNull);
  });
}
