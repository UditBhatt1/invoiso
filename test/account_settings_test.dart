import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/common/common.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/user_service.dart';
import 'package:invoiso/l10n/app_localizations.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/providers/sqlite_repository_overrides.dart';
import 'package:invoiso/screens/settings/company_info_screen.dart';
import 'package:invoiso/screens/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late User staff;
  const password = 'test-account-password';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    final helper = DatabaseHelper();
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
          version: helper.dbVersion, onCreate: helper.createDbForTest),
    );
    DatabaseHelper.setTestDatabase(db);
    await UserService.insertUser(User(
        id: 'staff', username: 'staff', password: password, userType: 'user'));
    staff = (await UserService.getUserById('staff'))!;
  });

  tearDown(() async {
    DatabaseHelper.setTestDatabase(null);
    await db.close();
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 16));
      }
    });
  }

  Future<void> pumpSettings(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: sqliteRepositoryOverrides,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: screen,
      ),
    ));
    await settle(tester);
  }

  test(
      'rename requires the password, rejects duplicates and revokes the old session',
      () async {
    await UserService.insertUser(User(
        id: 'other',
        username: 'taken',
        password: 'other-pass',
        userType: 'user'));
    final revision = await UserService.sessionRevision(staff.id);
    Future<UsernameChangeResult> rename(String name, String enteredPassword) =>
        UserService.changeUsername(
          userId: staff.id,
          newUsername: name,
          currentPassword: enteredPassword,
        );
    expect(
        await rename('taken', 'wrong'), UsernameChangeResult.incorrectPassword);
    expect(await rename('taken', password), UsernameChangeResult.taken);
    expect(await UserService.sessionRevision(staff.id), revision);
    expect(
        await rename('  new-staff  ', password), UsernameChangeResult.changed);

    expect(await UserService.getUser('staff', password), isNull);
    final renamed = (await UserService.getUser('new-staff', password))!;
    expect(renamed.id, staff.id);
    expect(renamed.userType, staff.userType);
    expect(renamed.password, staff.password);
    expect(await UserService.sessionRevision(staff.id), isNot(revision));
  });

  testWidgets(
      'staff can change their username in Settings after password verification',
      (tester) async {
    await pumpSettings(tester, SettingsScreen(currentUser: staff));
    await tester.tap(find.text('Change Username'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextFormField),
    );
    await tester.enterText(fields.first, 'shop-staff');
    await tester.enterText(fields.last, 'wrong');
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.text('Current password is incorrect'), findsOneWidget);
    await tester.enterText(fields.last, password);
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('shop-staff'), findsOneWidget);
  });

  testWidgets(
      'the three business types share a horizontal row on narrow screens',
      (tester) async {
    await pumpSettings(tester, const CompanyInfoScreen());
    final segmented = find
        .byWidgetPredicate((widget) => widget is SegmentedButton<BusinessType>);
    await tester.ensureVisible(segmented);
    await settle(tester);
    final l10n = AppLocalizations.of(tester.element(segmented))!;
    Rect segment(String value) => tester.getRect(find.ancestor(
          of: find.descendant(of: segmented, matching: find.text(value)),
          matching: find.byType(TextButton),
        ));
    final product = segment(l10n.labelProduct);
    final service = segment(l10n.labelService);
    final both = segment(l10n.labelBoth);
    final bounds = tester.getRect(segmented);
    expect(product.center.dy, service.center.dy);
    expect(service.center.dy, both.center.dy);
    expect(product.right, lessThanOrEqualTo(service.left));
    expect(service.right, lessThanOrEqualTo(both.left));
    expect(product.left, closeTo(bounds.left, 1));
    expect(both.right, closeTo(bounds.right, 1));
    expect(tester.takeException(), isNull);
  });
}
