import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:invoiso/common/common.dart';
import 'package:invoiso/models/company_info.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/services/pdf/pdf_settings.dart';
import 'package:invoiso/utils/formatters.dart';
import 'package:qr/qr.dart';

/// Produces a UPI request without contacting a payment provider.
String? upiPaymentUri({
  required String upiId,
  required String recipient,
  required double amount,
  required String currency,
  required String reference,
  String? transactionReference,
}) {
  final id = upiId.trim();
  if (!isValidUpiId(id) ||
      currency.toUpperCase() != 'INR' ||
      !amount.isFinite ||
      amount < 0.005) {
    return null;
  }
  String limit(String value, int length) =>
      String.fromCharCodes(value.trim().runes.take(length));
  final name = limit(recipient, 80);
  final parameters = {
    'pa': id,
    'pn': name.isEmpty ? id : name,
    'am': amount.toStringAsFixed(2),
    'cu': 'INR',
    if (transactionReference != null && transactionReference.isNotEmpty)
      'tr': transactionReference,
    'tn': limit(reference, 80),
  };
  // Use percent encoding for spaces. The validated VPA can keep its literal @.
  return 'upi://pay?${parameters.entries.map((entry) => "${entry.key}=${entry.key == 'pa' ? id : Uri.encodeComponent(entry.value)}").join('&')}';
}

class ResolvedPaymentQr {
  ResolvedPaymentQr._({
    required this.amount,
    required this.currency,
    required this.label,
    this.upiId,
    this.upiPayload,
    this.uploadedBytes,
    img.Image? uploadedImage,
    QrImage? matrix,
  })  : _uploadedImage = uploadedImage,
        _matrix = matrix;

  final double amount;
  final String currency;
  final String label;
  final String? upiId;
  final String? upiPayload;
  final Uint8List? uploadedBytes;
  final img.Image? _uploadedImage;
  final QrImage? _matrix;

  String get amountText => '$currency ${AmountFormat.money(amount)}';

  Uint8List get pdfImageBytes =>
      uploadedBytes ??
      Uint8List.fromList(img.encodePng(_matrixBitmap(_matrix!, 6)));

  /// Centres a sharp QR in the printable band. Uploads retain their aspect
  /// ratio and encoded content, with a supplemental white margin.
  img.Image? thermalBitmap(int printableDots) {
    final target = (printableDots * 0.72).floor();
    final img.Image symbol;
    if (_matrix case final matrix?) {
      final modules = matrix.moduleCount + 8;
      if (modules > printableDots) return null;
      final scale =
          math.min(printableDots ~/ modules, math.max(2, target ~/ modules));
      symbol = _matrixBitmap(matrix, scale);
    } else {
      final source = _uploadedImage!;
      final maxSide = math.max(1, (target * 0.8).floor());
      final resized = source.width >= source.height
          ? img.copyResize(source,
              width: maxSide, interpolation: img.Interpolation.nearest)
          : img.copyResize(source,
              height: maxSide, interpolation: img.Interpolation.nearest);
      final border = math.max(1, (target * 0.1).round());
      symbol =
          _whiteImage(resized.width + 2 * border, resized.height + 2 * border);
      img.compositeImage(symbol, resized, dstX: border, dstY: border);
    }
    final centred = _whiteImage(printableDots, symbol.height);
    img.compositeImage(centred, symbol,
        dstX: (printableDots - symbol.width) ~/ 2);
    return centred;
  }
}

ResolvedPaymentQr? resolvePaymentQr(
    Invoice invoice, PdfGenerationSettings settings) {
  final status = invoice.status?.trim().toLowerCase();
  final amount = invoice.balanceDue;
  if (settings.showQrStr != 'true' ||
      invoice.isDraft ||
      const {'declined', 'cancelled', 'canceled', 'void', 'voided', 'converted'}
          .contains(status) ||
      invoice.type == 'Credit Note' ||
      !amount.isFinite ||
      amount < 0.005) {
    return null;
  }

  final currency = invoice.currencyCode.toUpperCase();
  if (settings.paymentQrFromImage) {
    final entries = settings.paymentQrEntries;
    final entry =
        entries.where((entry) => entry.id == invoice.paymentQrId).firstOrNull ??
            entries.where((entry) => entry.isDefault).firstOrNull ??
            entries.firstOrNull;
    if (entry == null) return null;
    try {
      final bytes = base64Decode(entry.imageBase64);
      final image = img.decodeImage(bytes);
      if (image == null) return null;
      return ResolvedPaymentQr._(
        amount: amount,
        currency: currency,
        label: entry.label.trim().isEmpty ? 'Scan to Pay' : entry.label.trim(),
        uploadedBytes: bytes,
        uploadedImage: image,
      );
    } catch (_) {
      return null;
    }
  }

  final selected = invoice.upiId?.trim();
  final entries = settings.upiEntries.where((entry) => isValidUpiId(entry.id));
  final account = selected != null && selected.isNotEmpty
      ? entries.where((entry) => entry.id.trim() == selected).firstOrNull
      : entries.where((entry) => entry.isDefault).firstOrNull ??
          entries.firstOrNull;
  final id =
      selected != null && selected.isNotEmpty ? selected : account?.id.trim();
  if (id == null) return null;
  final reference = invoice.pdfNumberText(settings.prefixFor(invoice.type),
      showLeadingZeros: settings.showLeadingZeros);
  final companyName = companyForPrinting(settings.company)?.name ?? '';
  final transactionReference =
      invoice.id.replaceAll(RegExp(r'[^a-zA-Z0-9-]'), '');
  final payload = upiPaymentUri(
    upiId: id,
    recipient: companyName.isNotEmpty ? companyName : account?.label ?? id,
    amount: amount,
    currency: currency,
    reference: reference == null ? invoice.type : '${invoice.type} $reference',
    transactionReference: transactionReference.substring(
        0, math.min(35, transactionReference.length)),
  );
  if (payload == null) return null;
  try {
    return ResolvedPaymentQr._(
      amount: amount,
      currency: currency,
      label: 'Pay via UPI',
      upiId: id,
      upiPayload: payload,
      matrix: paymentQrMatrix(payload),
    );
  } catch (_) {
    return null;
  }
}

QrImage paymentQrMatrix(String payload) => QrImage(
    QrCode.fromData(data: payload, errorCorrectLevel: QrErrorCorrectLevel.M));

Uint8List paymentQrPng(String payload) => Uint8List.fromList(
    img.encodePng(_matrixBitmap(paymentQrMatrix(payload), 6)));

img.Image _whiteImage(int width, int height) =>
    img.Image(width: width, height: height)
      ..clear(img.ColorRgb8(255, 255, 255));

img.Image _matrixBitmap(QrImage matrix, int scale) {
  const quiet = 4;
  final side = (matrix.moduleCount + 2 * quiet) * scale;
  final raster = _whiteImage(side, side);
  final black = img.ColorRgb8(0, 0, 0);
  for (var y = 0; y < matrix.moduleCount; y++) {
    for (var x = 0; x < matrix.moduleCount; x++) {
      if (!matrix.isDark(y, x)) continue;
      final left = (x + quiet) * scale;
      final top = (y + quiet) * scale;
      img.fillRect(raster,
          x1: left,
          y1: top,
          x2: left + scale - 1,
          y2: top + scale - 1,
          color: black);
    }
  }
  return raster;
}
