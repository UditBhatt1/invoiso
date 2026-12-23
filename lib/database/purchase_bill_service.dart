import 'package:uuid/uuid.dart';

import 'package:sqflite/sqflite.dart';
import 'package:invoiso/utils/app_date.dart';
import 'package:invoiso/domain/invoice_calculator.dart';
import 'package:invoiso/models/purchase_bill.dart';
import 'package:invoiso/models/purchase_bill_item.dart';
import 'package:invoiso/models/stock_transaction.dart';
import 'package:invoiso/models/supplier_payment.dart';
import 'database_helper.dart';

class PurchaseBillService {
  static final dbHelper = DatabaseHelper();

  // ─────────────────────────────────────────────
  // Insert Purchase Bill + Items + Stock Addition (transactional)
  static Future<void> insertPurchaseBill(PurchaseBill bill) async {
    final db = await dbHelper.database;
    await db.transaction((txn) async {
      await txn.insert('purchase_bills', {
        'id': bill.id,
        'supplier_id': bill.supplierId,
        'supplier_name': bill.supplierName,
        'bill_number': bill.billNumber,
        'bill_date': bill.billDate.toIso8601String(),
        'notes': bill.notes,
        'attachment_path': bill.attachmentPath,
        'subtotal': bill.subtotal,
        'tax_amount': bill.tax,
        'total_amount': bill.total,
        'created_at': DateTime.now().toIso8601String(),
        'is_draft': bill.isDraft ? 1 : 0,
        'supplier_gstin': bill.supplierGstin,
        'due_date': bill.dueDate?.toIso8601String(),
        'reverse_charge': bill.reverseCharge ? 1 : 0,
      });

      for (var item in bill.items) {
        await txn.insert('purchase_bill_items', {
          'bill_id': bill.id,
          ...item.toMap(),
        });
      }
      if (bill.isDraft) return;
      for (final item in bill.items) {
        await _applyPurchase(txn, item, bill);
      }
      await _refreshPurchaseInfo(txn, _productIds(bill.items));
    });
  }

  static Future<void> updatePurchaseBill(PurchaseBill bill) async {
    final db = await dbHelper.database;

    await db.transaction((txn) async {
      final oldItems = await txn.query(
        'purchase_bill_items',
        where: 'bill_id = ?',
        whereArgs: [bill.id],
      );
      final oldRow = await txn.query('purchase_bills',
          columns: ['is_draft'],
          where: 'id = ? AND deleted_at IS NULL',
          whereArgs: [bill.id]);
      if (oldRow.isEmpty) throw StateError('Purchase bill is unavailable.');
      final wasDraft = oldRow.first['is_draft'] == 1;
      if (!wasDraft && bill.isDraft) {
        throw StateError('A final purchase bill cannot be saved as a draft.');
      }

      final payments = await txn.rawQuery(
        'SELECT COALESCE(SUM(amount_paid), 0) AS paid FROM supplier_payments WHERE bill_id = ?',
        [bill.id],
      );
      final paid = (payments.single['paid'] as num).toDouble();
      if (paid - bill.total > InvoiceCalculator.moneyEpsilon) {
        throw StateError('The edited total is below the amount already paid.');
      }

      await txn.update(
        'purchase_bills',
        {
          'supplier_id': bill.supplierId,
          'supplier_name': bill.supplierName,
          'bill_number': bill.billNumber,
          'bill_date': bill.billDate.toIso8601String(),
          'notes': bill.notes,
          'attachment_path': bill.attachmentPath,
          'subtotal': bill.subtotal,
          'tax_amount': bill.tax,
          'total_amount': bill.total,
          'is_draft': bill.isDraft ? 1 : 0,
          'supplier_gstin': bill.supplierGstin,
          'due_date': bill.dueDate?.toIso8601String(),
          'reverse_charge': bill.reverseCharge ? 1 : 0,
        },
        where: 'id = ?',
        whereArgs: [bill.id],
      );

      await txn.delete(
        'purchase_bill_items',
        where: 'bill_id = ?',
        whereArgs: [bill.id],
      );

      for (var item in bill.items) {
        await txn.insert('purchase_bill_items', {
          'bill_id': bill.id,
          ...item.toMap(),
        });
      }
      // Keep the original ledger entries and append compensating movements.
      if (!wasDraft) {
        for (final item in oldItems) {
          await _moveStock(
            txn,
            productId: item['product_id'] as String?,
            quantityChange: -(item['quantity'] as num).toDouble(),
            billId: bill.id,
            date: bill.billDate,
            transactionType: 'adjustment',
            notes: 'bill update reversal',
          );
        }
      }
      if (!bill.isDraft) {
        for (final item in bill.items) {
          await _applyPurchase(txn, item, bill);
        }
      }
      await _refreshPurchaseInfo(txn, {
        ...oldItems.map((r) => r['product_id'] as String?).whereType<String>(),
        ..._productIds(bill.items),
      });
    });
  }

  static Future<void> _applyPurchase(
      Transaction txn, PurchaseBillItem item, PurchaseBill bill,
      {String? notes}) {
    return _moveStock(
      txn,
      productId: item.productId,
      quantityChange: item.quantity,
      billId: bill.id,
      date: bill.billDate,
      transactionType: 'purchase',
      unitCost: item.netCostPerUnit,
      notes: notes,
    );
  }

  static Set<String> _productIds(List<PurchaseBillItem> items) =>
      items.map((i) => i.productId).whereType<String>().toSet();

  // Sets each product's purchase price / last purchase date from its latest
  // remaining final, non-deleted bill line, so deleting or editing a bill
  // never leaves a stale cost behind. No such line left → the price is kept
  // (it may have been entered by hand) and only the date is cleared.
  static Future<void> _refreshPurchaseInfo(
      Transaction db, Set<String> productIds) async {
    for (final productId in productIds) {
      final rows = await db.rawQuery(
        'SELECT pbi.*, pb.bill_date AS bill_date FROM purchase_bill_items pbi '
        'JOIN purchase_bills pb ON pb.id = pbi.bill_id '
        'WHERE pbi.product_id = ? AND pb.deleted_at IS NULL '
        'AND COALESCE(pb.is_draft, 0) = 0 '
        'ORDER BY pb.bill_date DESC, pb.created_at DESC, pbi.rowid DESC '
        'LIMIT 1',
        [productId],
      );
      if (rows.isEmpty) {
        await db.update('products', {'last_purchase_date': null},
            where: 'id = ?', whereArgs: [productId]);
        continue;
      }
      await db.update(
        'products',
        {
          'purchase_price': PurchaseBillItem.fromMap(rows.first).netCostPerUnit,
          'last_purchase_date': rows.first['bill_date'],
        },
        where: 'id = ?',
        whereArgs: [productId],
      );
    }
  }

  static Future<void> _moveStock(
    Transaction txn, {
    required String? productId,
    required double quantityChange,
    required String billId,
    required DateTime date,
    required String transactionType,
    double? unitCost,
    String? notes,
  }) async {
    if (productId == null) return;
    final rows = await txn.query('products',
        columns: ['stock'],
        where: 'id = ? AND COALESCE(unlimited_stock, 0) = 0',
        whereArgs: [productId]);
    if (rows.isEmpty) return;

    // The stock counter uses whole units, while the ledger retains precision.
    final stockBefore = (rows.single['stock'] as int?) ?? 0;
    final stockAfter = stockBefore + quantityChange.round();
    await txn.update('products', {'stock': stockAfter},
        where: 'id = ?', whereArgs: [productId]);
    final movement = StockTransaction(
      id: const Uuid().v4(),
      productId: productId,
      transactionType: transactionType,
      referenceId: billId,
      quantityChange: quantityChange,
      stockBefore: stockBefore.toDouble(),
      stockAfter: stockAfter.toDouble(),
      unitCost: unitCost,
      transactionDate: date,
      notes: notes,
    );
    await txn.insert('stock_transactions', movement.toMap());
  }

  // ─────────────────────────────────────────────
  // Fetch Purchase Bill with Items + Payments
  static Future<PurchaseBill?> getPurchaseBillById(String id) async {
    return _getPurchaseBillById(await dbHelper.database, id);
  }

  static Future<PurchaseBill?> _getPurchaseBillById(
      DatabaseExecutor db, String id) async {
    final maps = await db.query(
      'purchase_bills',
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [id],
    );
    if (maps.isEmpty) return null;
    final list = await _buildPurchaseBillList(db, maps);
    return list.isEmpty ? null : list.first;
  }

  static Future<List<PurchaseBill>> getAllPurchaseBills() async {
    final db = await dbHelper.database;
    final maps = await db.query(
      'purchase_bills',
      where: 'deleted_at IS NULL',
      orderBy: 'id DESC',
    );
    return _buildPurchaseBillList(db, maps);
  }

  /// Non-deleted bills dated [from]–[to] (whole days), for the reports.
  static Future<List<PurchaseBill>> getPurchaseBillsInRange(
      DateTime from, DateTime to) async {
    final db = await dbHelper.database;
    final maps = await db.query(
      'purchase_bills',
      where: 'deleted_at IS NULL AND bill_date >= ? AND bill_date <= ?',
      whereArgs: [AppDate.dateKeyStart(from), AppDate.dateKeyEnd(to)],
      orderBy: 'bill_date ASC, id ASC',
    );
    return _buildPurchaseBillList(db, maps);
  }

  // ─────────────────────────────────────────────
  // Paginated Purchase Bill Fetching (DB-level)
  static Future<List<PurchaseBill>> getPurchaseBillsPaginated({
    int page = 0,
    int pageSize = 50,
    String searchQuery = '',
    String orderBy = 'bill_date',
    bool orderAscending = false,
  }) async {
    final db = await dbHelper.database;

    final whereParts = <String>['deleted_at IS NULL'];
    final whereArgs = <dynamic>[];

    if (searchQuery.isNotEmpty) {
      whereParts
          .add('(supplier_name LIKE ? OR bill_number LIKE ? OR id LIKE ?)');
      whereArgs.addAll(
          ['%$searchQuery%', '%$searchQuery%', '%$searchQuery%']);
    }

    final order = orderAscending ? 'ASC' : 'DESC';
    final orderClause = switch (orderBy) {
      'supplier_name' => 'supplier_name COLLATE NOCASE $order, id DESC',
      'total_amount' => 'total_amount $order, id DESC',
      _ => 'bill_date $order, id DESC',
    };

    final maps = await db.query(
      'purchase_bills',
      where: whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: orderClause,
      limit: pageSize,
      offset: page * pageSize,
    );

    return _buildPurchaseBillList(db, maps);
  }

  static Future<int> getPurchaseBillCount({String searchQuery = ''}) async {
    final db = await dbHelper.database;

    final whereParts = <String>['deleted_at IS NULL'];
    final whereArgs = <dynamic>[];

    if (searchQuery.isNotEmpty) {
      whereParts
          .add('(supplier_name LIKE ? OR bill_number LIKE ? OR id LIKE ?)');
      whereArgs.addAll(
          ['%$searchQuery%', '%$searchQuery%', '%$searchQuery%']);
    }

    final result = await db.rawQuery(
      'SELECT COUNT(*) FROM purchase_bills WHERE ${whereParts.join(' AND ')}',
      whereArgs.isEmpty ? null : whereArgs,
    );
    return (result.first.values.first as int?) ?? 0;
  }

  // ─────────────────────────────────────────────
  // Soft Delete — reverses stock and writes a compensating reversal row to
  // stock_transactions rather than mutating/deleting the original rows (D6).
  static Future<void> softDeletePurchaseBill(String id) async {
    final db = await dbHelper.database;
    await db.transaction((txn) async {
      final bill = await _getPurchaseBillById(txn, id);
      if (bill == null) return;
      final now = DateTime.now();
      await txn.update('purchase_bills', {'deleted_at': now.toIso8601String()},
          where: 'id = ?', whereArgs: [id]);

      if (bill.isDraft) return;
      for (final item in bill.items) {
        await _moveStock(
          txn,
          productId: item.productId,
          quantityChange: -item.quantity,
          billId: id,
          date: now,
          transactionType: 'adjustment',
          notes: 'bill soft-delete reversal',
        );
      }
      await _refreshPurchaseInfo(txn, _productIds(bill.items));
    });
  }

  // Restore re-applies the stock that soft-delete reversed.
  static Future<void> restorePurchaseBill(String id) async {
    final db = await dbHelper.database;
    await db.transaction((txn) async {
      final changed = await txn.update(
        'purchase_bills',
        {'deleted_at': null},
        where: 'id = ? AND deleted_at IS NOT NULL',
        whereArgs: [id],
      );
      if (changed == 0) return;

      final bill = await _getPurchaseBillById(txn, id);
      if (bill == null || bill.isDraft) return;
      for (final item in bill.items) {
        await _applyPurchase(txn, item, bill, notes: 'bill restore');
      }
      await _refreshPurchaseInfo(txn, _productIds(bill.items));
    });
  }

  static Future<List<PurchaseBill>> getDeletedPurchaseBills() async {
    final db = await dbHelper.database;
    final maps = await db.query(
      'purchase_bills',
      where: 'deleted_at IS NOT NULL',
      orderBy: 'deleted_at DESC',
    );
    return _buildPurchaseBillList(db, maps);
  }

  // ─────────────────────────────────────────────
  // Private helper: build PurchaseBill list from raw DB rows.
  // Items and payments are batch-loaded in single queries (no N+1).
  static Future<List<PurchaseBill>> _buildPurchaseBillList(
    DatabaseExecutor db,
    List<Map<String, dynamic>> billMaps,
  ) async {
    if (billMaps.isEmpty) return [];

    final ids = billMaps.map((m) => m['id'] as String).toList();
    final placeholders = List.filled(ids.length, '?').join(',');

    final itemRows = await db.rawQuery(
      'SELECT * FROM purchase_bill_items WHERE bill_id IN ($placeholders) '
      'ORDER BY bill_id, rowid ASC',
      ids,
    );
    final itemsByBill = <String, List<PurchaseBillItem>>{};
    for (final row in itemRows) {
      final billId = row['bill_id'] as String;
      itemsByBill
          .putIfAbsent(billId, () => [])
          .add(PurchaseBillItem.fromMap(row));
    }

    final paymentRows = await db.rawQuery(
      'SELECT * FROM supplier_payments WHERE bill_id IN ($placeholders) '
      'ORDER BY bill_id, date_paid ASC, rowid ASC',
      ids,
    );
    final paymentsByBill = <String, List<SupplierPayment>>{};
    for (final row in paymentRows) {
      final billId = row['bill_id'] as String;
      paymentsByBill
          .putIfAbsent(billId, () => [])
          .add(SupplierPayment.fromMap(row));
    }

    return billMaps.map((map) {
      final id = map['id'] as String;
      return PurchaseBill(
        id: id,
        supplierId: map['supplier_id'] as String?,
        supplierName: map['supplier_name'] as String? ?? '',
        billNumber: map['bill_number'] as String?,
        billDate: DateTime.tryParse(map['bill_date'] as String? ?? '') ??
            DateTime.now(),
        notes: map['notes'] as String?,
        attachmentPath: map['attachment_path'] as String?,
        items: itemsByBill[id] ?? [],
        payments: paymentsByBill[id] ?? [],
        createdAt: map['created_at'] != null
            ? DateTime.tryParse(map['created_at'] as String)
            : null,
        isDraft: (map['is_draft'] as int? ?? 0) == 1,
        supplierGstin: map['supplier_gstin'] as String? ?? '',
        dueDate: map['due_date'] != null
            ? DateTime.tryParse(map['due_date'] as String)
            : null,
        reverseCharge: (map['reverse_charge'] as int? ?? 0) == 1,
      );
    }).toList();
  }
}
