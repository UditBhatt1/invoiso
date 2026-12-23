import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:invoiso/backup/android_backup_schedule.dart';
import 'package:invoiso/backup/backup_manager.dart';
import 'package:invoiso/database/company_registry_service.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/restore_journal.dart';
import 'package:invoiso/database/sqlite_snapshot.dart';
import 'package:invoiso/database/user_service.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/services/auth/remembered_session.dart';
import 'package:invoiso/utils/device_secrets.dart';
import 'package:path/path.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final helper = DatabaseHelper();
  late Directory root;
  late Directory install;
  late Map<String, String> secrets;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => install.path,
    );
    messenger.setMockMethodCallHandler(
        const MethodChannel('invoiso/device_secrets'), (call) async {
      final name = call.arguments['name'] as String;
      switch (call.method) {
        case 'read':
          return secrets[name];
        case 'write':
          secrets[name] = call.arguments['value'] as String;
        case 'delete':
          secrets.remove(name);
      }
      return null;
    });
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('invoiso-reliability-');
    install = await Directory(join(root.path, 'installation')).create();
    secrets = {};
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    await helper.close();
    await root.delete(recursive: true);
  });

  Future<Database> startup() async {
    await CompanyRegistryService.ensureDefaultCompanyRegistered();
    helper.setActiveFileNameBeforeFirstOpen(
        await CompanyRegistryService.getActiveCompanyDbFileName(),
        allowCreate: false);
    return helper.database;
  }

  test('a lost preferences registry preserves the selected company on reopen',
      () async {
    await startup();
    final branch = await CompanyRegistryService.createCompany('Second shop');
    await CompanyRegistryService.switchToCompany(branch.id);
    await (await helper.database)
        .insert('customers', {'id': 'c', 'name': 'Existing customer'});
    await helper.close();
    SharedPreferences.setMockInitialValues({
      'company_registry': '{invalid',
      'active_company_id': false,
    });
    final reopened = await startup();
    expect(await CompanyRegistryService.getActiveCompanyId(), branch.id);
    expect(await reopened.query('customers'), hasLength(1));
  });

  test('valid preferences can repair a recovery copy with invalid UTF-8',
      () async {
    final live = await startup();
    await live
        .insert('customers', {'id': 'keep', 'name': 'Keep this customer'});
    await helper.close();
    final copy = File(await CompanyRegistryService.recoveryMetadataPath);
    await copy.writeAsBytes([0xff, 0xff]);
    final reopened = await startup();
    expect((await reopened.query('customers')).single['id'], 'keep');
    expect(jsonDecode(await copy.readAsString())['active'], defaultCompanyId);
  });

  test(
      'both registry copies missing requires explicit selection for multiple companies',
      () async {
    final original = await startup();
    await original.insert('customers', {'id': 'main', 'name': 'Main Customer'});
    final branch = await CompanyRegistryService.createCompany('Branch');
    await CompanyRegistryService.switchToCompany(branch.id);
    await (await helper.database)
        .insert('customers', {'id': 'branch', 'name': 'Branch Customer'});
    await helper.close();
    await File(await CompanyRegistryService.recoveryMetadataPath).delete();
    SharedPreferences.setMockInitialValues({});
    await expectLater(CompanyRegistryService.ensureDefaultCompanyRegistered(),
        throwsA(isA<CompanySelectionRequired>()));
    expect(await CompanyRegistryService.getActiveCompanyId(), isNull);
    final candidates = await CompanyRegistryService.recoveryCandidates();
    expect(candidates.map((company) => company.id),
        unorderedEquals([defaultCompanyId, branch.id]));
    await CompanyRegistryService.selectRecoveryCompany(branch.id);
    final reopened = await startup();
    expect((await reopened.query('customers')).single['id'], 'branch');
  });

  test(
      'concurrent opens share one connection and corrupted bytes are preserved',
      () async {
    await CompanyRegistryService.ensureDefaultCompanyRegistered();
    helper.setActiveFileNameBeforeFirstOpen('invoice_manager.db',
        allowCreate: false);
    final connections =
        await Future.wait(List.generate(12, (_) => helper.database));
    expect(connections.every((db) => identical(db, connections.first)), isTrue);
    await helper.close();
    final file = File(connections.first.path);
    final before = List<int>.filled(4096, 0x77);
    await file.writeAsBytes(before);
    await expectLater(helper.database, throwsA(anything));
    expect(await file.readAsBytes(), before);
  });

  test('snapshot contains committed WAL pages and excludes rolled back writes',
      () async {
    final live = await startup();
    await live.rawQuery('PRAGMA journal_mode=WAL');
    await live.execute('PRAGMA wal_autocheckpoint=0');
    await live.insert('customers', {'id': 's1', 'name': 'Committed'});
    final start = File('${live.path}-wal');
    expect(await start.length(), greaterThan(32));
    await expectLater(live.transaction((tx) async {
      await tx.insert('customers', {'id': 's2', 'name': 'Interrupted'});
      throw StateError('Simulated interruption');
    }), throwsStateError);
    final path = join(root.path, 'wal.invoicedb');
    await SqliteSnapshot.create(live, path, maxVersion: helper.dbVersion);
    final saved =
        await openDatabase(path, readOnly: true, singleInstance: false);
    try {
      expect((await saved.query('customers')).map((r) => r['id']), ['s1']);
    } finally {
      await saved.close();
    }
  });

  test('failed migration leaves its schema version, rows and safety snapshot',
      () async {
    final source = await startup();
    final path = source.path;
    await source.insert('customers', {'id': 'c', 'name': 'Keep'});
    await source.execute('DROP TABLE purchase_bills');
    await source.setVersion(61);
    await helper.close();
    await expectLater(helper.database, throwsA(anything));
    final original =
        await openDatabase(path, readOnly: true, singleInstance: false);
    try {
      expect(await original.getVersion(), 61);
      expect(await original.query('customers'), hasLength(1));
      final safetyFiles = await install
          .list()
          .where((file) => file.path.contains('.pre-migration-'))
          .toList();
      expect(safetyFiles, hasLength(1));
      expect(
          await SqliteSnapshot.validate(safetyFiles.single.path,
              maxVersion: helper.dbVersion),
          61);
    } finally {
      await original.close();
    }
  });

  test('encrypted all-company backup restores into a separate installation',
      () async {
    final original = await startup();
    const phrase = 'test-shop recovery phrase';
    await original
        .insert('customers', {'id': 'main-c', 'name': 'Main customer'});
    await UserService.insertUser(User(
        id: 'keeper',
        username: 'keeper',
        password: 'test-account password',
        userType: 'admin'));
    final branch = await CompanyRegistryService.createCompany('Branch');
    await CompanyRegistryService.switchToCompany(branch.id);
    await (await helper.database)
        .insert('customers', {'id': 'b-c', 'name': 'Branch customer'});
    final result = await BackupManager().createBackup(
        companyId: branch.id,
        companyName: branch.name,
        allCompanies: true,
        passphrase: phrase,
        customPath: join(root.path, 'portable'));
    expect(result.success, true, reason: result.message);
    final path = result.filePath!;
    expect(
        await BackupManager()
            .verifyBackup(path, passphrase: 'wrong passphrase'),
        false);
    expect(await BackupManager().verifyBackup(path, passphrase: phrase), true);
    final broken = File(join(root.path, 'damaged.invoicedb'));
    final bytes = await File(path).readAsBytes();
    bytes[bytes.length - 1] ^= 1;
    await broken.writeAsBytes(bytes);
    expect(await BackupManager().verifyBackup(broken.path, passphrase: phrase),
        false);
    await helper.close();

    SharedPreferences.setMockInitialValues({});
    install =
        await Directory(join(root.path, 'different_installation')).create();
    await startup();
    final restored = await BackupManager()
        .restoreBackup(backupPath: path, passphrase: phrase);
    expect(restored.success, true, reason: restored.message);
    await helper.close();
    final selected = await startup();
    expect(await CompanyRegistryService.getActiveCompanyId(), branch.id);
    expect((await selected.query('customers')).single['id'], 'b-c');
    await CompanyRegistryService.switchToCompany(defaultCompanyId);
    expect((await (await helper.database).query('customers')).single['id'],
        'main-c');
    expect((await UserService.getUser('keeper', 'test-account password'))?.id,
        'keeper');
  });

  test('startup replays a restore interrupted after replacing a live file',
      () async {
    final live = join(install.path, 'file');
    final staging = await Directory(join(install.path, 'stage')).create();
    final incoming = join(staging.path, 'incoming');
    final previous = join(staging.path, 'previous');
    await File(live).writeAsString('replacement');
    await File(previous).writeAsString('original');
    await File(join(install.path, '.invoiso-restore.json'))
        .writeAsString(jsonEncode([
      {'live': live, 'incoming': incoming, 'previous': previous},
    ]));
    await RestoreJournal.recover(install.path);
    await RestoreJournal.recover(install.path);
    expect(await File(live).readAsString(), 'original');
    expect(await File(incoming).readAsString(), 'replacement');
  });

  test(
      'daily and weekly retention preserves the newest point and ignores manual files',
      () {
    final names = [
      for (var day = 1; day <= 25; day++)
        'auto_2026-12-${day.toString().padLeft(2, '0')}_120000.invoicedb',
      'manual.invoicedb',
    ];
    final retained = AndroidBackupSchedule.retainedFiles(names);
    expect(retained, hasLength(9));
    expect(retained, containsAll([names[24], names[19], names[12], names[5]]));
    expect(retained, isNot(contains('manual.invoicedb')));
    expect(
        AndroidBackupSchedule.dayFromName('auto_2026-02-30_120000.invoicedb'),
        isNull);
    expect(
        AndroidBackupSchedule.dayFromName('auto_2026-12-25_manual.invoicedb'),
        isNull);
  });

  test(
      'remembered sessions require an enrolled account with current credentials and role',
      () async {
    await startup();
    await UserService.insertUser(User(
        id: 'staff',
        username: 'staff',
        password: 'synthetic credential',
        userType: 'admin'));
    final staff = (await UserService.getUserById('staff'))!;
    final session = RememberedSession(DeviceSecrets());
    expect(await session.restore(defaultCompanyId, null), isNull);
    await session.remember(defaultCompanyId, staff);
    expect(secrets.values.single, isNot(contains('synthetic credential')));
    expect(
        (await RememberedSession(DeviceSecrets())
                .restore(defaultCompanyId, null))
            ?.id,
        staff.id);
    await UserService.updatePassword(staff.id, 'updated synthetic credential');
    expect(await session.restore(defaultCompanyId, null), isNull);
    final updated = (await UserService.getUserById(staff.id))!;
    await session.remember(defaultCompanyId, updated);
    await UserService.updateUser(User(
        id: staff.id,
        username: staff.username,
        password: '',
        userType: 'user'));
    expect(await session.restore(defaultCompanyId, null), isNull);
    final demoted = (await UserService.getUserById(staff.id))!;
    await session.remember(defaultCompanyId, demoted);
    expect(
        await session.restore(defaultCompanyId, const Duration(minutes: 30),
            clock: DateTime.now().add(const Duration(hours: 1))),
        isNull);
    expect(await UserService.getUserById(staff.id), isNotNull);
    await session.remember(defaultCompanyId, demoted);
    await session.clear();
    expect(await session.restore(defaultCompanyId, null), isNull);
  });
}
