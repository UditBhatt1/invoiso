import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/product_service.dart';
import 'package:invoiso/database/invoice_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_item.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/sqlite_repository_overrides.dart';
import 'package:invoiso/screens/dashboard_screen.dart';
import 'package:invoiso/widgets/responsive_list_layout.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  testWidgets(
      'phone dashboard restocks products and moves recent documents to Trash',
      (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final printRequests = <Invoice>[];
    const itemName = 'Extra long product name for the recent invoice details';
    await tester.runAsync(() async {
      sqfliteFfiInit();
      final helper = DatabaseHelper();
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: helper.dbVersion,
          onCreate: helper.createDbForTest,
        ),
      );
      DatabaseHelper.setTestDatabase(db);
      addTearDown(() async {
        DatabaseHelper.setTestDatabase(null);
        await db.close();
      });
      await ProductService.insertProduct(Product(
        id: 'restock-product',
        name: 'Test product',
        description: '',
        price: 10,
        stock: 2,
        hsncode: '',
        tax_rate: 0,
      ));

      final soldProduct = Product(
        id: 'dashboard-test-item',
        name: itemName,
        description: '',
        price: 1000,
        stock: 25,
        hsncode: '',
        tax_rate: 0,
      );
      await ProductService.insertProduct(soldProduct);
      await InvoiceService.insertInvoice(Invoice(
        id: 'dashboard-sale',
        invoiceNumber: 'PHONE-123',
        customer: Customer(
          id: 'dashboard-customer',
          name: 'A customer with a long store name',
          email: '',
          phone: '',
          address: '',
          gstin: '',
        ),
        items: [InvoiceItem(product: soldProduct, quantity: 1)],
        date: DateTime.now(),
        type: 'Invoice',
      ));

      await tester.pumpWidget(ProviderScope(
        overrides: sqliteRepositoryOverrides,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DashboardHome(
            user: User(
              id: '1',
              username: 'Admin',
              password: '',
              userType: 'admin',
            ),
            printDocument: (_, invoice) async => printRequests.add(invoice),
            onEditInvoice: (_) {},
            onCloneInvoice: (_, __) {},
          ),
        ),
      ));
      for (var i = 0; i < 100; i++) {
        await tester.pump();
        if (find.byType(ListView).evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

    final stockButton = find.text('Stock').hitTestable();
    await tester.scrollUntilVisible(stockButton, 200,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(stockButton);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '20');
    await tester.runAsync(() async {
      await tester.tap(find.text('Update'));
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('Test product').evaluate().isEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
          (await ProductService.getProductById('restock-product'))!.stock, 20);
    });
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Low Stock'), findsNothing);
    expect(tester.takeException(), isNull);

    final recentInvoice = find.text('#PHONE-123');
    await tester.scrollUntilVisible(recentInvoice.hitTestable(), 180,
        scrollable: find.byType(Scrollable).first);
    expect(find.byTooltip('Edit').hitTestable(), findsOneWidget);
    await tester.tap(recentInvoice);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('$itemName x1'), findsOneWidget);
    expect(find.text('Close').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    final menu = find.descendant(
      of: find.widgetWithText(MobileCatalogRow, '#PHONE-123'),
      matching: find.byTooltip('More actions'),
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('Download PDF'), findsOneWidget);
    final printAction = find.widgetWithText(PopupMenuItem<VoidCallback>, 'Print');
    expect(printAction, findsOneWidget);
    expect(tester.getTopLeft(printAction).dy,
        greaterThan(tester.getTopLeft(find.text('Download PDF')).dy));
    await tester.tap(printAction);
    await tester.pumpAndSettle();
    expect(printRequests.map((invoice) => invoice.id), ['dashboard-sale']);

    Future<void> chooseDelete() async {
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.text('Download PDF'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Delete'));
        for (var i = 0; i < 100; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('Move to Trash'), findsNWidgets(2));
    }

    await chooseDelete();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(recentInvoice, findsOneWidget);

    await chooseDelete();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(ElevatedButton, 'Move to Trash'));
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (recentInvoice.evaluate().isEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final db = await DatabaseHelper().database;
      final rows = await db.query('invoices',
          columns: ['deleted_at'],
          where: 'id = ?',
          whereArgs: ['dashboard-sale']);
      expect(rows.single['deleted_at'], isNotNull);
      expect(
          (await ProductService.getProductById('dashboard-test-item'))!.stock,
          24);
    });
    expect(recentInvoice, findsNothing);
    expect(tester.takeException(), isNull);
  });
}
