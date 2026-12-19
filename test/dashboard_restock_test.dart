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
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  testWidgets('restocking from Low Stock closes the dialog and saves',
      (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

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
        items: [
          InvoiceItem(
            product: Product(
              id: 'dashboard-test-item',
              name: itemName,
              description: '',
              price: 1000,
              stock: 0,
              hsncode: '',
              tax_rate: 0,
              unlimitedStock: true,
            ),
            quantity: 1,
          ),
        ],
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
              id: '1', username: 'Admin', password: '', userType: 'admin',
            ),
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
      expect((await ProductService.getProductById('restock-product'))!.stock, 20);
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
    expect(tester.takeException(), isNull);
  });
}
