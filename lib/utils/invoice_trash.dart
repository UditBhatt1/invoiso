import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/utils/error_handler.dart';

bool canTrashInvoice(User user, Invoice invoice) =>
    user.isAdmin() && (invoice.type != 'Credit Note' || invoice.isDraft);

Future<bool> confirmInvoiceTrash(
    BuildContext context, WidgetRef ref, User user, Invoice invoice) async {
  if (!canTrashInvoice(user, invoice)) return false;
  final l10n = AppLocalizations.of(context)!;
  final number = invoice.invoiceNumber ?? invoice.id;
  final isSale = invoice.type == 'Invoice' || invoice.type == 'Receipt';
  final invoices = ref.read(invoiceRepositoryProvider);
  try {
    if (isSale) {
      final notes = await ref
          .read(returnRepositoryProvider)
          .getNotesForInvoice(invoice.id);
      if (!context.mounted) return false;
      if (notes.isNotEmpty) {
        AppError.show(
          context,
          notes.every((note) => note.isDraft)
              ? l10n.invoiceMgmtHasDraftNotesMessage(number)
              : l10n.invoiceMgmtHasCreditNotesMessage(number),
        );
        return false;
      }
    }

    final confirmed = await AppError.confirm(
      context,
      title: l10n.invoiceMgmtMoveToTrashTitle,
      message: isSale && !invoice.isDraft && invoice.status != 'declined'
          ? '${l10n.invoiceMgmtMoveToTrashBody(number)}'
              '\n\n${l10n.invoiceMgmtTrashNoStockHint}'
          : l10n.invoiceMgmtMoveToTrashBody(number),
      confirmLabel: l10n.invoiceMgmtMoveToTrashTitle,
      confirmColor: Colors.orange,
    );
    if (!confirmed || !context.mounted) return false;

    await invoices.softDeleteInvoice(invoice.id);
    // SQLite also checks for linked notes when it writes the trash marker.
    if (await invoices.getInvoiceById(invoice.id) != null) {
      if (context.mounted) {
        AppError.show(context, l10n.invoiceMgmtHasCreditNotesMessage(number));
      }
      return false;
    }
    if (context.mounted) {
      AppError.showSuccess(context, l10n.invoiceMgmtMovedToTrashMessage);
    }
    return true;
  } catch (error) {
    if (context.mounted) {
      AppError.show(context, '${l10n.commonErrorTitle}: $error');
    }
    return false;
  }
}
