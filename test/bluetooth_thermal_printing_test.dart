import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:invoiso/common/common.dart';
import 'package:invoiso/common/constants.dart';
import 'package:invoiso/models/company_info.dart';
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
import 'package:invoiso/services/thermal_raster.dart';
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
  Future<List<String>> checkConnection(
      String address, BluetoothTransmission transmission) async {
    if (failure case final error?) throw error;
    this.address = address;
    return const [];
  }

  @override
  Future<List<String>> send(String address, Uint8List bytes,
      BluetoothTransmission transmission) async {
    sends++;
    this.address = address;
    this.bytes = bytes;
    if (failure case final error?) throw error;
    return const [];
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
      mode: BluetoothPrintMode.raster,
      rasterCommand: RasterCommand.gsGraphics,
      dots80: 512,
      transmission: BluetoothTransmission(
          rfcomm: RfcommMode.insecure,
          chunkBytes: 128,
          chunkDelayMs: 0,
          closeDelayMs: 900),
    ).save(repo);
    final saved = await AndroidPrinterPreferences.load(repo);
    expect(saved.connection, AndroidPrintConnection.bluetooth);
    expect(saved.preferredPrinter, _ezo);
    expect(saved.paper, PageSize.thermal80);
    expect(saved.printableDots, 512);
    expect(saved.copyWith(paper: PageSize.thermal58).printableDots, 384);
    expect(saved.mode, BluetoothPrintMode.raster);
    expect(saved.rasterCommand, RasterCommand.gsGraphics);
    expect(saved.copyWith(connection: AndroidPrintConnection.systemPdf).mode,
        BluetoothPrintMode.raster);
    expect(saved.transmission.toMap(), {
      'rfcomm': 'insecure',
      'chunkBytes': 128,
      'chunkDelayMs': 0,
      'closeDelayMs': 900,
    });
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

  test('native channel forwards explicit pacing and RFCOMM mode', () async {
    const channel = MethodChannel('invoiso/paired_thermal_printer');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return ['RFCOMM closed'];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final transport = AndroidBluetoothPrinterTransport();
    final bytes = Uint8List.fromList([27, 64, 10]);
    final result = await transport.send(
        _ezo.address,
        bytes,
        const BluetoothTransmission(
            rfcomm: RfcommMode.insecure,
            chunkBytes: 128,
            chunkDelayMs: 25,
            closeDelayMs: 500));
    expect(result, ['RFCOMM closed']);
    expect(calls.single.method, 'send');
    expect(calls.single.arguments, {
      'address': _ezo.address,
      'bytes': bytes,
      'rfcomm': 'insecure',
      'chunkBytes': 128,
      'chunkDelayMs': 25,
      'closeDelayMs': 500,
    });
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

  test('basic text diagnostic contains only initialization, ASCII and feed',
      () {
    final bytes = ThermalPrinterService.buildBasicTextTest();
    expect(bytes.take(2), [0x1b, 0x40]);
    expect(ascii.decode(bytes.sublist(2, bytes.length - escPosFeed.length)),
        'Invoiso text test\nBluetooth ESC/POS\n');
    expect(bytes.skip(bytes.length - escPosFeed.length), escPosFeed);
  });

  test('raster tests encode exact printable widths with both commands', () {
    for (final (paper, dots) in [
      (PageSize.thermal58, 384),
      (PageSize.thermal80, 512)
    ]) {
      for (final command in RasterCommand.values) {
        final bytes = thermalRasterTest(AndroidPrinterPreferences(
            paper: paper, dots80: 512, rasterCommand: command));
        expect(bytes.take(2), escPosInitialize);
        expect(bytes.skip(bytes.length - escPosFeed.length), escPosFeed);
        if (command == RasterCommand.gsV0) {
          expect(
              bytes.sublist(2, 10), [0x1d, 0x76, 0x30, 0, dots ~/ 8, 0, 56, 0]);
          expect(bytes.sublist(10, 10 + dots ~/ 8), everyElement(255));
        } else {
          expect(bytes.sublist(2, 5), [0x1d, 0x28, 0x4c]);
          expect(bytes[5] + 256 * bytes[6], dots ~/ 8 * 56 + 10);
          expect(bytes.sublist(7, 17),
              [48, 112, 48, 1, 1, 49, dots & 255, dots >> 8, 56, 0]);
          expect(bytes.sublist(bytes.length - 11, bytes.length - 4),
              [0x1d, 0x28, 0x4c, 2, 0, 48, 50]);
        }
      }
    }
  });

  test('bitmap encoder keeps bit order, transparent pixels and band boundaries',
      () {
    final bitmap = img.Image(width: 8, height: 97, numChannels: 4);
    bitmap.setPixelRgba(1, 0, 0, 0, 0, 255);
    bitmap.setPixelRgba(0, 96, 0, 0, 0, 255);
    final bytes = encodeThermalRaster(bitmap, RasterCommand.gsV0);
    expect(bytes.take(9), [29, 118, 48, 0, 1, 0, 96, 0, 0x40]);
    expect(bytes.sublist(9, 104), everyElement(0));
    expect(bytes.skip(104), [29, 118, 48, 0, 1, 0, 1, 0, 0x80]);
  });

  test('footer falls back to the default or legacy note and can be disabled',
      () {
    expect(resolveThermalFooter(null, '   '), DefaultValues.thermalFooter);
    expect(resolveThermalFooter(null, ' Existing note '), 'Existing note');
    expect(resolveThermalFooter(' My footer ', null), 'My footer');
    expect(resolveThermalFooter('   ', 'Existing note'), isEmpty);
  });

  test('Bluetooth diagnostics retain counters and safe error codes', () async {
    final transport = _Printer();
    final jobs = BluetoothPrintJobs(transport);
    transport.failure = PlatformException(
        code: 'write_failed',
        message: 'Private invoice payload',
        details: ['Socket accepted 32/64 bytes in 1 completed write']);
    await expectLater(jobs.print(() async => _preferred, (_) async => [1]),
        throwsA(isA<PlatformException>()));
    expect(jobs.diagnostics, contains('Socket accepted 32/64 bytes'));
    expect(jobs.diagnostics, contains('write_failed'));
    expect(jobs.diagnostics, isNot(contains('Private invoice payload')));
    expect(jobs.diagnostics, isNot(contains(_ezo.address)));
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
      invoiceNumber: 'BATCH-1234567890123456789012345678901234567890',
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
      company: CompanyInfo(
          name: ' Your Company Name ',
          address: '  ',
          phone: '9876543210',
          email: 'info@yourcompany.com',
          website: 'www.yourcompany.com',
          gstin: ' ',
          panNumber: ' PAN123 '),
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
    expect(raw, contains('Item'));
    expect(raw, contains('Date: 22/12/2026'));
    expect(raw, contains('BATCH-'));
    expect(raw, contains('PAN123'));
    expect(raw, isNot(contains('Your Company')));
    expect(raw, isNot(contains('9876543210')));
    expect(raw, isNot(contains('yourcompany.com')));
    expect(raw, contains('Thank you'));
    expect(raw, isNot(contains('Generated by Invoiso')));
    expect(raw, isNot(contains('\x1dV')));
    expect(raw, isNot(contains('\x1be')));
    expect(invoice.total, before);
  });

  test('thermal PDF uses the roll width and grows with its contents', () async {
    final day = DateTime(2026, 12, 22);
    final product = Product(
        id: 'p',
        name:
            'Extra long product name with GST and a very long identifier Product1234567890123456789012345678901234567890',
        description:
            'Additional item details that require more than one line on a thermal receipt.',
        price: 12345678.50,
        stock: 4,
        hsncode: '1101',
        tax_rate: 18);
    Future<PdfPageFormat> format(PageSize paper, int count,
        {String? footer}) async {
      final invoice = Invoice(
        id: '1',
        invoiceNumber:
            'BATCH-123456789012345678901234567890123456789012345678901234567890',
        date: day,
        type: 'Invoice',
        customer: Customer(
            id: 'c',
            name: 'Customer with a long name',
            email: '',
            phone: '',
            address: '',
            gstin: ''),
        items: List.generate(
            count,
            (_) => InvoiceItem(
                product: product, quantity: 234567.5, discount: 10)),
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
      final pdf = pw.Document(compress: false);
      final company = CompanyInfo(
          name: 'Your Company Name',
          address: '   ',
          phone: '',
          email: ' sales@print.example ',
          website: 'www.yourcompany.com',
          gstin: '');
      pdf.addPage(buildThermalTemplate(invoice, company, 'Rs.', 'INV-',
          pageFormat: PDFService.pageSizeToFormat(paper),
          pageSize: paper,
          thankYouNote: footer ?? DefaultValues.thermalFooter,
          showFooterBranding: true,
          showDescription: true,
          showCgstSgst: true));
      final words = RegExp(r'\[\(([^()]*)\)\]TJ')
          .allMatches(latin1.decode(await pdf.save()))
          .map((match) => match.group(1))
          .join(' ');
      expect(words, isNot(contains('Generated by Invoiso')));
      expect(words, isNot(contains('Your Company')));
      expect(words, contains('sales@print.example'));
      if (footer == '') {
        expect(words, isNot(contains('Come again.')));
      } else {
        expect(words, contains(footer ?? DefaultValues.thermalFooter));
      }
      expect(invoice.total, totalBefore);
      return pdf.document.pdfPageList.pages.single.pageFormat;
    }

    final short = await format(PageSize.thermal58, 1);
    final long = await format(PageSize.thermal58, 12);
    final wide = await format(PageSize.thermal80, 3, footer: "Visit us again!");
    await format(PageSize.thermal80, 1, footer: "");
    expect(short.width, closeTo(58 * PdfPageFormat.mm, 0.1));
    expect(wide.width, closeTo(80 * PdfPageFormat.mm, 0.1));
    expect(long.height.isFinite, isTrue);
    expect(long.height, greaterThan(short.height));
  });

  testWidgets(
      'preferred selection, change, test failure and forget are visible',
      (tester) async {
    String? copiedLog;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedLog = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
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
    await tester.ensureVisible(find.text('Advanced printer settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced printer settings'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Check connection'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check connection'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Turn on Bluetooth and try again.'));
    await tester.pumpAndSettle();
    expect(find.text('Turn on Bluetooth and try again.'), findsOneWidget);
    expect(find.text('Basic text test'), findsOneWidget);
    expect(find.text('Raster image test'), findsOneWidget);
    expect(find.text('Standard receipt test'), findsOneWidget);
    await tester.ensureVisible(find.text('View or copy diagnostics'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View or copy diagnostics'));
    await tester.pumpAndSettle();
    expect(find.text('Bluetooth diagnostics'), findsOneWidget);
    expect(find.text('Copy diagnostics'), findsOneWidget);
    await tester.tap(find.text('Copy diagnostics'));
    await tester.pumpAndSettle();
    expect(copiedLog, contains('bluetooth_off'));
    expect(copiedLog, isNot(contains(_ezo.address)));
    await tester.scrollUntilVisible(find.text('Forget preferred printer'), -120,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forget preferred printer'));
    await tester.pumpAndSettle();
    expect(
        (await AndroidPrinterPreferences.load(repo)).preferredPrinter, isNull);
    expect(tester.takeException(), isNull);
  });
}
