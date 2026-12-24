import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/models/company_info.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_item.dart';
import 'package:invoiso/models/invoice_payment.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';
import 'package:invoiso/services/payment_qr.dart';
import 'package:invoiso/services/pdf/pdf_service.dart';
import 'package:invoiso/services/pdf/pdf_settings.dart';
import 'package:invoiso/services/pdf/template_data_adapter.dart';
import 'package:invoiso/services/thermal_printer_service_v1.dart';
import 'package:invoiso/services/thermal_raster.dart';
import 'package:pdf/widgets.dart' as pw;

const _accounts = [
  UpiEntry(label: 'First', id: 'first@bank'),
  UpiEntry(label: 'Default', id: 'default@bank', isDefault: true),
];

final _uploaded = paymentQrPng('upi://pay?pa=permanent@bank');
final _other = paymentQrPng('upi://pay?pa=other@bank');

PdfGenerationSettings _settings({
  PageSize paper = PageSize.a4,
  InvoiceTemplate? template,
  List<UpiEntry> accounts = _accounts,
  bool show = true,
  bool uploaded = false,
  List<PaymentQrEntry>? entries,
  Map<String, dynamic>? blockLayout,
  String? companyName,
}) =>
    PdfGenerationSettings(
      company: CompanyInfo(
          name: companyName ?? 'A & B + Café',
          address: '',
          phone: '',
          email: '',
          website: '',
          gstin: ''),
      template: template ??
          (paper == PageSize.a4
              ? InvoiceTemplate.classic
              : InvoiceTemplate.thermal),
      invoicePrefix: 'INV-',
      showGst: false,
      showQuantity: true,
      showDiscount: false,
      showTypeTag: false,
      businessType: BusinessType.both,
      upiEntries: accounts,
      showQrStr: show.toString(),
      showBankDetails: false,
      bankAccounts: const [],
      logoPosition: LogoPosition.left,
      logoSizePx: 0,
      logoBytes: null,
      thankYouNote: '',
      datePattern: 'dd/MM/yyyy',
      showFooterBranding: false,
      themeColor: null,
      showPreviousBalance: false,
      pageFormat: PDFService.pageSizeToFormat(paper),
      pageSize: paper,
      showTotalQuantity: false,
      pdfTheme: pw.ThemeData.base(),
      showCgstSgst: false,
      paymentQrFromImage: uploaded,
      paymentQrEntries: entries ??
          [
            PaymentQrEntry(
                id: 'other', label: '', imageBase64: base64Encode(_other)),
            PaymentQrEntry(
                id: 'default',
                label: 'Bank QR',
                imageBase64: base64Encode(_uploaded),
                isDefault: true),
          ],
      blockLayout: blockLayout,
    );

Invoice _invoice(
    {String? account,
    String? qr,
    String? status,
    bool draft = false,
    double paid = 0,
    String currency = 'INR',
    String number = '42 / A&Z'}) {
  final day = DateTime(2026, 12, 24);
  return Invoice(
    id: 'sample-42',
    invoiceNumber: number,
    date: day,
    type: 'Invoice',
    upiId: account,
    paymentQrId: qr,
    status: status,
    isDraft: draft,
    currencyCode: currency,
    currencySymbol: 'Rs.',
    customer: Customer(
        id: 'customer',
        name: 'Sample Buyer',
        email: '',
        phone: '',
        address: '',
        gstin: ''),
    items: [
      InvoiceItem(
          product: Product(
              id: 'item',
              name: 'Widget',
              description: '',
              price: 100,
              stock: 2,
              hsncode: '',
              tax_rate: 0),
          quantity: 1),
    ],
    payments: [
      if (paid > 0)
        InvoicePayment(
            id: 'payment',
            invoiceId: 'sample-42',
            invoiceNumber: number,
            receiptNumber: '1',
            amountPaid: paid,
            taxAmountPaid: 0,
            previouslyPaid: 0,
            balanceAfter: 100 - paid,
            datePaid: day),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'UPI requests use the selected or default account and outstanding amount',
      () {
    final invoice = _invoice(paid: 37.25);
    final settings = _settings();
    final paymentQr = resolvePaymentQr(invoice, settings)!;
    final uri = Uri.parse(paymentQr.upiPayload!);
    expect(uri.scheme, 'upi');
    expect(uri.host, 'pay');
    expect(uri.queryParameters, {
      'pa': 'default@bank',
      'pn': 'A & B + Café',
      'am': '62.75',
      'cu': 'INR',
      'tr': 'sample-42',
      'tn': 'Invoice INV-42 / A&Z',
    });
    expect(invoice.amountPaid, 37.25);
    expect(paymentQr.amountText, 'INR 62.75');
    final data = buildTemplateData(invoice, settings,
        showUpiQr: true, upiId: paymentQr.upiId, paymentQr: paymentQr);
    expect(data['payment']['upiPayload'], paymentQr.upiPayload);
    expect(resolvePaymentQr(_invoice(account: 'first@bank'), settings)!.upiId,
        'first@bank');
    expect(
        resolvePaymentQr(_invoice(), _settings(accounts: [_accounts.first]))!
            .amount,
        100);
  });

  test('ineligible documents, invalid IDs and disabled requests omit the QR',
      () {
    for (final invoice in [
      _invoice(paid: 100),
      _invoice(status: 'cancelled'),
      _invoice(status: 'declined'),
      _invoice(draft: true),
    ]) {
      expect(resolvePaymentQr(invoice, _settings()), isNull);
      expect(resolvePaymentQr(invoice, _settings(uploaded: true)), isNull);
    }
    expect(resolvePaymentQr(_invoice(currency: 'USD'), _settings()), isNull);
    expect(
        resolvePaymentQr(_invoice(currency: 'USD'), _settings(uploaded: true)),
        isNotNull);
    expect(resolvePaymentQr(_invoice(account: 'bad&am=1@bank'), _settings()),
        isNull);
    expect(resolvePaymentQr(_invoice(), _settings(accounts: [])), isNull);
    expect(resolvePaymentQr(_invoice(), _settings(show: false)), isNull);
    expect(resolvePaymentQr(_invoice(), _settings(show: false, uploaded: true)),
        isNull);
    expect(isValidUpiId(' alice.s-1@okbank '), isTrue);
    expect(isValidUpiId('alice@@bank'), isFalse);
  });

  test(
      'uploaded payment QR selection retains original bytes and handles invalid images',
      () {
    final settings = _settings(uploaded: true);
    expect(resolvePaymentQr(_invoice(), settings)!.pdfImageBytes, _uploaded);
    final selected =
        resolvePaymentQr(_invoice(qr: 'other', paid: 20), settings)!;
    expect(selected.pdfImageBytes, _other);
    expect(selected.upiPayload, isNull);
    expect(selected.amount, 80);
    for (final bytes in [
      '',
      'invalid%',
      base64Encode([1, 2, 3])
    ]) {
      expect(
          resolvePaymentQr(
              _invoice(),
              _settings(uploaded: true, entries: [
                PaymentQrEntry(id: 'bad', label: '', imageBase64: bytes),
              ])),
          isNull);
    }
  });

  test('thermal QR modules survive monochrome conversion and ESC/POS packing',
      () {
    final qr = resolvePaymentQr(_invoice(number: List.filled(120, 'R').join()),
        _settings(companyName: List.filled(120, 'S').join()))!;
    final matrix = paymentQrMatrix(qr.upiPayload!);
    for (final width in [256, 384, 576]) {
      final bitmap = qr.thermalBitmap(width)!;
      final scale = bitmap.height ~/ (matrix.moduleCount + 8);
      final xOffset = (width - bitmap.height) ~/ 2;
      final packed = encodeThermalRaster(bitmap, RasterCommand.gsV0);
      final stride = width ~/ 8;
      // Expanding the packed bands must reproduce every QR and quiet-zone bit.
      var offset = 0;
      for (var top = 0; top < bitmap.height; top += 96) {
        final rows = packed[offset + 6];
        expect(packed.sublist(offset, offset + 8),
            [29, 118, 48, 0, stride, 0, rows, 0]);
        offset += 8;
        for (var y = top; y < top + rows; y++) {
          for (var x = 0; x < width; x++) {
            final mx = (x - xOffset) ~/ scale - 4;
            final my = y ~/ scale - 4;
            final expected = mx >= 0 &&
                mx < matrix.moduleCount &&
                my >= 0 &&
                my < matrix.moduleCount &&
                matrix.isDark(my, mx);
            final actual = packed[offset + x ~/ 8] & (0x80 >> (x % 8)) != 0;
            if (actual != expected) {
              fail('QR pixel differs at width=$width ($x,$y)');
            }
          }
          offset += stride;
        }
      }
      expect(offset, packed.length);
    }
  });

  for (final uploaded in [false, true]) {
    for (final paper in [PageSize.a4, PageSize.thermal58, PageSize.thermal80]) {
      test('${uploaded ? 'uploaded' : 'generated'} QR renders on ${paper.name}',
          () async {
        final invoice = _invoice(paid: 25);
        final settings = _settings(paper: paper, uploaded: uploaded);
        final pdf =
            await PDFService.generateInvoicePDFWithSettings(invoice, settings)
                .save();
        expect(latin1.decode(pdf), contains('/Subtype/Image'));
        final hidden = await PDFService.generateInvoicePDFWithSettings(invoice,
                _settings(paper: paper, uploaded: uploaded, show: false))
            .save();
        expect(latin1.decode(hidden), isNot(contains('/Subtype/Image')));
        if (paper != PageSize.a4) {
          for (final (dots, command) in [
            (384, RasterCommand.gsV0),
            (512, RasterCommand.gsGraphics)
          ]) {
            final bytes = await ThermalPrinterService.encodeReceipt(
                invoice, settings,
                manualTear: true, printableDots: dots, rasterCommand: command);
            final raw = latin1.decode(bytes);
            final start = raw.indexOf('Scan to Pay');
            expect(start, greaterThanOrEqualTo(0));
            final raster = raw.indexOf(
                command == RasterCommand.gsV0 ? '\x1dv0' : '\x1d(L', start);
            expect(raster, greaterThan(start));
            final amount = raw.indexOf('INR 75.00', raster);
            expect(amount, greaterThan(raster));
            expect(raw.indexOf('Thank you! Come again.', amount),
                greaterThan(amount));
          }
        }
      });
    }
  }

  test('generated QR appears in every supported standard built-in size',
      () async {
    for (final template in InvoiceTemplate.values) {
      for (final paper in [PageSize.a4, PageSize.a5, PageSize.a6]) {
        if (!template.supportsPageSize(paper)) continue;
        final pdf = await PDFService.generateInvoicePDFWithSettings(
                _invoice(), _settings(paper: paper, template: template))
            .save();
        expect(latin1.decode(pdf), contains('/Subtype/Image'),
            reason: '${template.name} ${paper.name}');
      }
    }
  });

  test('custom QR blocks accept generated and uploaded sources', () async {
    for (final uploaded in [false, true]) {
      final settings = _settings(uploaded: uploaded, blockLayout: {
        'engine': 2,
        'layout': [
          {'type': 'qr', 'source': 'auto', 'title': '{{payment.qrTitle}}'},
        ],
      });
      final bytes =
          await PDFService.generateInvoicePDFWithSettings(_invoice(), settings)
              .save();
      // The template engine paints generated QR geometry and embeds uploads.
      expect(bytes.length, greaterThan(uploaded ? 1000 : 1900));
    }
  });
}
