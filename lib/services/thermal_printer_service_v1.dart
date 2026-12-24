import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:invoiso/services/backend_services.dart';
import 'package:invoiso/services/bluetooth_thermal_printer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_esc_pos_utils/flutter_esc_pos_utils.dart';
import 'package:intl/intl.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/company_info.dart';
import 'package:invoiso/models/invoice_item.dart';
import 'package:invoiso/services/pdf/pdf_service.dart';
import 'package:invoiso/services/pdf/pdf_template_thermal.dart';
import 'package:invoiso/services/thermal_raster.dart';
import 'package:invoiso/services/payment_qr.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:invoiso/services/pdf/pdf_settings.dart';
import 'package:invoiso/services/pdf/pdf_widgets.dart'
    show
        invoiceTaxLabel,
        customerExtraLines,
        gstSupplyLines,
        shipToLines,
        showShipTo,
        returnInfoLines,
        roundNetTotal,
        formatPdfDateTime;
import 'package:invoiso/utils/amount_in_words.dart';
import 'package:invoiso/utils/formatters.dart';
import 'package:thermal_printer/thermal_printer.dart';

/// Builds native ESC/POS receipts for Android Bluetooth and desktop printers.
class ThermalPrinterService {
  static final bluetooth = BluetoothPrintJobs(
    const AndroidBluetoothPrinterTransport(),
  );

  static Future<void> sendBluetooth(
    Invoice invoice,
    AndroidPrinterPreferences preferences,
  ) =>
      bluetooth.print(() async => preferences, (options) async {
        try {
          if (options.mode == BluetoothPrintMode.text) {
            return await buildReceiptBytes(invoice,
                paper: options.paper,
                manualTear: true,
                rasterCommand: options.rasterCommand,
                printableDots: options.printableDots);
          }
          final date = await BackendServices.settings.getDateFormat();
          final pdf = await PDFService.generateInvoicePDF(invoice,
              datePattern: date.key, paper: options.paper);
          final document = await pdf.save();
          final width = pdf.document.pdfPageList.pages.first.pageFormat.width;
          return await rasterizeThermalPdf(document,
              printableWidthPoints: width -
                  2 *
                      (thermalHorizontalMargin(options.paper) -
                          PdfPageFormat.mm),
              printableDots: options.printableDots,
              command: options.rasterCommand);
        } catch (_) {
          throw PlatformException(code: 'receipt_preparation_failed');
        }
      });

  static void _notice(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  static List<int> buildBasicTextTest() => [
        ...escPosInitialize,
        ...ascii.encode('Invoiso text test\nBluetooth ESC/POS\n'),
        ...escPosFeed,
      ];

  static Future<List<int>> buildTestReceipt(PageSize paper,
      {int? printableDots}) async {
    final is58 = paper == PageSize.thermal58;
    final dots = printableDots ?? (is58 ? 384 : 576);
    final generator = Generator(
        is58 ? PaperSize.mm58 : PaperSize.mm80, await CapabilityProfile.load());
    return _stripKanjiCancel([
      ...generator.reset(),
      ...generator.text('Invoiso printer test',
          styles: const PosStyles(bold: true)),
      ...generator.text('${is58 ? 58 : 80} mm / $dots dots'),
      ...generator.text('-' * (dots ~/ 12), maxCharsPerLine: dots ~/ 12),
      ...generator.text('Check that the full line prints.'),
      ...generator.feed(3),
    ]);
  }

  static Future<void> printInvoice(
      BuildContext context, Invoice invoice) async {
    final discovered = await UsbPrinterConnector.discoverPrinters();
    if (!context.mounted) return;

    await showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('Print Receipt'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('USB Printers',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              if (discovered.isEmpty)
                const Text('No USB printers found.')
              else
                ...discovered.map((p) => ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(p.name),
                      onTap: () async {
                        Navigator.pop(dialogContext);
                        final input = UsbPrinterInput(
                          name: p.detail.name,
                          vendorId: p.detail.vendorId,
                          productId: p.detail.productId,
                        );
                        try {
                          await _printToDevice(
                              type: PrinterType.usb,
                              model: input,
                              invoice: invoice);
                        } catch (error) {
                          if (context.mounted) {
                            _notice(context, printerErrorMessage(error));
                          }
                        }
                      },
                    )),
              if (kDebugMode) ...[
                const Divider(height: 24),
                const Text('Test via network (e.g. local ESC/POS listener)',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                _NetworkPrintRow(invoice: invoice),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  static Future<void> _printToDevice({
    required PrinterType type,
    required BasePrinterInput model,
    required Invoice invoice,
  }) async {
    final manager = PrinterManager.instance;
    final bytes = await buildReceiptBytes(invoice);
    if (!await manager.connect(type: type, model: model)) {
      throw StateError('Could not connect to the printer.');
    }
    try {
      if (!await manager.send(type: type, bytes: bytes)) {
        throw StateError(
            'Sending failed. Check the receipt before printing again.');
      }
    } finally {
      await manager.disconnect(type: type);
    }
  }

  /// Uses the PDF settings for receipt fields and lays out text in fixed
  /// columns. Raster mode uses the PDF itself to preserve fonts and glyphs.
  static Future<List<int>> buildReceiptBytes(Invoice invoice,
      {PageSize? paper,
      bool manualTear = false,
      RasterCommand? rasterCommand,
      int? printableDots}) async {
    final dateFmt = await BackendServices.settings.getDateFormat();
    await AmountFormat.load(); // Number format setting
    final settings = await PDFService.fetchPdfSettings(
        datePattern: dateFmt.key, paper: paper);
    await PDFService.attachReturnInfo(invoice);
    final previousBalanceDue = settings.showPreviousBalance
        ? await BackendServices.invoices
            .getPreviousBalanceDueForInvoice(invoice)
        : 0.0;
    final margin = await BackendServices.settings
        .getSetting(SettingKey.thermalWidthMargin);
    return encodeReceipt(
      invoice,
      settings,
      paper: paper,
      manualTear: manualTear,
      rasterCommand: rasterCommand,
      printableDots: printableDots,
      margin: int.tryParse(margin ?? '') ?? 1,
      previousBalanceDue: previousBalanceDue,
    );
  }

  /// Encodes a receipt using the same document options as the PDF renderer.
  static Future<List<int>> encodeReceipt(
    Invoice invoice,
    PdfGenerationSettings settings, {
    PageSize? paper,
    bool manualTear = false,
    int margin = 1,
    RasterCommand? rasterCommand,
    int? printableDots,
    double previousBalanceDue = 0,
  }) async {
    final effectivePreviousBalance =
        settings.showPreviousBalance ? previousBalanceDue : 0.0;
    final is58 = (paper ?? settings.pageSize) == PageSize.thermal58;
    final itemLayout = settings.thermalItemLayout;
    final availableColumns =
        (printableDots == null ? (is58 ? 32 : 48) : printableDots ~/ 12) -
            (manualTear ? margin.clamp(0, 10) : margin.clamp(-10, 10));
    final width = max(1, availableColumns);
    final profile = await CapabilityProfile.load();
    final generator = Generator(is58 ? PaperSize.mm58 : PaperSize.mm80, profile,
        spaceBetweenRows: 1);
    final currency =
        manualTear && invoice.currencySymbol.runes.any((rune) => rune > 126)
            ? invoice.currencyCode
            : invoice.currencySymbol;
    final company = companyForPrinting(settings.company);

    final showItemTax =
        invoice.taxMode == TaxMode.perItem && settings.showTaxColumn;
    final qtyLabel = invoice.quantityLabel?.isNotEmpty == true
        ? invoice.quantityLabel!
        : 'Qty';
    final labels = settings.columnLabels;
    final priceHeader = labels['price'] ?? 'Rate';
    final itemLabel = thermalItemLabel(labels);
    final totalHeader = labels['total'] ?? 'Total';
    final bytes = <int>[if (manualTear) ...generator.reset()];

    // ESC/POS only has fixed glyph sizes, so map the company-name size
    // setting onto them; 'medium' keeps the previous double-height default.
    final nameSize =
        thermalCompanyNameSizeFromKey(settings.thermalCompanyNameSize);
    final headHeight = nameSize == ThermalCompanyNameSize.medium ||
            nameSize == ThermalCompanyNameSize.large
        ? PosTextSize.size2
        : PosTextSize.size1;
    final headWidth = nameSize == ThermalCompanyNameSize.large
        ? PosTextSize.size2
        : PosTextSize.size1;
    final headFont = nameSize == ThermalCompanyNameSize.xsmall
        ? PosFontType.fontB
        : PosFontType.fontA;

    void line(String text,
        {PosAlign align = PosAlign.left,
        bool bold = false,
        bool isHead = false}) {
      final styles = PosStyles(
        align: align,
        bold: bold,
        height: isHead ? headHeight : PosTextSize.size1,
        width: isHead ? headWidth : PosTextSize.size1,
        fontType: isHead ? headFont : PosFontType.fontA,
      );
      final limit = width ~/ (isHead && headWidth == PosTextSize.size2 ? 2 : 1);
      final printable = text
          .replaceAll('’', "'")
          .replaceAll(RegExp('[–—−]'), '-')
          .replaceAll(RegExp(r'[\x00-\x09\x0b-\x1f\x7f]'), ' ');
      final safe = String.fromCharCodes(printable.runes
          .map((rune) => rune <= (manualTear ? 126 : 255) ? rune : 63));
      if (manualTear) {
        for (final row in _wrapReceiptText(safe, limit)) {
          bytes.addAll(
              generator.text(row, styles: styles, maxCharsPerLine: limit));
        }
      } else {
        bytes.addAll(generator.text(safe, styles: styles));
      }
    }

    void twoCol(String left, String right, {bool bold = false}) {
      final pad = width - left.length - right.length;
      if (manualTear && pad < 1 && left.isNotEmpty && right.isNotEmpty) {
        line(left, bold: bold);
        line(right, align: PosAlign.right, bold: bold);
      } else {
        line(pad > 0 ? '$left${' ' * pad}$right' : '$left $right', bold: bold);
      }
    }

    void hr() {
      if (manualTear) {
        line('-' * width);
      } else {
        bytes.addAll(generator.hr());
      }
    }

    String padRight(String s, int w) =>
        s.length >= w ? s.substring(0, w) : s + ' ' * (w - s.length);
    String padLeft(String s, int w) =>
        s.length >= w ? s.substring(s.length - w) : ' ' * (w - s.length) + s;
    String padCenter(String s, int w) {
      if (s.length >= w) return s.substring(0, w);
      final totalPad = w - s.length;
      final left = totalPad ~/ 2;
      return ' ' * left + s + ' ' * (totalPad - left);
    }

    // ── Business header ──
    if (settings.showCompanyName && (company?.name ?? '').isNotEmpty) {
      line(company!.name, align: PosAlign.center, bold: true, isHead: true);
    }
    if (settings.showAddress && (company?.address ?? '').isNotEmpty) {
      line(company!.address, align: PosAlign.center);
    }
    // Items share a centred line joined by ' | '; whole items wrap onto the
    // next line when they don't fit the paper width.
    void packedLine(List<String> items) {
      var cur = '';
      for (final item in items) {
        if (cur.isNotEmpty && cur.length + 3 + item.length > width) {
          line(cur, align: PosAlign.center);
          cur = '';
        }
        cur = cur.isEmpty ? item : '$cur | $item';
      }
      if (cur.isNotEmpty) line(cur, align: PosAlign.center);
    }

    packedLine([
      if (settings.showPhone && (company?.phone ?? '').isNotEmpty)
        'Ph: ${company!.phone}',
      if (settings.showEmail && (company?.email ?? '').isNotEmpty)
        company!.email,
      if (settings.showWebsite && (company?.website ?? '').isNotEmpty)
        company!.website,
    ]);
    packedLine([
      if (settings.showTaxId && (company?.gstin ?? '').isNotEmpty)
        '${taxLabel(company?.country)}: ${company!.gstin}',
      if (settings.showPan && (company?.panNumber ?? '').isNotEmpty)
        '${panLabel(company?.country)}: ${company!.panNumber}',
      if (settings.showFssai &&
          (company?.fssaiCode ?? '').isNotEmpty &&
          isIndiaCountry(company?.country))
        'FSSAI: ${company!.fssaiCode}',
    ]);
    hr();
    line((invoice.invoiceTitle ?? invoice.type).toUpperCase(),
        align: PosAlign.center, bold: true);
    if (invoice.status == 'declined') {
      line('*** DECLINED ***', align: PosAlign.center, bold: true);
    }
    hr();

    // ── Invoice meta ──
    final dateFormatter = DateFormat(settings.datePattern, 'en_US');
    final dateStr = formatPdfDateTime(invoice.date, settings.datePattern,
        showTime: settings.showTimeInPdf, timeFormat: settings.pdfTimeFormat);
    final numberText = invoice.pdfNumberText(settings.prefixFor(invoice.type),
        showLeadingZeros: settings.showLeadingZeros);
    if (numberText != null) {
      line('${invoice.thermalNumberLabel}: $numberText');
    }
    line('Date: $dateStr');
    if (invoice.dueDate != null) {
      twoCol('Due:', dateFormatter.format(invoice.dueDate!));
    }
    hr();

    // ── Customer ──
    line('Name: ${invoice.customer.name}', bold: true);
    if (settings.showCustomerBusinessName &&
        invoice.customer.businessName.isNotEmpty) {
      line(invoice.customer.businessName);
    }
    if (settings.showCustomerAddress && invoice.customer.address.isNotEmpty) {
      line(invoice.customer.address);
    }
    if (settings.showCustomerPhone && invoice.customer.phone.isNotEmpty) {
      line('Ph: ${invoice.customer.phone}');
    }
    if (settings.showCustomerEmail && invoice.customer.email.isNotEmpty) {
      line(invoice.customer.email);
    }
    if (settings.showTaxId &&
        settings.showCustomerGstin &&
        invoice.customer.gstin.isNotEmpty) {
      line('${taxLabel(company?.country)}: ${invoice.customer.gstin}');
    }
    for (final (label, value)
        in gstSupplyLines(invoice, showGst: settings.showGst)) {
      line('$label: $value');
    }
    // ASCII separator: '·' isn't in every ESC/POS code page.
    for (final l in customerExtraLines(invoice.customer,
        settings.customerFields, invoice.date, settings.datePattern,
        separator: ' | ')) {
      line(l);
    }
    if (showShipTo(invoice.customer, settings.customerFields)) {
      line('Ship To:', bold: true);
      for (final l in shipToLines(invoice.customer, phonePrefix: 'Ph: ')) {
        line(l);
      }
    }
    hr();

    // ── Items ──
    // Table layout: compact column widths, tight enough to still fit on
    // 58mm (31 chars) while leaving extra room for the name on 80mm.
    final serialLabel = labels['slNo'] ?? '#';
    final slW = settings.showSlNo
        ? max(serialLabel.length, invoice.items.length.toString().length)
        : 0;
    String quantity(InvoiceItem item) =>
        item.quantity == item.quantity.roundToDouble()
            ? item.quantity.toInt().toString()
            : item.quantity.toStringAsFixed(2);
    final qtyW = settings.showQuantity
        ? invoice.items.fold(max(4, qtyLabel.length),
            (width, item) => max(width, quantity(item).length))
        : 0;
    final rates = [
      for (final i in invoice.items) AmountFormat.money(i.effectivePrice)
    ];
    final totals = [for (final i in invoice.items) AmountFormat.money(i.total)];
    // Widen rate/total to the longest amount: padLeft cuts from the left, so a
    // narrow column would silently drop leading digits (1,250.00 → ,250.00).
    int widest(List<String> l, int min) =>
        l.fold(min, (m, s) => s.length > m ? s.length : m);
    // Header labels too: padLeft would cut a long label from the left.
    final rateW = widest(rates, max(6, priceHeader.length)),
        totalW = widest(totals, max(7, totalHeader.length));
    // GST keeps its statutory heading; otherwise the custom Tax label.
    final taxRateHeader = settings.showGst ? 'GST%' : (labels['tax'] ?? 'Tax%');
    // Widen to the longest rate too (8.25% would print as .25%).
    final taxRates = [
      for (final i in invoice.items)
        '${AppFormatters.formatTaxRate(i.product.tax_rate)}%'
    ];
    final gstW = widest(taxRates, max(4, taxRateHeader.length));
    // One space between each printed column (name, rate, total always print).
    final gaps = 2 +
        (settings.showSlNo ? 1 : 0) +
        (settings.showQuantity ? 1 : 0) +
        (showItemTax ? 1 : 0);
    final nameRoom =
        width - slW - qtyW - rateW - (showItemTax ? gstW : 0) - totalW - gaps;
    final nameW = nameRoom.clamp(1, 999);
    // Long amounts can leave no room for the name (or overflow the paper) —
    // print this receipt in the detailed layout instead (name on its own line).
    final useTable = itemLayout != 'detailed' &&
        nameRoom >= max(itemLabel.length, is58 ? 8 : 12);

    String singleLineRow(String sl, String name, String qty, String rate,
        String? gst, String total) {
      final parts = <String>[
        if (settings.showSlNo) padRight(sl, slW),
        padRight(name, nameW),
        if (settings.showQuantity) padCenter(qty, qtyW),
        padLeft(rate, rateW),
      ];
      if (gst != null) parts.add(padLeft(gst, gstW));
      parts.add(padLeft(total, totalW));
      return parts.join(' ').trimRight();
    }

    if (useTable) {
      line(
          singleLineRow(serialLabel, itemLabel, qtyLabel, priceHeader,
              showItemTax ? taxRateHeader : null, totalHeader),
          bold: true);
    } else {
      twoCol(
          settings.showSlNo ? '${labels['slNo'] ?? '#'} $itemLabel' : itemLabel,
          totalHeader,
          bold: true);
    }
    hr();
    var totalQuantity = 0.0;
    for (var i = 0; i < invoice.items.length; i++) {
      final item = invoice.items[i];
      totalQuantity += item.quantity;
      final qtyNum = quantity(item);
      final name = item.product.displayName(settings.showAliasName);
      final qtyUnit = item.effectiveUnit.trim().isEmpty
          ? qtyNum
          : '$qtyNum ${item.effectiveUnit}';
      // Table qty column is only qtyW chars — drop the unit rather than truncate it.
      final qty = !useTable || qtyUnit.length <= qtyW ? qtyUnit : qtyNum;
      final rate = rates[i];
      final total = totals[i];

      if (useTable) {
        var first = true;
        for (final nameLine in _wrapReceiptText(name, nameW)) {
          line(singleLineRow(
              first ? '${i + 1}' : '',
              nameLine,
              first ? qty : '',
              first ? rate : '',
              showItemTax ? (first ? taxRates[i] : '') : null,
              first ? total : ''));
          first = false;
        }
      } else {
        line(settings.showSlNo ? '${i + 1} $name' : name, bold: true);
        if (settings.showQuantity) line('  $qtyLabel:$qty');
        twoCol('  $priceHeader:', rate);
        if (showItemTax) twoCol('  $taxRateHeader:', taxRates[i]);
        twoCol('  $totalHeader:', total, bold: true);
      }
      if (settings.showHsnColumn && item.product.hsncode.trim().isNotEmpty) {
        line(
            '  ${labels['hsn'] ?? (isIndiaCountry(company?.country) ? 'HSN' : 'HS Code')}: ${item.product.hsncode}');
      }
      if (settings.showDescription && item.printedDescription.isNotEmpty) {
        line('  ${item.printedDescription}');
      }
      if (settings.showDiscount && item.totalDiscount > 0) {
        line(
            '  ${labels['discount'] ?? 'Disc'}: -${AmountFormat.money(item.totalDiscount)}'
            '${item.discountIsPercent ? ' (${item.discount == item.discount.roundToDouble() ? item.discount.toInt() : item.discount}%)' : ''}');
      }
    }
    hr();
    // Total qty sits under the Qty column (table) / the "Qty:" text (detailed).
    if (settings.showTotalQuantity && settings.showQuantity) {
      final totalQtyStr = totalQuantity == totalQuantity.roundToDouble()
          ? totalQuantity.toInt().toString()
          : totalQuantity.toStringAsFixed(2);
      if (useTable) {
        // Label spans the Sl + Description columns; columns right of Qty are
        // empty, so a total wider than qtyW can overflow instead of truncating.
        final labelW = slW + (settings.showSlNo ? 1 : 0) + nameW;
        final totalLabel = 'Total $qtyLabel';
        line(
            '${padRight(labelW >= totalLabel.length ? totalLabel : 'Total', labelW)} '
            '${totalQtyStr.length >= qtyW ? totalQtyStr : padCenter(totalQtyStr, qtyW)}',
            bold: true);
      } else {
        line('  Total $qtyLabel:$totalQtyStr', bold: true);
      }
      hr();
    }

    // ── Totals ──
    twoCol(
        'Subtotal:', '$currency ${AmountFormat.money(invoice.grossSubtotal)}');
    if (invoice.totalDiscount > 0) {
      twoCol('Discount:',
          '-$currency ${AmountFormat.money(invoice.taxableDiscount)}');
    }
    void chargeRow(String label, double amount) => twoCol(
        label.isEmpty ? 'Extra Cost' : label,
        amount < 0
            ? '-$currency ${AmountFormat.money(-amount)}'
            : '$currency ${AmountFormat.money(amount)}');
    // Taxed charges are part of the taxable value → before the tax row.
    for (final c in invoice.additionalCosts) {
      final v = invoice.chargeTaxableValue(c);
      if (v != null) chargeRow(c.label, v);
    }
    if (invoice.taxMode != TaxMode.none) {
      twoCol(invoiceTaxLabel(invoice),
          '$currency ${AmountFormat.money(invoice.tax)}');
    }
    for (final c in invoice.additionalCosts) {
      if (invoice.chargeTaxableValue(c) == null) chargeRow(c.label, c.amount);
    }
    if (invoice.invoiceDiscountAmount > 0) {
      twoCol(
          invoice.invoiceDiscountType == InvoiceDiscountType.percent
              ? 'Extra Discount (${invoice.invoiceDiscountValue.toStringAsFixed(1)}%)'
              : 'Extra Discount',
          '-$currency ${AmountFormat.money(invoice.invoiceDiscountAmount)}');
    }
    twoCol(
      'TOTAL',
      '$currency ${AmountFormat.money(invoice.total)}',
      bold: true,
    );
    if (effectivePreviousBalance > 0) {
      twoCol('Prev Balance Due:',
          '$currency ${AmountFormat.money(effectivePreviousBalance)}');
      twoCol('Total Due',
          '$currency ${AmountFormat.money(invoice.total + effectivePreviousBalance)}',
          bold: true);
    }
    if (settings.showRoundOff) {
      final netTotal = roundNetTotal(invoice.total + effectivePreviousBalance);
      twoCol(
          'Round off:', '$currency ${AmountFormat.money(netTotal.roundOff)}');
      twoCol('NET AMOUNT', '$currency ${AmountFormat.money(netTotal.rounded)}',
          bold: true);
      line(AmountInWords.amount(netTotal.rounded,
          indian: invoice.currencyCode == 'INR'));
    }

    if (invoice.taxMode != TaxMode.none && invoice.tax > 0) {
      final isIndia = (company?.country ?? '').isEmpty ||
          company!.country.toLowerCase() == 'india';
      hr();
      line('=== TAX SUMMARY ===', align: PosAlign.center, bold: true);
      twoCol('Taxable Amt:',
          '$currency ${AmountFormat.money(invoice.subtotal + invoice.taxableChargesTotal)}');
      if (settings.showCgstSgst && isIndia && invoice.isInterState) {
        twoCol('IGST:', '$currency ${AmountFormat.money(invoice.tax)}');
      } else if (settings.showCgstSgst && isIndia) {
        twoCol('SGST:', '$currency ${AmountFormat.money(invoice.tax / 2)}');
        twoCol('CGST:', '$currency ${AmountFormat.money(invoice.tax / 2)}');
      }
      twoCol('Total Tax:', '$currency ${AmountFormat.money(invoice.tax)}');
    }

    if (invoice.amountPaid > 0) {
      hr();
      twoCol('Paid:', '$currency ${AmountFormat.money(invoice.amountPaid)}');
      final methods = {
        for (final payment in invoice.payments)
          if (!payment.isWriteOff &&
              (payment.paymentMethod?.isNotEmpty ?? false))
            payment.paymentMethod!,
      };
      for (final method in methods) {
        twoCol('Payment method:', method);
      }
      if (invoice.balanceDue <= 0) {
        twoCol('PAID IN FULL', '', bold: true);
      } else {
        twoCol('Balance Due',
            '$currency ${AmountFormat.money(invoice.balanceDue)}',
            bold: true);
      }
    }

    // ── Credit / Debit Note info (against invoice, reason, refunds) ──
    final returnLines = returnInfoLines(invoice);
    if (returnLines.isNotEmpty) {
      hr();
      for (final l in returnLines) {
        line(l, bold: true);
      }
    }

    // ── Notes ──
    if ((invoice.notes ?? '').isNotEmpty) {
      hr();
      line('NOTES', bold: true);
      line(invoice.notes!);
    }

    // The raster command carries binary data. Insert it after filtering the
    // text generator's control bytes so a matching pixel pattern stays intact.
    final paymentQr = resolvePaymentQr(invoice, settings);
    final qrBitmap =
        paymentQr?.thermalBitmap(printableDots ?? (is58 ? 384 : 576));
    var qrOffset = -1;
    if (qrBitmap != null) {
      line('Scan to Pay', align: PosAlign.center, bold: true);
      qrOffset = bytes.length;
      line(paymentQr!.amountText, align: PosAlign.center);
    }

    // ── Footer ──
    if (settings.thermalFooter.isNotEmpty) {
      if (qrBitmap == null) {
        hr();
      } else {
        line('');
      }
      line(settings.thermalFooter, align: PosAlign.center, bold: true);
    }

    // generator.cut() forces 5 blank lines internally before cutting, with
    // no way to configure that. Reverse-feed 3 lines first to shrink the
    // net visible gap to ~2 lines. Requires printer support for ESC/POS
    // reverse feed (most auto-cutter printers have it, but not guaranteed).
    if (manualTear) {
      bytes.addAll(generator.feed(2));
    } else {
      bytes.addAll(generator.reverseFeed(3));
      bytes.addAll(generator.cut());
    }
    final textBytes = qrBitmap == null
        ? _stripKanjiCancel(bytes)
        : [
            ..._stripKanjiCancel(bytes.sublist(0, qrOffset)),
            ...encodeThermalRaster(
              qrBitmap,
              rasterCommand ?? RasterCommand.gsV0,
            ),
            ..._stripKanjiCancel(bytes.sublist(qrOffset)),
          ];
    final logo = settings.logoBytes;
    if (!manualTear ||
        rasterCommand == null ||
        !settings.showLogo ||
        logo == null ||
        logo.isEmpty ||
        settings.logoSizePx <= 0) {
      return textBytes;
    }
    final image = img.decodeImage(logo);
    if (image == null) return textBytes;
    final maxWidth =
        (settings.logoSizePx * 2).round().clamp(8, printableDots ?? width * 12);
    final resized = img.copyResize(image,
        width: maxWidth,
        height: max(1, (image.height * maxWidth / image.width).round()),
        interpolation: img.Interpolation.average);
    return [
      ...escPosInitialize,
      0x1b, 0x61, 1, // Center the logo, then restore text alignment.
      ...encodeThermalRaster(resized, rasterCommand),
      0x1b, 0x61, 0,
      ...textBytes.skip(escPosInitialize.length),
    ];
  }

  static Iterable<String> _wrapReceiptText(String value, int width) sync* {
    for (var line in value.split('\n')) {
      while (line.length > width) {
        final space = line.lastIndexOf(' ', width);
        final end = space > 0 ? space : width;
        yield line.substring(0, end);
        line = line.substring(end).trimLeft();
      }
      yield line;
    }
  }

  /// The ESC/POS library emits `FS .` (bytes 0x1C 0x2E — "Cancel Kanji
  /// Character Mode") before every single text call, unconditionally, even
  /// though we never use Kanji mode. Some printers (e.g. WOOSIM WSP-R241)
  /// don't recognize 0x1C as a command byte, drop it, and print the
  /// following 0x2E as a literal '.' — showing up as a stray dot at the
  /// start of every line. Safe to strip: 0x1C never appears in our own
  /// text content (it's a non-printable control byte).
  static List<int> _stripKanjiCancel(List<int> bytes) {
    final result = <int>[];
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] == 0x1C && i + 1 < bytes.length && bytes[i + 1] == 0x2E) {
        i++;
        continue;
      }
      result.add(bytes[i]);
    }
    return result;
  }
}

class _NetworkPrintRow extends StatefulWidget {
  final Invoice invoice;
  const _NetworkPrintRow({required this.invoice});

  @override
  State<_NetworkPrintRow> createState() => _NetworkPrintRowState();
}

class _NetworkPrintRowState extends State<_NetworkPrintRow> {
  final _ipController = TextEditingController(text: '0.0.0.0');
  final _portController = TextEditingController(text: '9200');
  bool _sending = false;

  @override
  void dispose() {
    _ipController.dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    setState(() => _sending = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final input = TcpPrinterInput(
        ipAddress: _ipController.text.trim(),
        port: int.tryParse(_portController.text.trim()) ?? 9100,
      );
      await ThermalPrinterService._printToDevice(
        type: PrinterType.network,
        model: input,
        invoice: widget.invoice,
      );
      messenger?.showSnackBar(
        const SnackBar(content: Text('Sent to network printer/listener.')),
      );
    } catch (e) {
      messenger?.showSnackBar(
        SnackBar(content: Text('Failed: $e')),
      );
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          flex: 3,
          child: TextField(
            controller: _ipController,
            decoration: const InputDecoration(labelText: 'IP address'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 2,
          child: TextField(
            controller: _portController,
            decoration: const InputDecoration(labelText: 'Port'),
            keyboardType: TextInputType.number,
          ),
        ),
        const SizedBox(width: 8),
        IconButton(
          icon: _sending
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.send),
          onPressed: _sending ? null : _send,
        ),
      ],
    );
  }
}
