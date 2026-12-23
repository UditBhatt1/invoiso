import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/purchase_bill_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/models/purchase_bill.dart';
import 'package:invoiso/models/purchase_bill_item.dart';
import 'package:invoiso/models/supplier.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/sqlite_repository_overrides.dart';
import 'package:invoiso/screens/customer_management_screen_v2.dart';
import 'package:invoiso/screens/product_management_screen_v2.dart';
import 'package:invoiso/screens/purchase_bill_management_screen.dart';
import 'package:invoiso/screens/supplier_management_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final user =
      User(id: '1', username: 'Admin', password: '', userType: 'admin');

  final cases = {
    'Product': ProductManagementScreenV2(user: user),
    'Customer': CustomerManagementScreenV2(
      user: user,
      onViewCustomerStatement: (_) {},
    ),
    'Supplier': SupplierManagementScreen(user: user),
    'Purchase Bill': PurchaseBillManagementScreen(user: user),
  };

  for (final entry in cases.entries) {
    testWidgets('${entry.key}: Edit is visible on a phone without swiping',
        (tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final rowName = 'Test ${entry.key}';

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

        switch (entry.key) {
          case 'Product':
            await db.insert(
                'products',
                Product(
                  id: 'p1',
                  name: rowName,
                  description: '',
                  price: 100,
                  stock: 5,
                  hsncode: '',
                  tax_rate: 0,
                ).toMap());
          case 'Customer':
            await db.insert(
                'customers',
                Customer(
                  id: 'c1',
                  name: rowName,
                  email: '',
                  phone: '',
                  address: '',
                  gstin: '',
                ).toMap());
          case 'Supplier':
            await db.insert(
                'suppliers', Supplier(id: 's1', name: rowName).toMap());
          case 'Purchase Bill':
            await PurchaseBillService.insertPurchaseBill(PurchaseBill(
              id: 'b1',
              billNumber: rowName,
              supplierName: 'A supplier with a long business name',
              billDate: DateTime.now(),
              items: [
                PurchaseBillItem(
                  productName: 'Long purchase item description',
                  quantity: 2,
                  costPerUnit: 100,
                ),
              ],
            ));
        }

        await tester.pumpWidget(ProviderScope(
          overrides: sqliteRepositoryOverrides,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: entry.value,
          ),
        ));
        for (var i = 0; i < 50; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
      });

      final category = switch (entry.key) {
        'Product' => 'All Products',
        'Customer' => 'Total Customers',
        _ => null,
      };
      if (category != null) {
        expect(find.text(rowName), findsNothing);
        await tester.runAsync(() async {
          await tester.tap(find.text(category));
          for (var i = 0; i < 40; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump(const Duration(milliseconds: 16));
          }
        });
      }
      await tester.scrollUntilVisible(
        find.text(rowName).hitTestable(),
        180,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  axisDirectionToAxis(widget.axisDirection) == Axis.vertical,
            )
            .first,
      );
      final horizontal = find.byWidgetPredicate(
        (widget) =>
            widget is SingleChildScrollView &&
            widget.scrollDirection == Axis.horizontal,
      );
      expect(horizontal, findsNothing);
      if (entry.key == 'Purchase Bill') {
        await tester.runAsync(() async {
          await tester.tap(find.text(rowName));
          for (var i = 0; i < 20; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump(const Duration(milliseconds: 16));
          }
        });
        expect(find.text('Long purchase item description'), findsOneWidget);
        expect(find.text('Record Payment').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Close').hitTestable());
        await tester.pumpAndSettle();
      }

      final edit = find.byTooltip('Edit');
      expect(edit.hitTestable(), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(edit);
        for (var i = 0; i < 30; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump(const Duration(milliseconds: 16));
          if (entry.key != 'Purchase Bill' &&
              find.text('Edit ${entry.key}').evaluate().isNotEmpty) {
            break;
          }
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('Edit ${entry.key}'), findsOneWidget);
      expect(find.byType(TextFormField), findsWidgets);
      if (entry.key == 'Purchase Bill') {
        await tester.binding.handlePopRoute();
        await tester.runAsync(() async {
          for (var i = 0; i < 30; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump(const Duration(milliseconds: 16));
          }
        });
        expect(find.text('Purchase Bills'), findsOneWidget);
        expect(find.text('Edit Purchase Bill'), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
