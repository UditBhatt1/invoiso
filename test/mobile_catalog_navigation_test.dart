import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/common/setting_key.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/settings_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/sqlite_repository_overrides.dart';
import 'package:invoiso/screens/customer_management_screen_v2.dart';
import 'package:invoiso/screens/product_management_screen_v2.dart';
import 'package:invoiso/widgets/mobile_catalog_navigation.dart';
import 'package:invoiso/widgets/responsive_list_layout.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _CatalogFilePicker extends FilePicker {
  _CatalogFilePicker(this.input, this.output);
  final File input;
  final File output;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        PlatformFile(
            name: 'catalog.csv', path: input.path, size: input.lengthSync()),
      ]);

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async =>
      output.path;
}

final _admin =
    User(id: 'admin', username: 'Admin', password: '', userType: 'admin');

Future<void> _finishQueries(WidgetTester tester) async {
  await tester.runAsync(() async {
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 16));
    }
  });
}

Future<void> _pumpCatalog(WidgetTester tester, Widget screen,
    {Brightness brightness = Brightness.light,
    Size size = const Size(360, 720),
    TargetPlatform platform = TargetPlatform.linux,
    double fontScale = 1}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: sqliteRepositoryOverrides,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData(brightness: brightness, platform: platform),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(fontScale)),
        child: child!,
      ),
      home: screen,
    ),
  ));
  await _finishQueries(tester);
}

Finder _row(String name) => find.widgetWithText(MobileCatalogRow, name);

Future<void> _open(WidgetTester tester, String label) async {
  await tester.tap(find.descendant(
      of: find.byType(CatalogSummaryGrid), matching: find.text(label)));
  await _finishQueries(tester);
  expect(find.widgetWithText(AppBar, label), findsOneWidget);
}

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await _finishQueries(tester);
  expect(find.byType(CatalogSummaryGrid), findsOneWidget);
}

Future<void> _search(WidgetTester tester, String value) async {
  await tester.enterText(find.byType(TextField), value);
  await tester.pump(const Duration(milliseconds: 350));
  await _finishQueries(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;

  setUp(() async {
    sqfliteFfiInit();
    final helper = DatabaseHelper();
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
          version: helper.dbVersion, onCreate: helper.createDbForTest),
    );
    DatabaseHelper.setTestDatabase(db);
  });

  tearDown(() async {
    DatabaseHelper.setTestDatabase(null);
    await db.close();
  });

  testWidgets(
      'product cards navigate and search remains scoped after opening an editor',
      (tester) async {
    await tester.runAsync(() async {
      for (final (id, name, type, stock) in [
        ('p1', 'Match Cable', 'product', 2),
        ('p2', 'Spare Cable', 'product', 30),
        ('s1', 'Match Repair', 'service', 0),
      ]) {
        await db.insert(
            'products',
            Product(
                    id: id,
                    name: name,
                    type: type,
                    stock: stock,
                    price: 100,
                    description: '',
                    hsncode: '',
                    tax_rate: 0)
                .toMap());
      }
    });
    await _pumpCatalog(tester, ProductManagementScreenV2(user: _admin),
        size: const Size(320, 640), brightness: Brightness.dark);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(MobileCatalogRow), findsNothing);
    final cards = find.descendant(
        of: find.byType(CatalogSummaryGrid), matching: find.byType(InkWell));
    expect(cards, findsNWidgets(4));
    final sizes = List.generate(4, (index) => tester.getSize(cards.at(index)));
    expect(sizes.toSet(), hasLength(1));
    expect(
        tester.getTopLeft(cards.at(0)).dy, tester.getTopLeft(cards.at(1)).dy);

    for (final (name, visible) in [
      ('All Products', ['Match Cable', 'Spare Cable', 'Match Repair']),
      ('Products', ['Match Cable', 'Spare Cable']),
      ('Services', ['Match Repair']),
      ('Low Stock', ['Match Cable']),
    ]) {
      await _open(tester, name);
      expect(find.byType(MobileCatalogRow), findsNWidgets(visible.length));
      for (final product in visible) {
        expect(_row(product), findsOneWidget);
      }
      if (name == 'Products') {
        await _search(tester, 'Match');
        expect(_row('Match Cable'), findsOneWidget);
        expect(_row('Match Repair'), findsNothing);
        await tester.tap(find.byTooltip('Edit'));
        await _finishQueries(tester);
        expect(find.text('Edit Product'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await _finishQueries(tester);
        expect(find.text('Match'), findsOneWidget);
        expect(_row('Match Cable'), findsOneWidget);
        await _search(tester, 'absent');
        expect(find.byType(MobileCatalogRow), findsNothing);
        expect(find.text('No products found'), findsOneWidget);
      }
      await _back(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'customer cards apply category, search and composed tax filtering',
      (tester) async {
    await tester.runAsync(() async {
      for (final (id, name, business, tax) in [
        ('c1', 'Match Shop', 'Trade Shop', '27ABCDE1234F1Z5'),
        ('c2', 'Match Person', '', '27ABCDE1234F1Z5'),
        ('c3', 'Other Shop', 'Other Trade', ''),
      ]) {
        await db.insert(
            'customers',
            Customer(
                    id: id,
                    name: name,
                    businessName: business,
                    gstin: tax,
                    email: '',
                    phone: '',
                    address: '')
                .toMap());
      }
    });
    await _pumpCatalog(tester, CustomerManagementScreenV2(user: _admin));
    expect(find.byType(TextField), findsNothing);
    for (final (name, visible) in [
      ('Total Customers', ['Match Shop', 'Match Person', 'Other Shop']),
      ('Businesses', ['Match Shop', 'Other Shop']),
      ('Individuals', ['Match Person']),
      ('GST Registered', ['Match Shop', 'Match Person']),
    ]) {
      await _open(tester, name);
      expect(find.byType(MobileCatalogRow), findsNWidgets(visible.length));
      for (final customer in visible) {
        expect(_row(customer), findsOneWidget);
      }
      if (name == 'Businesses') {
        await tester.tap(find.byIcon(Icons.filter_list));
        await tester.pumpAndSettle();
        await tester.tap(find.text('GST registered'));
        await _finishQueries(tester);
        expect(_row('Match Shop'), findsOneWidget);
        expect(_row('Other Shop'), findsNothing);
        expect(_row('Match Person'), findsNothing);
        await _search(tester, 'Match');
        expect(find.byType(MobileCatalogRow), findsOneWidget);
      }
      await _back(tester);
    }
    await tester.tap(find.descendant(
        of: find.byType(CatalogCustomizationNotice),
        matching: find.byIcon(Icons.close)));
    await _finishQueries(tester);
    expect(
        await tester.runAsync(() => SettingsService.getSetting(
            SettingKey.customerDetailsBannerDismissed)),
        '1');
    expect(find.byType(CatalogCustomizationNotice), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'customer creation, category changes, and deletion refresh the overview counts',
      (tester) async {
    await _pumpCatalog(tester, CustomerManagementScreenV2(user: _admin));
    Finder card(String title) => find.ancestor(
          of: find.descendant(
              of: find.byType(CatalogSummaryGrid), matching: find.text(title)),
          matching: find.byType(InkWell),
        );
    void count(String title, String value) {
      expect(find.descendant(of: card(title), matching: find.text(value)),
          findsOneWidget);
    }

    Finder field(String label) => find.byWidgetPredicate((widget) =>
        widget is TextField && widget.decoration?.labelText == label);
    count('Total Customers', '0');
    await tester.tap(find.text('New Customer'));
    await tester.pump();
    await tester.enterText(field('Name'), 'Catalog Test Customer');
    await tester.enterText(field('Phone'), '9876500000');
    await tester.tap(find.text('Save Customer'));
    await _finishQueries(tester);
    count('Total Customers', '1');
    count('Individuals', '1');
    await _open(tester, 'Individuals');
    await _search(tester, 'Catalog');
    await tester.tap(find.byTooltip('Edit'));
    await _finishQueries(tester);
    await tester.enterText(field('Business Name'), 'Test Trading');
    await tester.tap(find.text('Update'));
    await _finishQueries(tester);
    expect(find.text('Catalog'), findsOneWidget);
    expect(_row('Catalog Test Customer'), findsNothing);
    await _back(tester);
    count('Businesses', '1');
    count('Individuals', '0');
    await _open(tester, 'Businesses');
    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await _finishQueries(tester);
    expect(_row('Catalog Test Customer'), findsNothing);
    await _back(tester);
    count('Total Customers', '0');
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'mobile More menu imports and exports customers using the existing CSV workflow',
      (tester) async {
    final directory =
        Directory.systemTemp.createTempSync('invoiso-catalog-csv-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final source = File('${directory.path}/source.csv')
      ..writeAsStringSync(
          'name,phone,business_name\nImported Customer,9876500000,Import Trade\n');
    final exported = File('${directory.path}/export.csv');
    FilePicker.platform = _CatalogFilePicker(source, exported);

    await _pumpCatalog(tester, CustomerManagementScreenV2(user: _admin));
    Future<void> menu(String action) async {
      await tester.tap(find.byTooltip('More actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(action));
      await _finishQueries(tester);
    }

    await menu('Import');
    await tester.tap(find.text('Choose File'));
    await _finishQueries(tester);
    await tester.tap(find.text('Import 1'));
    await _finishQueries(tester);
    await menu('Export');
    expect(exported.readAsStringSync(), contains('Imported Customer'));
    await _open(tester, 'Businesses');
    expect(_row('Imported Customer'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'wide management keeps search and summaries on the same desktop page',
      (tester) async {
    await _pumpCatalog(tester, ProductManagementScreenV2(user: _admin),
        size: const Size(1260, 800));
    expect(find.byType(CatalogSummaryGrid), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('All Products'), findsWidgets);
    expect(find.text('Import'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final (label, screen) in [
    ('Customer', CustomerManagementScreenV2(user: _admin)),
    ('Product', ProductManagementScreenV2(user: _admin)),
  ]) {
    testWidgets(
        '$label layout fits in landscape with larger text and a keyboard',
        (tester) async {
      await _pumpCatalog(tester, screen,
          platform: TargetPlatform.android,
          size: const Size(740, 340),
          fontScale: 1.4);
      expect(find.byType(CatalogSummaryGrid), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('New $label'));
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 145);
      await _finishQueries(tester);
      expect(find.byType(CatalogFormLayout), findsOneWidget);
      expect(tester.takeException(), isNull);
      tester.view.resetViewInsets();
      await tester.binding.handlePopRoute();
      await _finishQueries(tester);
      expect(find.byType(CatalogFormLayout), findsNothing);
      await _open(
          tester, label == 'Product' ? 'All Products' : 'Total Customers');
      await _search(tester, 'keyboard test');
      tester.view.viewInsets = const FakeViewPadding(bottom: 230);
      await _finishQueries(tester);
      expect(find.text('keyboard test'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
