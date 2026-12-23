import 'package:invoiso/widgets/responsive_list_layout.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/domain/invoice_calculator.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_payment.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/services/payment_receipt_service.dart';
import 'package:invoiso/utils/app_date.dart';
import 'package:invoiso/utils/formatters.dart';

const paymentMethods = [
  'Cash',
  'UPI',
  'Card',
  'Bank Transfer',
  'Check',
  'Online',
  'Other'
];

String paymentMethodLabel(AppLocalizations l10n, String method) {
  switch (method) {
    case 'Cash':
      return l10n.paymentMethodCash;
    case 'UPI':
      return l10n.paymentMethodUpi;
    case 'Card':
      return l10n.paymentMethodCard;
    case 'Bank Transfer':
      return l10n.paymentMethodBankTransfer;
    case 'Check':
      return l10n.paymentMethodCheck;
    case 'Online':
      return l10n.paymentMethodOnline;
    case badDebtPaymentMethod:
      return l10n.paymentWrittenOffLabel;
    default:
      return l10n.paymentMethodOther;
  }
}

class ApplyPaymentDialog extends ConsumerStatefulWidget {
  final Invoice invoice;
  final VoidCallback onPaymentRecorded;

  const ApplyPaymentDialog({
    super.key,
    required this.invoice,
    required this.onPaymentRecorded,
  });

  @override
  ConsumerState<ApplyPaymentDialog> createState() => _ApplyPaymentDialogState();
}

class _ApplyPaymentDialogState extends ConsumerState<ApplyPaymentDialog> {
  // Declined invoices: history only — no new payments, no deletes.
  bool get _readOnly => widget.invoice.status == 'declined';
  final _amountController = TextEditingController();
  final _notesController = TextEditingController();
  final _formKey = GlobalKey<FormState>();

  DateTime _selectedDate = DateTime.now();
  String? _selectedMethod;
  bool _isSaving = false;
  ({String id, double amount, DateTime date, String? method, String? notes})? _pendingPayment;
  bool _isLoadingPayments = true;
  List<InvoicePayment> _payments = [];

  static const _methods = paymentMethods;

  @override
  void initState() {
    super.initState();
    _loadPayments();
  }

  @override
  void dispose() {
    _amountController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  Future<void> _loadPayments() async {
    final payments = await ref
        .read(paymentRepositoryProvider)
        .getPaymentsForInvoice(widget.invoice.id);
    if (mounted) {
      setState(() {
        _payments = payments;
        _isLoadingPayments = false;
        _amountController.text = _outstanding.toStringAsFixed(2);
      });
    }
  }

  double get _totalPaid =>
      _payments.fold(0.0, (s, p) => p.isWriteOff ? s : s + p.amountPaid);
  double get _writtenOff =>
      _payments.fold(0.0, (s, p) => p.isWriteOff ? s + p.amountPaid : s);
  double get _outstanding => InvoiceCalculator.outstanding(
      total: widget.invoice.total, paid: _totalPaid + _writtenOff);
  double get _enteredAmount =>
      double.tryParse(_amountController.text.trim()) ?? 0.0;
  double get _taxOnEnteredAmount {
    if (widget.invoice.total <= 0) return 0.0;
    return _enteredAmount * (widget.invoice.tax / widget.invoice.total);
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(2000),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked != null) setState(() => _selectedDate = picked);
  }

  Future<void> _savePayment() async {
    if (_isSaving || !_formKey.currentState!.validate()) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _isSaving = true);
    try {
      final notes = _notesController.text.trim();
      final savedNotes = notes.isEmpty ? null : notes;
      final existing = _pendingPayment;
      final operation = existing != null && existing.amount == _enteredAmount &&
              existing.date == _selectedDate && existing.method == _selectedMethod &&
              existing.notes == savedNotes
          ? existing
          : (id: const Uuid().v4(), amount: _enteredAmount, date: _selectedDate,
              method: _selectedMethod, notes: savedNotes);
      _pendingPayment = operation;
      await ref.read(paymentRepositoryProvider).addPayment(
            invoice: widget.invoice,
            amountPaid: operation.amount,
            datePaid: operation.date,
            paymentMethod: operation.method,
            notes: operation.notes,
            operationId: operation.id,
          );
      _pendingPayment = null;
      widget.onPaymentRecorded();
      await _loadPayments();
      _notesController.clear();

      if (mounted) {
        setState(() => _isSaving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_outstanding <= InvoiceCalculator.moneyEpsilon
                ? l10n.paymentDialogFullyPaidExclaimMessage
                : l10n.paymentDialogRecordedMessage(
                    widget.invoice.currencySymbol,
                    AmountFormat.money(_outstanding))),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSaving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content:
                  Text(l10n.paymentDialogRecordFailedMessage(e.toString())),
              backgroundColor: Colors.red),
        );
      }
    }
  }

  Future<void> _deletePayment(InvoicePayment payment) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        title: Text(l10n.paymentDialogDeleteTitle),
        content:
            Text(l10n.paymentDialogDeleteConfirmBody(payment.receiptNumber)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l10n.actionCancel)),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(l10n.actionDelete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await ref.read(paymentRepositoryProvider).deletePayment(payment.id);
    widget.onPaymentRecorded();
    await _loadPayments();
  }

  static const _writeOffColor = Color(0xFFEA580C);

  /// Closes the remaining balance as bad debt after a confirm with date and
  /// optional reason.
  Future<void> _writeOff() async {
    final l10n = AppLocalizations.of(context)!;
    final amount =
        '${widget.invoice.currencySymbol} ${AmountFormat.money(_outstanding)}';
    var date = DateTime.now();
    var reason = '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          scrollable: true,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          title: Text(l10n.paymentWriteOffTitle),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l10n.paymentWriteOffBody(amount)),
                const SizedBox(height: 16),
                InkWell(
                  onTap: () async {
                    final picked = await showDatePicker(
                      context: ctx,
                      initialDate: date,
                      firstDate: DateTime(2000),
                      lastDate: DateTime.now(),
                    );
                    if (picked != null) setDialogState(() => date = picked);
                  },
                  child: InputDecorator(
                    decoration: InputDecoration(
                      labelText: l10n.invoiceMgmtColDate,
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8)),
                      suffixIcon: const Icon(Icons.calendar_today, size: 18),
                    ),
                    child: Text(AppDate.format(date)),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  decoration: InputDecoration(
                    labelText: l10n.paymentWriteOffReasonLabel,
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                  maxLines: 2,
                  onChanged: (v) => reason = v,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.actionCancel)),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: TextButton.styleFrom(foregroundColor: _writeOffColor),
              child: Text(l10n.paymentWriteOffAction),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _isSaving = true);
    try {
      await ref
          .read(paymentRepositoryProvider)
          .writeOff(invoice: widget.invoice, date: date, reason: reason);
      widget.onPaymentRecorded();
      await _loadPayments();
      if (mounted) {
        setState(() => _isSaving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(l10n.paymentWriteOffDoneMessage),
            backgroundColor: _writeOffColor));
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSaving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(l10n.paymentDialogRecordFailedMessage(e.toString())),
            backgroundColor: Colors.red));
      }
    }
  }

  /// Deletes the write-off row: its amount is outstanding again.
  Future<void> _cancelWriteOff(InvoicePayment writeOff) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        title: Text(l10n.paymentCancelWriteOffAction),
        content: Text(l10n.paymentCancelWriteOffBody(
            '${widget.invoice.currencySymbol} ${AmountFormat.money(writeOff.amountPaid)}')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l10n.actionClose)),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: _writeOffColor),
            child: Text(l10n.paymentCancelWriteOffAction),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(paymentRepositoryProvider).deletePayment(writeOff.id);
    widget.onPaymentRecorded();
    await _loadPayments();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    final sym = widget.invoice.currencySymbol;

    final compact = MediaQuery.sizeOf(context).width < 680;
    return PaymentDialogLayout(
      compact: compact,
      maxWidth: 700,
      header: Container(
        padding: const EdgeInsets.fromLTRB(20, 18, 12, 18),
        decoration: BoxDecoration(
          color: theme.appBarTheme.backgroundColor ?? theme.primaryColor,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(16),
            topRight: Radius.circular(16),
          ),
        ),
        child: Row(
          children: [
            const Icon(Icons.payments_outlined, color: Colors.white, size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                      _readOnly
                          ? l10n.paymentDialogHistoryTitle
                          : l10n.actionRecordPayment,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold)),
                  Text(
                    l10n.paymentDialogInvoiceRefLabel(
                        widget.invoice.invoiceNumber ?? widget.invoice.id,
                        widget.invoice.customer.name),
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white),
              onPressed: () => Navigator.pop(context),
            ),
          ],
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Summary cards
            ResponsiveFormFields(
              stack: compact,
              fields: [
                PaymentSummaryCard(
                  label: l10n.paymentDialogInvoiceTotalLabel,
                  value: '$sym ${AmountFormat.money(widget.invoice.total)}',
                  color: Colors.blue,
                ),
                PaymentSummaryCard(
                  label: l10n.paymentDialogAmountPaidLabel,
                  value: '$sym ${AmountFormat.money(_totalPaid)}',
                  color: Colors.green,
                ),
                if (_writtenOff > InvoiceCalculator.moneyEpsilon) ...[
                  PaymentSummaryCard(
                    label: l10n.paymentWrittenOffLabel,
                    value: '$sym ${AmountFormat.money(_writtenOff)}',
                    color: _writeOffColor,
                  ),
                ],
                PaymentSummaryCard(
                  label: l10n.dashboardOutstandingLabel,
                  value: '$sym ${AmountFormat.money(_outstanding)}',
                  color: _outstanding <= InvoiceCalculator.moneyEpsilon
                      ? Colors.green
                      : Colors.orange,
                ),
              ],
            ),

            const SizedBox(height: 20),

            Text(l10n.paymentDialogHistoryTitle,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
            const SizedBox(height: 8),

            if (_isLoadingPayments)
              const Center(
                  child: Padding(
                padding: EdgeInsets.all(16),
                child: CircularProgressIndicator(strokeWidth: 2),
              ))
            else if (_payments.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 14),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant),
                ),
                child: Center(
                  child: Text(l10n.paymentDialogNoPaymentsMessage,
                      style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                ),
              )
            else
              _buildPaymentHistoryTable(sym, l10n, compact: compact),

            // Paid-in-full (or written-off) banner
            if (!_readOnly &&
                !_isLoadingPayments &&
                _outstanding <= InvoiceCalculator.moneyEpsilon) ...[
              const SizedBox(height: 16),
              Builder(builder: (_) {
                final writtenOff = _writtenOff > InvoiceCalculator.moneyEpsilon;
                final color = writtenOff ? _writeOffColor : Colors.green;
                return Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: color.withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(writtenOff ? Icons.money_off : Icons.check_circle,
                          color: color, size: 20),
                      const SizedBox(width: 8),
                      Flexible(
                          child: Text(
                              !writtenOff
                                  ? l10n.paymentDialogFullyPaidBannerLabel
                                  : _totalPaid > InvoiceCalculator.moneyEpsilon
                                      ? l10n.paymentPartlyWrittenOffLabel
                                      : l10n.paymentWrittenOffLabel,
                              style: TextStyle(
                                  color: color, fontWeight: FontWeight.w600))),
                    ],
                  ),
                );
              }),
            ],

            // New payment form (only if outstanding > 0)
            if (!_readOnly &&
                !_isLoadingPayments &&
                _outstanding > InvoiceCalculator.moneyEpsilon) ...[
              const SizedBox(height: 20),
              const Divider(),
              const SizedBox(height: 12),
              Text(l10n.paymentDialogNewPaymentTitle,
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onSurface)),
              const SizedBox(height: 12),
              Form(
                key: _formKey,
                child: Column(
                  children: [
                    ResponsiveFormFields(
                      stack: compact,
                      fields: [
                        TextFormField(
                          controller: _amountController,
                          decoration: InputDecoration(
                            labelText: l10n.paymentDialogAmountFieldLabel(sym),
                            border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8)),
                            helperText: l10n.paymentDialogMaxHelperText(
                                sym, AmountFormat.money(_outstanding)),
                          ),
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          onChanged: (_) => setState(() {}),
                          validator: (v) {
                            final n = double.tryParse(v?.trim() ?? '');
                            if (n == null || n <= 0) {
                              return l10n.paymentDialogInvalidAmountError;
                            }
                            if (n >
                                _outstanding + InvoiceCalculator.moneyEpsilon) {
                              return l10n.paymentDialogExceedsOutstandingError;
                            }
                            return null;
                          },
                        ),
                        InkWell(
                          onTap: _pickDate,
                          child: InputDecorator(
                            decoration: InputDecoration(
                              labelText: l10n.invoiceMgmtColDate,
                              border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8)),
                              suffixIcon:
                                  const Icon(Icons.calendar_today, size: 18),
                            ),
                            child: Text(
                              '${_selectedDate.year}-'
                              '${_selectedDate.month.toString().padLeft(2, '0')}-'
                              '${_selectedDate.day.toString().padLeft(2, '0')}',
                              style: const TextStyle(fontSize: 16),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ResponsiveFormFields(
                      stack: compact,
                      fields: [
                        DropdownButtonFormField<String>(
                          isExpanded: true,
                          value: _selectedMethod,
                          decoration: InputDecoration(
                            labelText: l10n.paymentDialogMethodFieldLabel,
                            border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8)),
                          ),
                          hint: Text(l10n.paymentDialogSelectMethodHint),
                          items: _methods
                              .map((m) => DropdownMenuItem(
                                  value: m,
                                  child: Text(paymentMethodLabel(l10n, m))))
                              .toList(),
                          onChanged: (v) => setState(() => _selectedMethod = v),
                        ),
                        InputDecorator(
                          decoration: InputDecoration(
                            labelText: l10n.paymentDialogTaxCoveredLabel,
                            border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8)),
                            fillColor: Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                            filled: true,
                            helperText: l10n.paymentDialogAutoCalculatedHelper,
                          ),
                          child: Text(
                            '$sym ${AmountFormat.money(_taxOnEnteredAmount)}',
                            style: TextStyle(
                                fontSize: 16,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: _notesController,
                      decoration: InputDecoration(
                        labelText: l10n.paymentDialogNotesFieldLabel,
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8)),
                        hintText: l10n.paymentDialogNotesHint,
                      ),
                      maxLines: 2,
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      footer: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 4,
          children: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.actionClose),
            ),
            if (!_readOnly &&
                !_isLoadingPayments &&
                _outstanding > InvoiceCalculator.moneyEpsilon) ...[
              OutlinedButton.icon(
                onPressed: _isSaving ? null : _writeOff,
                style: OutlinedButton.styleFrom(
                  foregroundColor: _writeOffColor,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                icon: const Icon(Icons.money_off, size: 18),
                label: Text(l10n.paymentWriteOffAction),
              ),
              ElevatedButton.icon(
                onPressed: _isSaving ? null : _savePayment,
                style: ElevatedButton.styleFrom(
                  backgroundColor: theme.primaryColor,
                  foregroundColor: Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                icon: _isSaving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            color: Colors.white, strokeWidth: 2))
                    : const Icon(Icons.check, size: 18),
                label: Text(_isSaving
                    ? l10n.createInvoiceSavingEllipsisLabel
                    : l10n.actionRecordPayment),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPaymentHistoryTable(String sym, AppLocalizations l10n,
      {required bool compact}) {
    if (compact) {
      return Column(
        children: [
          for (final payment in _payments)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(payment.receiptNumber),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(AppDate.format(payment.datePaid)),
                  Text('$sym ${AmountFormat.money(payment.amountPaid)}'),
                  if (!payment.isWriteOff)
                    Text('${l10n.paymentDialogTaxCoveredLabel} '
                        '$sym ${AmountFormat.money(payment.taxAmountPaid)}'),
                  if (payment.paymentMethod case final method?)
                    Text(paymentMethodLabel(l10n, method)),
                  if ((payment.notes ?? '').isNotEmpty) Text(payment.notes!),
                ],
              ),
              trailing: _paymentActions(payment, l10n),
            ),
        ],
      );
    }
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(8),
                topRight: Radius.circular(8),
              ),
            ),
            child: Row(
              children: [
                SizedBox(
                    width: 130,
                    child: Text(l10n.paymentDialogReceiptColLabel,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600))),
                SizedBox(
                    width: 90,
                    child: Text(l10n.invoiceMgmtColDate,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600))),
                Expanded(
                    child: Text(l10n.labelAmount,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600))),
                Expanded(
                    child: Text(l10n.paymentDialogTaxCoveredLabel,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600))),
                SizedBox(
                    width: 100,
                    child: Text(l10n.paymentDialogMethodColLabel,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600))),
                const SizedBox(width: 72),
              ],
            ),
          ),
          ..._payments.map((p) => _buildPaymentRow(p, sym, l10n)),
        ],
      ),
    );
  }

  Widget _buildPaymentRow(
      InvoicePayment payment, String sym, AppLocalizations l10n) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        border: Border(
            top: BorderSide(
                color: Theme.of(context).colorScheme.outlineVariant)),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 130,
            child: Text(
              payment.receiptNumber,
              style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: Colors.indigo),
            ),
          ),
          SizedBox(
            width: 90,
            child: Text(
              AppDate.format(payment.datePaid),
              style: const TextStyle(fontSize: 13),
            ),
          ),
          Expanded(
            child: Text(
              '$sym ${AmountFormat.money(payment.amountPaid)}',
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: payment.isWriteOff ? _writeOffColor : Colors.green),
            ),
          ),
          Expanded(
            child: Text(
              payment.isWriteOff
                  ? '—'
                  : '$sym ${AmountFormat.money(payment.taxAmountPaid)}',
              style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
          SizedBox(
            width: 100,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  payment.paymentMethod == null
                      ? '—'
                      : paymentMethodLabel(l10n, payment.paymentMethod!),
                  style: TextStyle(
                      fontSize: 13,
                      color: payment.isWriteOff
                          ? _writeOffColor
                          : Theme.of(context).colorScheme.onSurfaceVariant),
                ),
                // Write-off reason.
                if (payment.isWriteOff && (payment.notes ?? '').isNotEmpty)
                  Text(
                    payment.notes!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 11,
                        fontStyle: FontStyle.italic,
                        color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
              ],
            ),
          ),
          SizedBox(width: 72, child: _paymentActions(payment, l10n)),
        ],
      ),
    );
  }

  Widget _paymentActions(InvoicePayment payment, AppLocalizations l10n) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // No receipt for a write-off — no money was received.
          if (!payment.isWriteOff)
            Tooltip(
              message: l10n.paymentDialogDownloadReceiptTooltip,
              child: InkWell(
                onTap: () => PaymentReceiptService.printOrDownload(
                    context, widget.invoice, payment),
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(Icons.download_outlined,
                      size: 17, color: Colors.indigo[400]),
                ),
              ),
            ),
          if (!_readOnly && payment.isWriteOff)
            Tooltip(
              message: l10n.paymentCancelWriteOffAction,
              child: InkWell(
                onTap: () => _cancelWriteOff(payment),
                borderRadius: BorderRadius.circular(4),
                child: const Padding(
                  padding: EdgeInsets.all(6),
                  child: Icon(Icons.undo, size: 17, color: _writeOffColor),
                ),
              ),
            )
          // Written off: cancel the write-off before touching payments.
          else if (!_readOnly && _writtenOff <= InvoiceCalculator.moneyEpsilon)
            Tooltip(
              message: l10n.paymentDialogDeletePaymentTooltip,
              child: InkWell(
                onTap: () => _deletePayment(payment),
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(Icons.delete_outline,
                      size: 17, color: Colors.red[400]),
                ),
              ),
            ),
        ],
      );
}

/// Lets the header, fields, and actions share the scroll area on phones.
class PaymentDialogLayout extends StatelessWidget {
  const PaymentDialogLayout({
    super.key,
    required this.compact,
    required this.maxWidth,
    required this.header,
    required this.body,
    required this.footer,
  });

  final bool compact;
  final double maxWidth;
  final Widget header;
  final Widget body;
  final Widget footer;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      insetPadding:
          EdgeInsets.symmetric(horizontal: compact ? 12 : 40, vertical: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: 720),
        child: compact
            ? SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [header, body, footer],
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  header,
                  Flexible(child: SingleChildScrollView(child: body)),
                  footer,
                ],
              ),
      ),
    );
  }
}

class PaymentSummaryCard extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const PaymentSummaryCard(
      {super.key,
      required this.label,
      required this.value,
      required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500)),
          const SizedBox(height: 4),
          Text(value,
              style: TextStyle(
                  fontSize: 15, fontWeight: FontWeight.bold, color: color)),
        ],
      ),
    );
  }
}
