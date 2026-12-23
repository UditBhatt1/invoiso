import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';
import 'invoice_service.dart';

import 'package:invoiso/common/common.dart';
import 'package:invoiso/domain/invoice_calculator.dart';
import 'package:invoiso/domain/payment_receipt_numbers.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_payment.dart';
import 'package:invoiso/utils/app_date.dart';
import 'package:invoiso/utils/app_logger.dart';
import 'database_helper.dart';

const _tag = 'PaymentService';

class PaymentService {
  static final _dbHelper = DatabaseHelper();
  static const _uuid = Uuid();

  // ─────────────────────────────────────────────
  // Add a payment — all snapshot fields computed inside a transaction.
  // Returns the fully populated InvoicePayment that was persisted.
  static Future<InvoicePayment> addPayment({
    required Invoice invoice,
    required double amountPaid,
    required DateTime datePaid,
    String? paymentMethod,
    String? notes,
    String? operationId,
  }) async {
    final db = await _dbHelper.database;
    return db.transaction((txn) => recordInTransaction(txn,
        invoice: invoice,
        amountPaid: amountPaid,
        datePaid: datePaid,
        paymentMethod: paymentMethod,
        notes: notes,
        operationId: operationId));
  }

  static Future<InvoicePayment> recordInTransaction(
    Transaction txn, {
    required Invoice invoice,
    required double amountPaid,
    required DateTime datePaid,
    String? paymentMethod,
    String? notes,
    String? operationId,
  }) async {
    if (operationId != null) {
      final existing = await txn
          .query('invoice_payments', where: 'id = ?', whereArgs: [operationId]);
      if (existing.isNotEmpty) {
        final payment = InvoicePayment.fromMap(existing.single);
        if (payment.invoiceId != invoice.id ||
            payment.amountPaid != amountPaid ||
            payment.paymentMethod != paymentMethod ||
            payment.notes != notes ||
            AppDate.dateKey(payment.datePaid) != AppDate.dateKey(datePaid)) {
          throw StateError('This payment request was already used.');
        }
        return payment;
      }
    }
    final savedInvoice =
        await InvoiceService.getInvoiceById(invoice.id, executor: txn);
    if (savedInvoice == null ||
        savedInvoice.isDraft ||
        savedInvoice.status == 'declined') {
      throw StateError(
          'Select an active, finalized invoice before recording a payment.');
    }
    final previouslyPaid = savedInvoice.amountPaid + savedInvoice.writtenOff;
    final outstanding = InvoiceCalculator.outstanding(
        total: savedInvoice.total, paid: previouslyPaid);
    if (!amountPaid.isFinite ||
        amountPaid <= 0 ||
        amountPaid - outstanding > InvoiceCalculator.moneyEpsilon) {
      throw StateError(
          'Enter an amount within the current outstanding balance.');
    }
    final receiptNumber = PaymentReceiptNumbers.nextReceiptNumber(
      invoiceId: invoice.id,
      existingReceiptNumbers: savedInvoice.payments.map((p) => p.receiptNumber),
    );
    final payment = InvoicePayment(
      id: operationId ?? _uuid.v4(),
      invoiceId: invoice.id,
      invoiceNumber: savedInvoice.invoiceNumber ?? invoice.id,
      receiptNumber: receiptNumber,
      amountPaid: amountPaid,
      taxAmountPaid: savedInvoice.total > 0
          ? amountPaid * (savedInvoice.tax / savedInvoice.total)
          : 0.0,
      previouslyPaid: previouslyPaid,
      balanceAfter: InvoiceCalculator.outstanding(
          total: savedInvoice.total, paid: previouslyPaid + amountPaid),
      datePaid: datePaid,
      paymentMethod: paymentMethod,
      notes: notes,
    );
    await txn.insert('invoice_payments', payment.toMap());
    return payment;
  }

  // ─────────────────────────────────────────────
  // Batch mark-as-paid: single DB transaction for N invoices.
  // Skips invoices that are already paid within the standard money tolerance.
  static Future<int> addPaymentBatch({
    required List<Invoice> invoices,
    required DateTime datePaid,
    String? paymentMethod,
    String? notes,
  }) async {
    final db = await _dbHelper.database;
    int count = 0;
    await db.transaction((txn) async {
      for (final invoice in invoices) {
        final current =
            await InvoiceService.getInvoiceById(invoice.id, executor: txn);
        if (current == null || current.isDraft || current.status == 'declined') {
          continue;
        }
        final amountPaid = current.outstandingBalance;
        if (amountPaid <= InvoiceCalculator.moneyEpsilon) continue;
        await recordInTransaction(txn,
            invoice: current,
            amountPaid: amountPaid,
            datePaid: datePaid,
            paymentMethod: paymentMethod,
            notes: notes);
        count++;
      }
    });
    AppLogger.d(_tag, 'Batch payment: $count invoice(s) marked as paid.');
    return count;
  }

  // ─────────────────────────────────────────────
  // Apply one payment split across multiple invoices (e.g. FIFO-allocated
  // against a customer's oldest open invoices). Amounts are decided by the
  // caller; this only persists them, one InvoicePayment per invoice with a
  // positive amount, snapshotting previouslyPaid/balanceAfter per invoice
  // the same way addPayment does.
  static Future<List<InvoicePayment>> applyPaymentAcrossInvoices({
    required List<({Invoice invoice, double amount})> allocations,
    required DateTime datePaid,
    String? paymentMethod,
    String? notes,
  }) async {
    final db = await _dbHelper.database;
    final saved = <InvoicePayment>[];
    await db.transaction((txn) async {
      for (final a in allocations) {
        final invoice = a.invoice;
        final amountPaid = a.amount;
        if (amountPaid <= InvoiceCalculator.moneyEpsilon) continue;

        final payment = await recordInTransaction(txn,
            invoice: invoice,
            amountPaid: amountPaid,
            datePaid: datePaid,
            paymentMethod: paymentMethod,
            notes: notes);
        saved.add(payment);
      }
    });
    AppLogger.d(_tag, 'Applied payment across ${saved.length} invoice(s).');
    return saved;
  }

  // ─────────────────────────────────────────────
  // Fetch all payments for an invoice, oldest first
  static Future<List<InvoicePayment>> getPaymentsForInvoice(String invoiceId,
      {DatabaseExecutor? executor}) async {
    final db = executor ?? await _dbHelper.database;
    final rows = await db.query(
      'invoice_payments',
      where: 'invoice_id = ?',
      whereArgs: [invoiceId],
      orderBy: 'date_paid ASC, rowid ASC',
    );
    return rows.map(InvoicePayment.fromMap).toList();
  }

  // ─────────────────────────────────────────────
  // Aggregate: total amount paid for an invoice
  static Future<double> getTotalPaidForInvoice(String invoiceId,
      {DatabaseExecutor? executor}) async {
    final db = executor ?? await _dbHelper.database;
    final result = await db.rawQuery(
      'SELECT COALESCE(SUM(amount_paid), 0.0) AS total FROM invoice_payments WHERE invoice_id = ?',
      [invoiceId],
    );
    return (result.first['total'] as num).toDouble();
  }

  // ─────────────────────────────────────────────
  // Batch fetch: map of invoiceId → totalPaid for a list of invoice IDs.
  // Used by the list view to avoid N+1 queries.
  static Future<Map<String, double>> getTotalPaidBatch(
      List<String> invoiceIds) async {
    if (invoiceIds.isEmpty) return {};
    final db = await _dbHelper.database;
    final rows = await queryInChunks(
      invoiceIds,
      (chunk, placeholders) => db.rawQuery(
        'SELECT invoice_id, COALESCE(SUM(amount_paid), 0.0) AS total '
        'FROM invoice_payments '
        'WHERE invoice_id IN ($placeholders) '
        'GROUP BY invoice_id',
        chunk,
      ),
    );
    return {
      for (final row in rows)
        row['invoice_id'] as String: (row['total'] as num).toDouble()
    };
  }

  /// Closes the whole remaining balance of [invoice] as bad debt: one
  /// [badDebtPaymentMethod] row, [reason] in its notes. Not money received —
  /// reports leave it out of every collected figure. Refused on a draft,
  /// a declined invoice or one with nothing outstanding.
  static Future<InvoicePayment> writeOff({
    required Invoice invoice,
    required DateTime date,
    String? reason,
  }) async {
    if (invoice.status == 'declined') {
      throw StateError('Declined ${invoice.id} cannot be written off');
    }
    final outstanding = InvoiceCalculator.outstanding(
        total: invoice.total, paid: await getTotalPaidForInvoice(invoice.id));
    if (outstanding <= InvoiceCalculator.moneyEpsilon) {
      throw StateError('${invoice.id} has no balance to write off');
    }
    final trimmed = reason?.trim() ?? '';
    return addPayment(
      invoice: invoice,
      amountPaid: outstanding,
      datePaid: date,
      paymentMethod: badDebtPaymentMethod,
      notes: trimmed.isEmpty ? null : trimmed,
    );
  }

  // ─────────────────────────────────────────────
  // Delete a single payment (admin action — hard delete)
  static Future<void> deletePayment(String paymentId) async {
    final db = await _dbHelper.database;
    await db
        .delete('invoice_payments', where: 'id = ?', whereArgs: [paymentId]);
    AppLogger.d(_tag, 'Payment deleted: $paymentId');
  }

  // ─────────────────────────────────────────────
  // Reporting: all payments in a date range
  static Future<List<InvoicePayment>> getAllPaymentsBetween(
      DateTime from, DateTime to) async {
    final db = await _dbHelper.database;
    final rows = await db.query(
      'invoice_payments',
      where: 'date_paid >= ? AND date_paid <= ?',
      whereArgs: [
        AppDate.dateKey(from),
        AppDate.dateKey(to),
      ],
      orderBy: 'date_paid ASC',
    );
    return rows.map(InvoicePayment.fromMap).toList();
  }

  // Reporting: total tax collected in a date range
  static Future<double> getTaxPaidBetween(DateTime from, DateTime to) async {
    final db = await _dbHelper.database;
    final result = await db.rawQuery(
      'SELECT COALESCE(SUM(tax_amount_paid), 0.0) AS total '
      'FROM invoice_payments '
      'WHERE date_paid >= ? AND date_paid <= ?',
      [
        AppDate.dateKey(from),
        AppDate.dateKey(to),
      ],
    );
    return (result.first['total'] as num).toDouble();
  }
}
