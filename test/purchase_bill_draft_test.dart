// Purchase bill drafts (inert: no stock / ledger / purchase price /
// supplier outstanding, no payments), trash restore re-applying stock, and
// product purchase info recomputed from the latest remaining final bill.
// Runs the real PurchaseBillService against an ffi sqflite file in a temp
// dir (path_provider's channel is mocked to point there).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/invoice_service.dart';
import 'package:invoiso/database/payment_service.dart';
import 'package:invoiso/database/product_service.dart';
import 'package:invoiso/database/purchase_bill_service.dart';
import 'package:invoiso/database/report_service.dart';
import 'package:invoiso/database/supplier_payment_service.dart';
import 'package:invoiso/database/supplier_service.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_item.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/models/purchase_bill.dart';
import 'package:invoiso/models/purchase_bill_item.dart';
import 'package:invoiso/models/supplier.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('invoiso_purchase_draft_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tmp.path);
  });

  tearDownAll(() async {
    await DatabaseHelper().close();
    tmp.deleteSync(recursive: true);
  });

  // Fresh DB file per test so stock never leaks between cases.
  var dbCounter = 0;
  setUp(() async {
    await DatabaseHelper()
        .switchToFile('purchase_draft_test_${dbCounter++}.db');
    await ProductService.insertProduct(Product(
      id: 'p1',
      name: 'Widget',
      description: '',
      price: 100,
      stock: 10,
      hsncode: '',
      tax_rate: 0,
      purchasePrice: 40,
    ));
    await SupplierService.insertSupplier(Supplier(id: 's1', name: 'Acme'));
  });

  PurchaseBill bill(String id,
          {double qty = 5,
          double cost = 50,
          bool draft = false,
          DateTime? date}) =>
      PurchaseBill(
        id: id,
        supplierId: 's1',
        supplierName: 'Acme',
        billDate: date ?? DateTime(2026, 1, 1),
        items: [
          PurchaseBillItem(
              productId: 'p1',
              productName: 'Widget',
              quantity: qty,
              costPerUnit: cost),
        ],
        isDraft: draft,
      );

  Future<Product> product() async => (await ProductService.getProductById('p1'))!;

  Future<int> ledgerRows() async {
    final db = await DatabaseHelper().database;
    return (await db.query('stock_transactions')).length;
  }

  Invoice sale(String id, Product product, double quantity, DateTime date) =>
      Invoice(
        id: id,
        customer: Customer(
          id: 'c1',
          name: 'Walk-in customer',
          email: '',
          phone: '',
          address: '',
          gstin: '',
        ),
        items: [InvoiceItem(product: product, quantity: quantity)],
        date: date,
        type: 'Invoice',
      );

  test('purchase, sale and payment stay in sync after reopening', () async {
    final date = DateTime(2026, 1, 2);
    await PurchaseBillService.insertPurchaseBill(bill('b1'));
    expect((await product()).stock, 15);
    final invoice = sale('i1', await product(), 3, date);
    await InvoiceService.insertInvoice(invoice);
    await PaymentService.addPayment(
      invoice: invoice,
      amountPaid: 100,
      datePaid: date,
      paymentMethod: 'Cash',
    );

    await DatabaseHelper().close();
    expect((await product()).stock, 12);
    expect(await SupplierService.getOutstandingBalance('s1'), 250);
    final saved = (await InvoiceService.getInvoiceById(invoice.id))!;
    expect(saved.items.single.quantity, 3);
    expect(saved.total, 300);
    expect(saved.amountPaid, 100);
    expect(saved.outstandingBalance, 200);
    expect((await ReportService.getCollections(date, date)).received, 100);
    final inventory = await ReportService.getInventoryValuationSummary();
    expect(inventory.totalUnits, 12);
    expect(inventory.stockValue, 600);
  });

  test('overlapping sales and purchases each change stock once', () async {
    final initial = await product();
    final date = DateTime(2026, 1, 2);
    await Future.wait([
      InvoiceService.insertInvoice(sale('i1', initial, 2, date)),
      PurchaseBillService.insertPurchaseBill(bill('b1')),
      InvoiceService.insertInvoice(sale('i2', initial, 1, date)),
    ]);
    expect((await product()).stock, 12);
  });

  test('a stock write failure rolls back the sale and the purchase', () async {
    final db = await DatabaseHelper().database;
    await db.execute('''
      CREATE TRIGGER reject_stock_update BEFORE UPDATE OF stock ON products
      BEGIN SELECT RAISE(ABORT, 'stock write failed'); END
    ''');
    final invoice = sale('i1', await product(), 2, DateTime(2026, 1, 2));
    await expectLater(
      InvoiceService.insertInvoice(invoice),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      PurchaseBillService.insertPurchaseBill(bill('b1')),
      throwsA(isA<DatabaseException>()),
    );
    expect(await InvoiceService.getInvoiceById('i1'), isNull);
    expect(await PurchaseBillService.getPurchaseBillById('b1'), isNull);
    expect((await product()).stock, 10);
    expect(await ledgerRows(), 0);
  });

  test('draft insert changes no stock, ledger, price or outstanding', () async {
    await PurchaseBillService.insertPurchaseBill(bill('b1', draft: true));

    final p = await product();
    expect(p.stock, 10);
    expect(p.purchasePrice, 40);
    expect(p.lastPurchaseDate, isNull);
    expect(await ledgerRows(), 0);
    expect(await SupplierService.getOutstandingBalance('s1'), 0);
    expect((await PurchaseBillService.getPurchaseBillById('b1'))!.isDraft,
        isTrue);
  });

  test('finalizing a draft applies stock once', () async {
    await PurchaseBillService.insertPurchaseBill(bill('b1', draft: true));
    await PurchaseBillService.updatePurchaseBill(bill('b1', draft: false));

    final p = await product();
    expect(p.stock, 15);
    expect(p.purchasePrice, 50);
    expect(p.lastPurchaseDate, DateTime(2026, 1, 1));
    expect(await ledgerRows(), 1);
    expect(await SupplierService.getOutstandingBalance('s1'), 250);
    expect((await PurchaseBillService.getPurchaseBillById('b1'))!.isDraft,
        isFalse);
  });

  test('editing a draft as a draft changes no stock', () async {
    await PurchaseBillService.insertPurchaseBill(bill('b1', draft: true));
    await PurchaseBillService.updatePurchaseBill(
        bill('b1', qty: 8, draft: true));

    expect((await product()).stock, 10);
    expect(await ledgerRows(), 0);
  });

  test('a final bill cannot be saved back as a draft', () async {
    await PurchaseBillService.insertPurchaseBill(bill('b1'));

    await expectLater(
        PurchaseBillService.updatePurchaseBill(bill('b1', draft: true)),
        throwsStateError);
    expect((await product()).stock, 15);
    expect((await PurchaseBillService.getPurchaseBillById('b1'))!.isDraft,
        isFalse);
  });

  test('trashing a draft writes no reversal; trashing a final bill does',
      () async {
    await PurchaseBillService.insertPurchaseBill(bill('d1', draft: true));
    await PurchaseBillService.softDeletePurchaseBill('d1');
    expect((await product()).stock, 10);
    expect(await ledgerRows(), 0);

    await PurchaseBillService.insertPurchaseBill(bill('b1'));
    await PurchaseBillService.softDeletePurchaseBill('b1');
    expect((await product()).stock, 10);
    expect(await ledgerRows(), 2); // purchase + reversal
  });

  test('restoring a trashed final bill re-applies its stock', () async {
    await PurchaseBillService.insertPurchaseBill(bill('b1'));
    await PurchaseBillService.softDeletePurchaseBill('b1');
    await PurchaseBillService.restorePurchaseBill('b1');

    expect((await product()).stock, 15);
    expect(await ledgerRows(), 3); // purchase + reversal + restore
  });

  test('a repeat restore (double-tap) applies stock once', () async {
    await PurchaseBillService.insertPurchaseBill(bill('b1'));
    await PurchaseBillService.softDeletePurchaseBill('b1');
    await PurchaseBillService.restorePurchaseBill('b1');
    await PurchaseBillService.restorePurchaseBill('b1');

    expect((await product()).stock, 15);
    expect(await ledgerRows(), 3);
  });

  test('restoring a trashed draft leaves stock alone', () async {
    await PurchaseBillService.insertPurchaseBill(bill('d1', draft: true));
    await PurchaseBillService.softDeletePurchaseBill('d1');
    await PurchaseBillService.restorePurchaseBill('d1');

    expect((await product()).stock, 10);
    expect(await ledgerRows(), 0);
  });

  test('purchase price follows the latest remaining final bill', () async {
    await PurchaseBillService.insertPurchaseBill(
        bill('old', cost: 50, date: DateTime(2026, 1, 1)));
    await PurchaseBillService.insertPurchaseBill(
        bill('new', cost: 60, date: DateTime(2026, 2, 1)));
    expect((await product()).purchasePrice, 60);

    // Editing the older bill must not overwrite the newer bill's cost.
    await PurchaseBillService.updatePurchaseBill(
        bill('old', cost: 55, date: DateTime(2026, 1, 1)));
    expect((await product()).purchasePrice, 60);

    // Deleting the newer bill falls back to the older one.
    await PurchaseBillService.softDeletePurchaseBill('new');
    var p = await product();
    expect(p.purchasePrice, 55);
    expect(p.lastPurchaseDate, DateTime(2026, 1, 1));

    // None left: price kept, date cleared.
    await PurchaseBillService.softDeletePurchaseBill('old');
    p = await product();
    expect(p.purchasePrice, 55);
    expect(p.lastPurchaseDate, isNull);

    // A draft never counts.
    await PurchaseBillService.insertPurchaseBill(
        bill('d1', cost: 99, draft: true, date: DateTime(2026, 3, 1)));
    expect((await product()).purchasePrice, 55);
  });

  test('a payment cannot be recorded on a draft', () async {
    final draft = bill('d1', draft: true);
    await PurchaseBillService.insertPurchaseBill(draft);

    await expectLater(
        SupplierPaymentService.addPayment(
            bill: draft, amountPaid: 10, datePaid: DateTime(2026, 1, 2)),
        throwsStateError);
    final db = await DatabaseHelper().database;
    expect(await db.query('supplier_payments'), isEmpty);
  });

  test('v62 fields: supplier GSTIN copy, due date and reverse charge round-trip',
      () async {
    await PurchaseBillService.insertPurchaseBill(bill('b62')
      ..supplierGstin = '33AAAAA1111A1Z5'
      ..dueDate = DateTime(2026, 12, 15)
      ..reverseCharge = true);
    var saved = (await PurchaseBillService.getPurchaseBillById('b62'))!;
    expect(saved.supplierGstin, '33AAAAA1111A1Z5');
    expect(saved.dueDate, DateTime(2026, 12, 15));
    expect(saved.reverseCharge, isTrue);

    saved
      ..dueDate = null
      ..reverseCharge = false;
    await PurchaseBillService.updatePurchaseBill(saved);
    saved = (await PurchaseBillService.getPurchaseBillById('b62'))!;
    expect([saved.dueDate, saved.reverseCharge, saved.supplierGstin],
        [null, false, '33AAAAA1111A1Z5']);
  });

  test('bills in a date range: whole days, deleted bills left out', () async {
    for (final (id, day) in [('r1', 1), ('r2', 15), ('r3', 30)]) {
      await PurchaseBillService.insertPurchaseBill(
          bill(id, date: DateTime(2026, 11, day, 18, 30)));
    }
    await PurchaseBillService.softDeletePurchaseBill('r2');
    final ids = (await PurchaseBillService.getPurchaseBillsInRange(
            DateTime(2026, 11, 1), DateTime(2026, 11, 30)))
        .map((b) => b.id)
        .toList();
    expect(ids, ['r1', 'r3']); // time of day on the end date still counts
    final none = await PurchaseBillService.getPurchaseBillsInRange(
        DateTime(2026, 12, 1), DateTime(2026, 12, 31));
    expect(none, isEmpty);
  });
}
