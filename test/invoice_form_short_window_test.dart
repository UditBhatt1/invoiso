// Invoice form in a short window: the empty items state must scroll, not
// overflow (RenderFlex overflow seen 2026-11-20).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/invoice_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/customer.dart';
import 'package:invoiso/models/invoice.dart';
import 'package:invoiso/models/invoice_item.dart';
import 'package:invoiso/models/product.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/app_config_provider.dart';
import 'package:invoiso/providers/sqlite_repository_overrides.dart';
import 'package:invoiso/repositories/sqlite/sqlite_company_info_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_company_registry_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_installation_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_invoice_attachment_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_invoice_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_payment_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_return_repository.dart';
import 'package:invoiso/repositories/sqlite/sqlite_settings_repository.dart';
import 'package:invoiso/screens/create_invoice_screen_v2.dart';
import 'package:invoiso/screens/dashboard_screen.dart';
import 'package:invoiso/screens/invoice_management_screen_v2.dart';
import 'package:invoiso/services/backend_services.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('invoiso_short_window_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tmp.path);
    await DatabaseHelper().switchToFile('invoice_form_short_window_test.db');
    BackendServices.configure(
      settings: SqliteSettingsRepository(),
      companyInfo: SqliteCompanyInfoRepository(),
      invoices: SqliteInvoiceRepository(),
      payments: SqlitePaymentRepository(),
      installation: SqliteInstallationRepository(),
      attachments: SqliteInvoiceAttachmentRepository(),
      returns: SqliteReturnRepository(),
      companyRegistry: SqliteCompanyRegistryRepository(),
    );
  });

  tearDownAll(() async {
    await DatabaseHelper().close();
    tmp.deleteSync(recursive: true);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
  }

  testWidgets('short window: empty items state does not overflow', (tester) async {
    tester.view.physicalSize = const Size(1800, 620);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: sqliteRepositoryOverrides,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: CreateInvoiceScreenV2()),
      ),
    ));
    await settle(tester);
    expect(tester.takeException(), isNull);
  });

  Future<void> pumpAt(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: sqliteRepositoryOverrides,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: CreateInvoiceScreenV2()),
      ),
    ));
    await settle(tester);
    expect(tester.takeException(), isNull);
  }

  // Save Draft + Create used to be separate Flexibles that each reserved an
  // equal share of the bar, leaving a gap on the right and wrapping icons early.
  testWidgets('action bar: save buttons sit at the right end', (tester) async {
    await pumpAt(tester, 1100);
    final create = tester.getRect(find.ancestor(
        of: find.byIcon(Icons.save_outlined), matching: find.byWidgetPredicate((w) => w is ElevatedButton)));
    expect(create.right, greaterThan(1100 - 100));
  });

  testWidgets('action bar: icons stay on one line when there is room',
      (tester) async {
    await pumpAt(tester, 1400);
    expect(tester.getCenter(find.text('Private notes')).dy,
        tester.getCenter(find.text('View')).dy);
  });

  for (final type in ['Receipt', 'Quotation']) {
    testWidgets('$type uses compact actions and Return only dismisses editing',
        (tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final product = Product(
        id: 'custom-phone-item',
        name: 'Sample product with a long catalog name',
        description: '', price: 1234567, stock: 0, hsncode: '', tax_rate: 0,
      );
      final draft = Invoice(
        id: 'phone-$type',
        customer: Customer(id: '', name: '', email: '', phone: '', address: '', gstin: ''),
        items: [InvoiceItem(product: product, quantity: 2)],
        date: DateTime.now(),
        type: type,
      );
      await tester.pumpWidget(ProviderScope(
        overrides: sqliteRepositoryOverrides,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: CreateInvoiceScreenV2(cloneFrom: draft),
        ),
      ));
      await settle(tester);

      final create = find.ancestor(
        of: find.text('Create $type'),
        matching: find.byWidgetPredicate((widget) => widget is ElevatedButton),
      );
      expect(create.hitTestable(), findsOneWidget);
      expect(find.byTooltip('More actions').hitTestable(), findsOneWidget);
      expect(find.byWidgetPredicate((widget) => widget is SingleChildScrollView &&
          widget.scrollDirection == Axis.horizontal), findsNothing);

      final customer = find.widgetWithText(TextField, 'Customer Name *');
      await tester.enterText(customer, 'Walk-in customer');
      await tester.pump();
      final editable = tester.widget<EditableText>(find.descendant(
        of: customer, matching: find.byType(EditableText),
      ));
      expect(tester.testTextInput.setClientArgs?['inputAction'], 'TextInputAction.done');
      expect(editable.focusNode.hasFocus, isTrue);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(editable.focusNode.hasFocus, isFalse);
      expect(find.byType(SnackBar), findsNothing);
      expect(create, findsOneWidget);

      final item = find.text(product.name);
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Edit item').hitTestable(), findsOneWidget);

      final notes = find.widgetWithText(TextField, 'Notes (optional)');
      await tester.ensureVisible(notes);
      await tester.enterText(notes, 'Line one\nLine two');
      expect(tester.testTextInput.setClientArgs?['inputAction'], 'TextInputAction.newline');
      final noteInput = tester.widget<EditableText>(find.descendant(
        of: notes, matching: find.byType(EditableText),
      ));
      expect(noteInput.controller.text, 'Line one\nLine two');
      expect(tester.takeException(), isNull);
    });
  }
  for (final type in ['Invoice', 'Quotation']) {
    testWidgets('$type success screen keeps its actions reachable on a short phone',
        (tester) async {
      tester.view.physicalSize = const Size(360, 520);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final product = Product(
        id: 'custom-success-item', name: 'Test item', description: '',
        price: 100, stock: 0, hsncode: '', tax_rate: 0,
      );
      final invoice = Invoice(
        id: 'success-source-$type',
        customer: Customer(id: '', name: 'Walk-in Customer With a Long Name',
          email: '', phone: '', address: '', gstin: ''),
        items: [InvoiceItem(product: product, quantity: 1)],
        date: DateTime.now(),
        type: type,
      );
      await tester.pumpWidget(ProviderScope(
        overrides: sqliteRepositoryOverrides,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: CreateInvoiceScreenV2(cloneFrom: invoice),
        ),
      ));
      await settle(tester);
      final create = find.text('Create $type');
      await tester.tap(create);
      await tester.tap(create);
      await settle(tester);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final screen = find.byKey(const ValueKey('document-success-scroll'));
      expect(screen, findsOneWidget);
      final l10n = AppLocalizations.of(tester.element(screen))!;
      expect(find.text(l10n.createInvoiceCreatedHeadline(type)), findsOneWidget);
      final actions = [
        l10n.createInvoiceViewDetailsLabel,
        l10n.createInvoicePreviewPdfLabel,
        l10n.actionDownloadPdf,
        l10n.createInvoicePrintPdfLabel,
      ];
      for (final label in actions) {
        final action = find.text(label);
        await tester.ensureVisible(action);
        await tester.pumpAndSettle();
        expect(action.hitTestable(), findsOneWidget);
        expect(tester.getRect(action).right, lessThanOrEqualTo(360));
      }
      expect(tester.getCenter(find.text(actions[0])).dy,
          lessThan(tester.getCenter(find.text(actions[2])).dy));
      expect(find.textContaining('Walk-in Customer With a Long Name'), findsOneWidget);
      final newInvoice = find.text(l10n.invoiceMgmtNewDocumentButton(l10n.labelInvoice));
      await tester.scrollUntilVisible(newInvoice.hitTestable(), 120,
          scrollable: find.descendant(of: screen, matching: find.byType(Scrollable)));
      expect(newInvoice.hitTestable(), findsOneWidget);
      final saved = await tester.runAsync(InvoiceService.getAllInvoices);
      expect(
        saved!.where((row) =>
            row.type == type && row.customer.name == invoice.customer.name),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Android Back closes the drawer and leaves the document tab in place',
      (tester) async {
    SharedPreferences.setMockInitialValues({'marketplace_seen': true});
    tester.view.physicalSize = const Size(360, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...sqliteRepositoryOverrides,
        appEditionConfigProvider.overrideWithValue(const AppEditionConfig(
          name: 'Invoiso',
          version: 'test',
          developer: '',
          supportEmail: '',
          website: '',
          license: '',
          description: '',
          additionalNote: '',
          thankYouNote: '',
          enableUpdateCheck: false,
          isCloud: false,
        )),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: DashboardScreen(User(
          id: 'test-admin', username: 'Admin', password: '', userType: 'admin',
        )),
      ),
    ));
    await settle(tester);

    final menu = find.byTooltip('Open navigation menu');
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byType(Drawer),
      matching: find.text('Invoices'),
    ));
    await settle(tester);
    await tester.pumpAndSettle();
    expect(find.byType(InvoiceManagementScreenV2), findsOneWidget);

    await tester.tap(find.text('New Invoice').hitTestable().first);
    await settle(tester);
    expect(find.byType(CreateInvoiceScreenV2), findsOneWidget);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(Drawer).hitTestable(), findsNothing);
    expect(find.byType(CreateInvoiceScreenV2), findsOneWidget);

    await tester.binding.handlePopRoute();
    await settle(tester);
    await tester.pumpAndSettle();
    expect(find.byType(InvoiceManagementScreenV2), findsOneWidget);

    await tester.tap(find.text('New Invoice').hitTestable().first);
    await settle(tester);
    final customer = find.widgetWithText(TextField, 'Customer Name *');
    await tester.enterText(customer, 'Unsaved test customer');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Unsaved changes'), findsOneWidget);
    await tester.tap(find.text('Keep Editing'));
    await tester.pumpAndSettle();
    expect(find.text('Unsaved test customer'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await settle(tester);
    await tester.pumpAndSettle();
    expect(find.byType(InvoiceManagementScreenV2), findsOneWidget);

    await tester.binding.handlePopRoute();
    await settle(tester);
    await tester.pumpAndSettle();
    expect(find.byType(DashboardHome), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

}
