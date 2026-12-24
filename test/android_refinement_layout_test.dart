import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/company_info.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/repositories.dart';
import 'package:invoiso/repositories/company_info_repository.dart';
import 'package:invoiso/repositories/settings_repository.dart';
import 'package:invoiso/screens/onboarding/onboarding_screen.dart';
import 'package:invoiso/widgets/mobile_catalog_navigation.dart';

class _Settings extends Fake implements SettingsRepository {
  String? savedTheme;

  @override
  Future<void> setThemeMode(String value) async {
    savedTheme = value;
  }

  @override
  Future<String?> getSetting(SettingKey key) async => null;
  @override
  Future<String?> getCompanyLogo() async => null;
  @override
  Future<DateFormatOption> getDateFormat() async => DateFormatOption.ddmmyyyy;
  @override
  Future<InvoiceTemplate> getInvoiceTemplate() async => InvoiceTemplate.classic;
  @override
  Future<PageSize> getPageSize() async => PageSize.a4;
  @override
  Future<CurrencyOption> getCurrency() async =>
      const CurrencyOption(code: 'INR', name: 'Indian Rupee', symbol: '₹');
}

class _Company extends Fake implements CompanyInfoRepository {
  @override
  Future<CompanyInfo?> getCompanyInfo() async => CompanyInfo(
        name: 'A very long company name used to verify narrow setup screens',
        address: '',
        phone: '',
        email: '',
        website: '',
        gstin: '',
      );
}

void main() {
  for (final (width, height, brightness) in [
    (320.0, 440.0, Brightness.light),
    (360.0, 540.0, Brightness.dark),
    (412.0, 360.0, Brightness.light),
  ]) {
    Future<_Settings> mount(WidgetTester tester, Widget child) async {
      final settings = _Settings();
      tester.view.physicalSize = Size(width, height);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 16);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          companyInfoRepositoryProvider.overrideWithValue(_Company()),
          settingsRepositoryProvider.overrideWithValue(settings),
        ],
        child: MaterialApp(
          theme: ThemeData(
              brightness: brightness, platform: TargetPlatform.android),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.8)),
            child: child!,
          ),
          home: child,
        ),
      ));
      await tester.pumpAndSettle();
      return settings;
    }

    testWidgets('setup actions remain reachable at ${width}x$height',
        (tester) async {
      final settings = await mount(
          tester,
          OnboardingScreen(
            User(
                id: 'admin',
                username: 'Admin',
                password: '',
                userType: 'admin'),
          ));
      final picker = find.byType(SegmentedButton<ThemeMode>);
      await tester.ensureVisible(picker);
      await tester.pumpAndSettle();
      expect(tester.widget<SegmentedButton<ThemeMode>>(picker).direction,
          Axis.horizontal);
      final light = find.text('Light');
      final dark = find.text('Dark');
      final system = find.text('System');
      expect(tester.getCenter(light).dx, lessThan(tester.getCenter(dark).dx));
      expect(tester.getCenter(dark).dx, lessThan(tester.getCenter(system).dx));
      await tester.tap(dark);
      await tester.pumpAndSettle();
      expect(settings.savedTheme, 'dark');
      expect(tester.widget<SegmentedButton<ThemeMode>>(picker).selected,
          {ThemeMode.dark});
      expect(tester.takeException(), isNull);

      for (var step = 0; step < 4; step++) {
        final skip = find.text('Skip');
        if (skip.hitTestable().evaluate().isEmpty) {
          await tester.scrollUntilVisible(skip, 120,
              scrollable: find.byType(Scrollable).first);
          await tester.pumpAndSettle();
        }
        expect(skip.hitTestable(), findsOneWidget);
        expect(find.text('Next'), findsOneWidget);
        await tester.tap(skip);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      final start = find.text('Get Started');
      if (start.hitTestable().evaluate().isEmpty) {
        await tester.scrollUntilVisible(start, 120,
            scrollable: find.byType(Scrollable).first);
        await tester.pumpAndSettle();
      }
      expect(start.hitTestable(), findsOneWidget);
    });

    testWidgets('catalog actions and equal metric cards fit at $width',
        (tester) async {
      int? selected;
      Widget overview(String title, String action) => Column(
            children: [
              CatalogOverviewHeader(
                title: Text(title),
                menu: IconButton(
                    onPressed: () {}, icon: const Icon(Icons.more_vert)),
                primaryAction: FilledButton.icon(
                  onPressed: () {},
                  icon: const Icon(Icons.add),
                  label: Text(action),
                ),
              ),
              CatalogSummaryGrid(
                categories: const [
                  (
                    label: 'Items',
                    count: 1,
                    icon: Icons.list,
                    accent: Colors.blue
                  ),
                  (
                    label: 'A very long metric category with a large total',
                    count: 999999999999999,
                    icon: Icons.inventory,
                    accent: Colors.blue
                  ),
                ],
                onSelected: (index) => selected = index,
              ),
            ],
          );
      await mount(
          tester,
          Scaffold(
              body: SingleChildScrollView(
            child: Column(children: [
              overview('Products', 'New Product'),
              overview('Customers', 'New Customer'),
            ]),
          )));
      final buttons =
          tester.widgetList<FilledButton>(find.bySubtype<FilledButton>());
      expect(buttons, hasLength(2));
      final action = find.byIcon(Icons.more_vert);
      expect(tester.getRect(action.first).right,
          tester.getRect(action.last).right);
      final cards = find.descendant(
          of: find.byType(CatalogSummaryGrid), matching: find.byType(InkWell));
      expect(tester.getSize(cards.at(0)), tester.getSize(cards.at(1)));
      await tester.ensureVisible(cards.at(1));
      await tester.pumpAndSettle();
      await tester.tap(cards.at(1));
      expect(selected, 1);
      expect(tester.takeException(), isNull);
    });
  }
}
