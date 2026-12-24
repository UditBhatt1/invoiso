import 'package:invoiso/services/payment_qr.dart';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:invoiso/common/common.dart';
import 'package:invoiso/common/constants.dart' show DefaultValues;
import 'package:invoiso/models/company_info.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/utils/amount_in_words.dart';
import 'package:invoiso/models/customer_field_settings.dart';
import 'pdf_widgets.dart';
import 'package:invoiso/utils/formatters.dart';

const double _thermalMargin = 4 * PdfPageFormat.mm;

double thermalHorizontalMargin(PageSize paper) =>
    paper == PageSize.thermal58 ? 5 * PdfPageFormat.mm : _thermalMargin;

String thermalItemLabel(Map<String, String> labels) {
  final label = labels['item']?.trim();
  return label == null || label.isEmpty || label.toLowerCase() == 'description'
      ? 'Item'
      : label;
}

pw.Page buildThermalTemplate(
  Invoice invoice,
  CompanyInfo? profile,
  String currencySymbol,
  String invoicePrefix, {
  bool showGst = true,
  bool showTaxId = true, // company / customer tax ID (GSTIN, VAT No…)
  bool showHsn = true, // HSN/SAC per item
  String hsnLabel = 'HSN', // 'HS Code' outside India
  bool showQuantity = true,
  bool showDiscount = true,
  bool showAliasName = false,
  bool showDescription = false,
  String datePattern = 'dd/MM/yyyy',
  String thankYouNote = DefaultValues.thermalFooter,
  ResolvedPaymentQr? paymentQr,
  Uint8List? logoBytes,
  double logoSize = 0,
  bool showFooterBranding = false,
  PdfColor? themeColor,
  double previousBalanceDue = 0.0,
  PdfPageFormat pageFormat = PdfPageFormat.roll80,
  PageSize pageSize = PageSize.a4,
  pw.ThemeData? pdfTheme,
  String itemLayout = 'table',
  bool showRoundOff = false,
  bool showLeadingZeros = true,
  bool showPhone = true,
  bool showEmail = true,
  bool showWebsite = true,
  bool showCompanyName = true,
  bool showAddress = true,
  bool showCustomerBusinessName = true,
  bool showCustomerPhone = true,
  bool showCustomerGstin = true,
  CustomerFieldSettings customerFields = const CustomerFieldSettings(),
  bool showTimeInPdf = true,
  String pdfTimeFormat = '24',
  String companyNameSize = 'medium',
  bool showTotalQuantity = false,
  bool showSlNo = true,
  bool showTaxColumn = true,
  bool showCgstSgst = false,
  bool showCustomerAddress = true,
  bool showCustomerEmail = true,
  bool showPan = true,
  bool showFssai = true,
  Map<String, String> columnLabels = const {},
}) {
  final company = companyForPrinting(profile);
  final contentWidth = pageFormat.width - 2 * thermalHorizontalMargin(pageSize);
  final logo = logoBytes != null && logoBytes.isNotEmpty && logoSize > 0
      ? pw.MemoryImage(logoBytes)
      : null;
  const double bodyFs = 7;
  const double smallFs = 6.5;
  const double boldFs = 7;
  const double titleFs = 8.5;

  final showItemTax = invoice.taxMode == TaxMode.perItem && showTaxColumn;

  final paymentMethods = {
    for (final payment in invoice.payments)
      if (!payment.isWriteOff && (payment.paymentMethod?.isNotEmpty ?? false))
        payment.paymentMethod!,
  };

  final totalQuantity =
      invoice.items.fold(0.0, (sum, item) => sum + item.quantity);

  pw.Widget sp() =>
      pw.Divider(thickness: 0.5, color: PdfColors.grey600, height: 3);

  pw.Widget dashedSep() => pw.Divider(
        thickness: 0.5,
        color: PdfColors.grey600,
        height: 3,
        borderStyle: pw.BorderStyle.dashed,
      );

  pw.Widget centerText(String text,
      {double? fontSize, bool bold = false, PdfColor color = PdfColors.black}) {
    return pw.Center(
      child: pw.Text(
        text,
        style: pw.TextStyle(
          fontSize: fontSize ?? bodyFs,
          fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
          color: color,
        ),
        textAlign: pw.TextAlign.center,
      ),
    );
  }

  // Items share a centred line joined by ' | '; whole items wrap onto the
  // next line (measured with the real font) when they don't fit the width.
  pw.Widget packedLine(List<String> items) {
    if (items.isEmpty) return pw.SizedBox();
    return pw.LayoutBuilder(builder: (context, constraints) {
      final font = pw.Theme.of(context).defaultTextStyle.font!.getFont(context);
      final maxW = constraints?.maxWidth ?? double.infinity;
      double w(String s) => font.stringMetrics(s).advanceWidth * smallFs;
      final lines = <String>[];
      var cur = '';
      for (final item in items) {
        final next = cur.isEmpty ? item : '$cur | $item';
        if (cur.isNotEmpty && w(next) > maxW) {
          lines.add(cur);
          cur = item;
        } else {
          cur = next;
        }
      }
      lines.add(cur);
      return pw.Column(children: [
        for (final l in lines) centerText(l, fontSize: smallFs),
      ]);
    });
  }

  pw.Widget labelValue(String label, String value,
      {double? fontSize, bool valueIsBold = false, bool labelIsBold = false}) {
    final size = fontSize ?? bodyFs;
    final valueStyle = pw.TextStyle(
        fontSize: size,
        fontWeight: valueIsBold ? pw.FontWeight.bold : pw.FontWeight.normal);
    return pw.LayoutBuilder(builder: (context, constraints) {
      final theme = pw.Theme.of(context).defaultTextStyle;
      final font =
          (valueIsBold ? theme.fontBold : theme.font)!.getFont(context);
      final maxWidth = constraints?.maxWidth ?? contentWidth;
      final valueWidth = math.min(
          maxWidth * 0.68, font.stringMetrics(value).advanceWidth * size + 2);
      return pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Expanded(
            child: pw.Text(label,
                style: pw.TextStyle(
                    fontSize: size,
                    color: PdfColors.grey800,
                    fontWeight: labelIsBold
                        ? pw.FontWeight.bold
                        : pw.FontWeight.normal)),
          ),
          pw.SizedBox(width: 4),
          pw.SizedBox(
            width: valueWidth,
            child: pw.Text(value,
                textAlign: pw.TextAlign.right, style: valueStyle),
          ),
        ],
      );
    });
  }

  final qtyLabel = invoice.quantityLabel?.isNotEmpty == true
      ? invoice.quantityLabel!
      : 'Qty';
  final serialLabel = columnLabels['slNo'] ?? '#';
  final itemLabel = thermalItemLabel(columnLabels);
  final rateLabel = columnLabels['price'] ?? 'Rate';
  final taxRateLabel = showGst ? 'GST%' : (columnLabels['tax'] ?? 'Tax%');
  final totalLabel = columnLabels['total'] ?? 'Total';
  final rows = [
    for (final (index, item) in invoice.items.indexed)
      (
        serial: '${index + 1}',
        name: item.product.displayName(showAliasName),
        qty:
            '${item.quantity == item.quantity.roundToDouble() ? item.quantity.toInt() : item.quantity.toStringAsFixed(2)}'
            '${item.effectiveUnit.trim().isEmpty ? '' : ' ${item.effectiveUnit.trim()}'}',
        rate: AmountFormat.money(item.effectivePrice),
        tax: '${AppFormatters.formatTaxRate(item.product.tax_rate)}%',
        total: AmountFormat.money(item.total),
      ),
  ];

  List<pw.Widget> buildItems(pw.Context context) {
    final style = pw.Theme.of(context).defaultTextStyle;
    final regularFont = style.font!.getFont(context);
    final boldFont = style.fontBold!.getFont(context);
    double columnWidth(String heading, Iterable<String> values) {
      final headingWidth =
          boldFont.stringMetrics(heading).advanceWidth * smallFs;
      return values.fold<double>(
              headingWidth,
              (width, value) => math.max(width,
                  regularFont.stringMetrics(value).advanceWidth * smallFs)) +
          4;
    }

    final serialWidth =
        showSlNo ? columnWidth(serialLabel, rows.map((r) => r.serial)) : 0.0;
    final qtyWidth =
        showQuantity ? columnWidth(qtyLabel, rows.map((r) => r.qty)) : 0.0;
    final rateWidth = columnWidth(rateLabel, rows.map((r) => r.rate));
    final taxWidth =
        showItemTax ? columnWidth(taxRateLabel, rows.map((r) => r.tax)) : 0.0;
    final totalWidth = columnWidth(totalLabel, rows.map((r) => r.total));
    final requiredWidth =
        serialWidth + qtyWidth + rateWidth + taxWidth + totalWidth;
    final detailed = itemLayout == 'detailed' ||
        contentWidth - requiredWidth <
            math.max(58, columnWidth(itemLabel, const []));
    final indent = showSlNo ? math.min(serialWidth, 18.0) : 0.0;

    pw.Widget text(String value, {bool bold = false, bool right = false}) =>
        pw.Text(value,
            textAlign: right ? pw.TextAlign.right : pw.TextAlign.left,
            style: pw.TextStyle(
                fontSize: smallFs,
                fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal));

    pw.Widget tableRow(String serial, String name, String qty, String rate,
        String tax, String total,
        {bool bold = false}) {
      pw.Widget numberCell(double width, String value) => pw.Container(
          width: width,
          padding: const pw.EdgeInsets.only(left: 3),
          child: text(value, bold: bold, right: true));
      return pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          if (showSlNo)
            pw.SizedBox(width: serialWidth, child: text(serial, bold: bold)),
          pw.Expanded(child: text(name, bold: bold)),
          if (showQuantity) numberCell(qtyWidth, qty),
          numberCell(rateWidth, rate),
          if (showItemTax) numberCell(taxWidth, tax),
          numberCell(totalWidth, total),
        ],
      );
    }

    return [
      sp(),
      if (detailed)
        text(showSlNo ? '$serialLabel  $itemLabel' : itemLabel, bold: true)
      else
        tableRow(serialLabel, itemLabel, qtyLabel, rateLabel, taxRateLabel,
            totalLabel,
            bold: true),
      sp(),
      for (final (index, row) in rows.indexed)
        pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 1.5),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              if (detailed) ...[
                text(showSlNo ? '${row.serial}  ${row.name}' : row.name,
                    bold: true),
                pw.Padding(
                  padding: pw.EdgeInsets.only(left: indent),
                  child: pw.Column(children: [
                    if (showQuantity)
                      labelValue('$qtyLabel:', row.qty, fontSize: smallFs),
                    labelValue('$rateLabel:', row.rate, fontSize: smallFs),
                    if (showItemTax)
                      labelValue('$taxRateLabel:', row.tax, fontSize: smallFs),
                    labelValue('$totalLabel:', row.total,
                        fontSize: smallFs, valueIsBold: true),
                  ]),
                ),
              ] else
                tableRow(row.serial, row.name, row.qty, row.rate, row.tax,
                    row.total),
              pw.Padding(
                padding: pw.EdgeInsets.only(left: indent),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    if (showHsn &&
                        invoice.items[index].product.hsncode.trim().isNotEmpty)
                      text(
                          '$hsnLabel: ${invoice.items[index].product.hsncode}'),
                    if (showDescription &&
                        invoice.items[index].printedDescription.isNotEmpty)
                      text(invoice.items[index].printedDescription),
                    if (showDiscount && invoice.items[index].totalDiscount > 0)
                      labelValue(
                          '${columnLabels['discount'] ?? 'Discount'}:'
                              '${invoice.items[index].discountIsPercent ? ' (${AppFormatters.formatTaxRate(invoice.items[index].discount)}%)' : ''}',
                          '-${AmountFormat.money(invoice.items[index].totalDiscount)}',
                          fontSize: smallFs),
                  ],
                ),
              ),
            ],
          ),
        ),
      dashedSep(),
      if (showTotalQuantity && showQuantity) ...[
        labelValue(
            'Total $qtyLabel',
            totalQuantity == totalQuantity.roundToDouble()
                ? totalQuantity.toInt().toString()
                : totalQuantity.toStringAsFixed(2),
            fontSize: smallFs,
            valueIsBold: true),
        dashedSep(),
      ],
    ];
  }

  List<pw.Widget> buildTaxSummary() {
    if (invoice.taxMode == TaxMode.none || invoice.tax <= 0) return [];
    final totalTaxable = invoice.subtotal + invoice.taxableChargesTotal;
    final totalTax = invoice.tax;
    final isIndia = (company?.country ?? '').isEmpty ||
        company!.country.toLowerCase() == 'india';

    return [
      pw.SizedBox(height: 4),
      centerText('=== TAX SUMMARY ===', fontSize: smallFs, bold: true),
      pw.SizedBox(height: 2),
      labelValue(
          'Taxable Amt:', '$currencySymbol ${AmountFormat.money(totalTaxable)}',
          fontSize: smallFs),
      if (showCgstSgst && isIndia && invoice.isInterState)
        labelValue('IGST:', '$currencySymbol ${AmountFormat.money(totalTax)}',
            fontSize: smallFs)
      else if (showCgstSgst && isIndia) ...[
        labelValue(
            'SGST:', '$currencySymbol ${AmountFormat.money(totalTax / 2)}',
            fontSize: smallFs),
        labelValue(
            'CGST:', '$currencySymbol ${AmountFormat.money(totalTax / 2)}',
            fontSize: smallFs),
      ],
      labelValue(
          'Total Tax:', '$currencySymbol ${AmountFormat.money(totalTax)}',
          fontSize: smallFs),
    ];
  }

  List<pw.Widget> buildPdfBody(pw.Context context) {
    final dateStr = formatPdfDateTime(invoice.date, datePattern,
        showTime: showTimeInPdf, timeFormat: pdfTimeFormat);
    final netTotal = roundNetTotal(invoice.total + previousBalanceDue);
    final number = invoice.pdfNumberText(invoicePrefix,
        showLeadingZeros: showLeadingZeros);
    final footer = thankYouNote.trim();
    final companyName = showCompanyName ? company?.name ?? '' : '';
    final address = showAddress ? company?.address ?? '' : '';
    final contactLines = [
      if (showPhone && (company?.phone ?? '').isNotEmpty)
        'Ph: ${company!.phone}',
      if (showEmail && (company?.email ?? '').isNotEmpty) company!.email,
      if (showWebsite && (company?.website ?? '').isNotEmpty) company!.website,
    ];
    final taxLines = [
      if (showTaxId && (company?.gstin ?? '').isNotEmpty)
        '${taxLabel(company?.country)}: ${company!.gstin}',
      if (showPan && (company?.panNumber ?? '').isNotEmpty)
        '${panLabel(company?.country)}: ${company!.panNumber}',
      if (showFssai &&
          (company?.fssaiCode ?? '').isNotEmpty &&
          isIndiaCountry(company?.country))
        'FSSAI: ${company!.fssaiCode}',
    ];
    return [
      if (invoice.status == 'declined')
        centerText('*** DECLINED ***', fontSize: titleFs, bold: true),
      // ── Business Header ──
      // Scaled relative to 'medium' so the default size stays at titleFs.
      if (logo != null)
        pw.Center(
            child: buildCompanyLogo(logo,
                size: math.min(logoSize * 0.75, contentWidth / 3.5))),
      if (companyName.isNotEmpty)
        centerText(companyName,
            fontSize: titleFs *
                thermalCompanyNameSizeFromKey(companyNameSize).scale /
                ThermalCompanyNameSize.medium.scale,
            bold: true),
      if (address.isNotEmpty) centerText(address, fontSize: smallFs),
      if (contactLines.isNotEmpty) packedLine(contactLines),
      if (taxLines.isNotEmpty) packedLine(taxLines),
      if (logo != null ||
          companyName.isNotEmpty ||
          address.isNotEmpty ||
          contactLines.isNotEmpty ||
          taxLines.isNotEmpty) ...[
        pw.SizedBox(height: 3),
        sp(),
      ],
      centerText((invoice.invoiceTitle ?? invoice.type).toUpperCase(),
          fontSize: boldFs, bold: true),
      sp(),
      pw.SizedBox(height: 3),
      // ── Invoice meta ──
      if (number != null)
        pw.Text('${invoice.thermalNumberLabel}: $number',
            style: const pw.TextStyle(fontSize: bodyFs)),
      pw.Text('Date: $dateStr', style: const pw.TextStyle(fontSize: bodyFs)),
      if (invoice.dueDate != null)
        pw.Text(
            'Due: ${DateFormat(datePattern, 'en_US').format(invoice.dueDate!)}',
            style: const pw.TextStyle(fontSize: bodyFs)),
      sp(),
      pw.SizedBox(height: 2),

      // ── Customer ──
      pw.Text('Name: ${invoice.customer.name}',
          style:
              pw.TextStyle(fontSize: bodyFs, fontWeight: pw.FontWeight.bold)),
      if (showCustomerBusinessName && invoice.customer.businessName.isNotEmpty)
        pw.Text(invoice.customer.businessName,
            style: pw.TextStyle(fontSize: smallFs)),
      if (showCustomerAddress && invoice.customer.address.isNotEmpty)
        pw.Text(invoice.customer.address,
            style: pw.TextStyle(fontSize: smallFs)),
      if (showCustomerPhone && invoice.customer.phone.isNotEmpty)
        pw.Text('Ph: ${invoice.customer.phone}',
            style: pw.TextStyle(fontSize: smallFs)),
      if (showCustomerEmail && invoice.customer.email.isNotEmpty)
        pw.Text(invoice.customer.email, style: pw.TextStyle(fontSize: smallFs)),
      if (showTaxId && showCustomerGstin && invoice.customer.gstin.isNotEmpty)
        pw.Text('${taxLabel(company?.country)}: ${invoice.customer.gstin}',
            style: pw.TextStyle(fontSize: smallFs)),
      for (final (label, value) in gstSupplyLines(invoice, showGst: showGst))
        pw.Text('$label: $value', style: pw.TextStyle(fontSize: smallFs)),
      for (final line in customerExtraLines(
          invoice.customer, customerFields, invoice.date, datePattern))
        pw.Text(line, style: pw.TextStyle(fontSize: smallFs)),
      if (showShipTo(invoice.customer, customerFields)) ...[
        pw.SizedBox(height: 2),
        pw.Text('Ship To:',
            style:
                pw.TextStyle(fontSize: bodyFs, fontWeight: pw.FontWeight.bold)),
        for (final line in shipToLines(invoice.customer, phonePrefix: 'Ph: '))
          pw.Text(line, style: pw.TextStyle(fontSize: smallFs)),
      ],
      pw.SizedBox(height: 3),

      ...buildItems(context),

      // ── Totals ──
      pw.SizedBox(height: 2),
      labelValue('Subtotal:',
          '$currencySymbol ${AmountFormat.money(invoice.grossSubtotal)}'),
      if (invoice.totalDiscount > 0)
        labelValue('Discount:',
            '-$currencySymbol ${AmountFormat.money(invoice.taxableDiscount)}'),
      // Taxed charges are part of the taxable value → before the tax row.
      for (final c in invoice.additionalCosts)
        if (invoice.chargeTaxableValue(c) case final v?)
          labelValue(
              c.label.isEmpty ? 'Extra Cost' : c.label,
              v < 0
                  ? '-$currencySymbol ${AmountFormat.money(-v)}'
                  : '$currencySymbol ${AmountFormat.money(v)}'),
      if (invoice.taxMode != TaxMode.none)
        labelValue(invoiceTaxLabel(invoice),
            '$currencySymbol ${AmountFormat.money(invoice.tax)}'),
      for (final c in invoice.additionalCosts)
        if (invoice.chargeTaxableValue(c) == null)
          labelValue(
              c.label.isEmpty ? 'Extra Cost' : c.label,
              c.amount < 0
                  ? '-$currencySymbol ${AmountFormat.money(-c.amount)}'
                  : '$currencySymbol ${AmountFormat.money(c.amount)}'),
      if (invoice.invoiceDiscountAmount > 0)
        labelValue(
          invoice.invoiceDiscountType == InvoiceDiscountType.percent
              ? "Extra Discount (${invoice.invoiceDiscountValue.toStringAsFixed(1)}%)"
              : "Extra Discount ",
          "-$currencySymbol ${AmountFormat.money(invoice.invoiceDiscountAmount)}",
        ),

      pw.SizedBox(height: 2),
      labelValue(
          'TOTAL', '$currencySymbol ${AmountFormat.money(invoice.total)}',
          fontSize: boldFs, valueIsBold: true, labelIsBold: true),
      if (previousBalanceDue > 0) ...[
        labelValue('Prev Balance Due:',
            '$currencySymbol ${AmountFormat.money(previousBalanceDue)}'),
        labelValue('Total Due',
            '$currencySymbol ${AmountFormat.money(invoice.total + previousBalanceDue)}',
            valueIsBold: true),
      ],
      if (showRoundOff) ...[
        pw.SizedBox(height: 2),
        labelValue('Round off:',
            '$currencySymbol ${AmountFormat.money(netTotal.roundOff)}'),
        labelValue('NET AMOUNT',
            '$currencySymbol ${AmountFormat.money(netTotal.rounded)}',
            fontSize: boldFs, valueIsBold: true, labelIsBold: true),
        pw.SizedBox(height: 2),
        pw.Text(
            AmountInWords.amount(netTotal.rounded,
                indian: invoice.currencyCode == 'INR'),
            style: pw.TextStyle(
                fontSize: bodyFs - 1, fontStyle: pw.FontStyle.italic)),
      ],

      if (invoice.amountPaid > 0) ...[
        for (final method in paymentMethods)
          labelValue('Payment method:', method),
        pw.SizedBox(height: 2),
        labelValue('Paid:',
            '$currencySymbol ${AmountFormat.money(invoice.amountPaid)}'),
        if (invoice.balanceDue <= 0)
          pw.Text('PAID IN FULL',
              style: pw.TextStyle(
                  fontSize: bodyFs, fontWeight: pw.FontWeight.bold))
        else
          labelValue('Balance Due',
              '$currencySymbol ${AmountFormat.money(invoice.balanceDue)}',
              valueIsBold: true, labelIsBold: true),
      ],

      // ── Tax summary ──
      ...buildTaxSummary(),

      // ── Credit / Debit Note info (against invoice, reason, refunds) ──
      if (returnInfoLines(invoice).isNotEmpty) ...[
        pw.SizedBox(height: 4),
        dashedSep(),
        for (final l in returnInfoLines(invoice))
          pw.Text(l,
              style: pw.TextStyle(
                  fontSize: smallFs, fontWeight: pw.FontWeight.bold)),
      ],

      // ── Notes ──
      if ((invoice.notes ?? '').isNotEmpty) ...[
        pw.SizedBox(height: 4),
        dashedSep(),
        pw.Text('NOTES',
            style: pw.TextStyle(
                fontSize: smallFs, fontWeight: pw.FontWeight.bold)),
        pw.Text(invoice.notes!,
            style: pw.TextStyle(
                fontSize: smallFs, fontStyle: pw.FontStyle.italic)),
      ],

      if (paymentQr != null) ...[
        pw.SizedBox(height: 4),
        centerText('Scan to Pay', bold: true),
        pw.Center(
            child: pw.Container(
          width: contentWidth * 0.72,
          height: contentWidth * 0.72,
          color: PdfColors.white,
          padding: paymentQr.uploadedBytes == null
              ? null
              : pw.EdgeInsets.all(contentWidth * 0.06),
          child: pw.Image(pw.MemoryImage(paymentQr.pdfImageBytes),
              fit: pw.BoxFit.contain),
        )),
        centerText(paymentQr.amountText),
        if (footer.isNotEmpty) pw.SizedBox(height: 4),
      ],
      if (footer.isNotEmpty) ...[
        if (paymentQr == null) sp(),
        centerText(footer, fontSize: bodyFs, bold: true),
      ],
    ];
  }

  return pw.Page(
    pageFormat: pageFormat,
    theme: pdfTheme,
    margin: pw.EdgeInsets.symmetric(
        horizontal: thermalHorizontalMargin(pageSize),
        vertical: _thermalMargin),
    build: (context) => pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: buildPdfBody(context),
    ),
  );
}
