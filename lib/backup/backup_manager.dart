import 'dart:io';
import 'dart:convert';
import 'package:invoiso/common/app_config.dart';
import 'package:invoiso/database/company_registry_service.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/invoice_attachment_service.dart';
import 'package:invoiso/services/templates/template_pack_store.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:invoiso/backup/backup_encryption.dart';
import 'package:invoiso/backup/android_backup_schedule.dart';
import 'package:invoiso/database/sqlite_snapshot.dart';
import 'package:invoiso/database/restore_journal.dart';
import 'package:invoiso/models/company_profile.dart';
import 'package:invoiso/services/auth/remembered_session.dart';
import 'package:invoiso/utils/fs_utils.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path_provider/path_provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:share_plus/share_plus.dart';
import 'package:uuid/uuid.dart';

import 'package:invoiso/common/common.dart';
import 'package:invoiso/models/backup_info.dart';
import 'package:invoiso/models/backup_results.dart';

class BackupManager {
  static const String _backupExtension = '.invoicedb';
  static const String _jsonExtension = '.json';
  // Inside a zip .invoicedb: the database, plus attachments/<invoice>/<file>
  // and templates/<templateId>.invoiso (the installed template this company
  // prints with, still encrypted).
  static const String _zipDbName = 'invoice.db';
  static const String _zipAttachmentsDir = 'attachments';
  static const String _zipTemplatesDir = 'templates';

  // Tables excluded from JSON exports (contain sensitive data).
  static const Set<String> _excludedFromJsonExport = {'users'};

  // Restore order ensures parent tables are inserted before child tables,
  // preventing foreign-key constraint violations.
  static const List<String> _restoreTableOrder = [
    'customers',
    'products',
    'product_metadata',
    'company_info',
    'settings',
    'invoices',
    'invoice_items',
    'invoice_payments',
    'invoice_attachments',
    'customer_credits',
    'refunds',
    'suppliers',
    'purchase_bills',
    'purchase_bill_items',
    'supplier_payments',
    'stock_transactions',
    'cash_ledger',
    'cash_ledger_history',
  ];

  static bool _busy = false;
  static const _manifestName = 'manifest.json';

  Future<BackupResult> createBackup({
    required String companyId,
    required String companyName,
    String? customPath,
    BackupType type = BackupType.database,
    bool allCompanies = false,
    String? passphrase,
    String? automaticDay,
  }) =>
      _runBackupOperation(() async {
        final timestamp = DateTime.now().toIso8601String().replaceAll(':', '-');
        final name = automaticDay == null
            ? 'invoice_backup_${_sanitizeForFilename(companyName)}_$timestamp'
            : 'auto_${automaticDay}_$timestamp';
        final path = type == BackupType.database
            ? await _createDatabaseBackup(
                name, customPath, companyId, companyName,
                allCompanies: allCompanies, passphrase: passphrase)
            : await _createJsonBackup(name, customPath, companyId);
        return BackupResult(
            success: true,
            message: 'Backup created successfully',
            filePath: path,
            timestamp: DateTime.now());
      });

  Future<BackupResult> _runBackupOperation(
      Future<BackupResult> Function() job) async {
    if (_busy) {
      return BackupResult(
          success: false,
          message: 'A backup or restore is already in progress.');
    }
    _busy = true;
    var locked = false;
    try {
      locked = await AndroidBackupStorage.acquire();
      if (!locked) {
        return BackupResult(
            success: false,
            message: 'Another backup or restore is in progress.');
      }
      return await job();
    } catch (error) {
      final reason = error is FormatException
          ? error.message
          : error is StateError
              ? error.message
              : 'Check available storage and try again.';
      return BackupResult(success: false, message: reason);
    } finally {
      _busy = false;
      if (locked) await AndroidBackupStorage.release();
    }
  }

  Future<String> _createDatabaseBackup(
      String name, String? customPath, String companyId, String companyName,
      {bool allCompanies = false,
      String? passphrase,
      Database? database,
      List<CompanyProfile>? profiles,
      bool safety = false}) async {
    final activeDb = database ?? await DatabaseHelper().database;
    final dir = customPath ?? await _getBackupDirectory(companyId);
    final root = await ensureDirectory(dir);
    await for (final candidate in root.list(followLinks: false)) {
      if (candidate is Directory &&
          basename(candidate.path).startsWith('.invoiso-snapshot-') &&
          DateTime.now()
                  .difference((await candidate.stat()).modified)
                  .inHours >=
              24) {
        await candidate.delete(recursive: true);
      }
    }
    final stage = await root.createTemp('.invoiso-snapshot-');
    final encoder = ZipFileEncoder();
    final archive = File(join(stage.path, 'snapshot.zip'));
    final checksums = <String, String>{};
    final schemas = <String, int>{};
    final missingAssets = <String>[];
    final entries = allCompanies
        ? profiles ?? await CompanyRegistryService.listCompanies()
        : [
            CompanyProfile(
                id: companyId,
                name: companyName,
                dbFileName: basename(activeDb.path),
                createdAt: DateTime.now())
          ];
    if (entries.isEmpty ||
        !entries.any((c) =>
            c.id == companyId && c.dbFileName == basename(activeDb.path))) {
      await stage.delete(recursive: true);
      throw StateError('The active company changed. Start the backup again.');
    }

    Future<void> add(File file, String entry) async {
      checksums[entry] = (await sha256.bind(file.openRead()).first).toString();
      await encoder.addFile(file, entry);
    }

    try {
      encoder.create(archive.path);
      try {
        for (final company in entries) {
          final sourcePath = join(dirname(activeDb.path), company.dbFileName);
          final isActive = sourcePath == activeDb.path;
          if (!await File(sourcePath).exists()) {
            throw StateError('Database for ${company.name} is unavailable.');
          }
          final db =
              isActive ? activeDb : await _openSnapshotSource(sourcePath);
          final snapshot = join(stage.path, '${company.id}.snapshot');
          try {
            schemas[company.id] = await SqliteSnapshot.create(db, snapshot,
                maxVersion: DatabaseHelper().dbVersion);
          } finally {
            if (!isActive) await db.close();
          }
          final prefix = allCompanies ? 'companies/${company.id}/' : '';
          final saved = await openDatabase(snapshot, singleInstance: false);
          try {
            await _clearDeviceSettings(saved);
            final photos = await _snapshotRows(saved, 'invoice_attachments');
            final photosRoot = isActive
                ? InvoiceAttachmentService.companyDir
                : InvoiceAttachmentService.companyDirFor(
                    dirname(sourcePath), basename(sourcePath));
            for (final photo in photos) {
              final invoice = photo['invoice_id'] as String;
              final filename = photo['file_name'] as String;
              if (!_safePart(invoice) || !_safePart(filename)) {
                throw const FormatException(
                    'An invoice attachment has an invalid path.');
              }
              final file = File(join(photosRoot, invoice, filename));
              final entry = '$prefix$_zipAttachmentsDir/$invoice/$filename';
              if (!await file.exists()) {
                if (!safety) {
                  throw StateError(
                      'An attachment is missing or changed during backup. Check invoice $invoice.');
                }
                missingAssets.add(entry);
                continue;
              }
              await add(file, entry);
            }
            final templateId = await _activeTemplateId(saved);
            if (templateId != null) {
              final filename = '$templateId.invoiso';
              if (!_safePart(filename)) {
                throw const FormatException('Invalid template ID.');
              }
              final entry = '$prefix$_zipTemplatesDir/$filename';
              final bytes = await TemplatePackStore().bytesOf(templateId);
              if (bytes == null) {
                if (!safety) {
                  throw const FormatException(
                      'The active template file is missing. Reinstall it before backing up.');
                }
                missingAssets.add(entry);
              } else {
                final file =
                    await File(join(stage.path, filename)).writeAsBytes(bytes);
                await add(file, entry);
              }
            }
          } finally {
            await saved.close();
          }
          await add(File(snapshot), '$prefix$_zipDbName');
        }
        if (allCompanies) {
          final templates = TemplatePackStore();
          for (final template in await templates.list()) {
            final filename = '${template.templateId}.invoiso';
            if (!_safePart(filename)) {
              throw const FormatException('Invalid template ID.');
            }
            final bytes = await templates.bytesOf(template.templateId);
            if (bytes == null) {
              if (!safety) {
                throw const FormatException(
                    'An installed template file is missing.');
              }
              missingAssets.add('$_zipTemplatesDir/$filename');
              continue;
            }
            final file =
                await File(join(stage.path, filename)).writeAsBytes(bytes);
            await add(file, '$_zipTemplatesDir/$filename');
          }
        }
        final oldManifest = File(join(stage.path, _manifestName));
        await oldManifest.writeAsString(
            jsonEncode({
              'version': 1,
              'createdAt': DateTime.now().toUtc().toIso8601String(),
              'appVersion': AppConfig.version,
              'scope': allCompanies ? 'all' : 'company',
              'activeCompany': companyId,
              'companies': entries.map((c) => c.toJson()).toList(),
              'schemas': schemas,
              'sha256': checksums,
              if (missingAssets.isNotEmpty) 'missingAssets': missingAssets,
            }),
            flush: true);
        await encoder.addFile(oldManifest, _manifestName);
      } finally {
        await encoder.close();
      }

      await _inspectArchive(archive, await stage.createTemp('verify-'));
      final candidate =
          passphrase == null ? archive : File(join(stage.path, 'encrypted'));
      if (passphrase != null) {
        await BackupEncryption.encrypt(archive, candidate, passphrase);
        final proof = File(join(stage.path, 'proof.zip'));
        await BackupEncryption.decrypt(candidate, proof, passphrase);
        final digest = await sha256.bind(archive.openRead()).first;
        if (digest != await sha256.bind(proof.openRead()).first) {
          throw const FormatException('Could not verify the encrypted backup.');
        }
      }
      final output = await candidate.open(mode: FileMode.append);
      try {
        await output.flush();
      } finally {
        await output.close();
      }
      return (await candidate.rename(join(root.path, '$name$_backupExtension')))
          .path;
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }

  Future<Database> _openSnapshotSource(String sourcePath) async {
    await SqliteSnapshot.validate(sourcePath,
        maxVersion: DatabaseHelper().dbVersion, quick: true);
    return openDatabase(sourcePath, singleInstance: false);
  }

  static bool _safePart(String value) =>
      value.isNotEmpty &&
      value != '.' &&
      value != '..' &&
      !value.contains(RegExp(r'[/\\:\x00-\x1f]'));

  Future<List<Map<String, Object?>>> _snapshotRows(
      Database db, String table) async {
    final present = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table]);
    if (present.isEmpty) return [];
    return db.query(table);
  }

  Future<String?> _activeTemplateId(Database saved) async {
    final rows = await saved.query('settings',
        where: 'key = ?', whereArgs: [SettingKey.activeTemplatePack.key]);
    final id = rows.firstOrNull?['value'] as String?;
    return id == null || id.isEmpty ? null : id;
  }

  Future<void> _clearDeviceSettings(Database db) async {
    await db.delete('settings',
        where: 'key LIKE ?', whereArgs: ['auth_session_revision:%']);
    final key = SettingKey.androidPrinterPreferences.key;
    final rows = await db.query('settings', where: 'key = ?', whereArgs: [key]);
    if (rows.isEmpty) return;
    final value = rows.single['value'];
    if (value is String) {
      try {
        final data = jsonDecode(value);
        if (data is Map && data['paper'] is String) {
          await db.update(
              'settings',
              {
                'value': jsonEncode({'paper': data['paper']})
              },
              where: 'key = ?',
              whereArgs: [key]);
          return;
        }
      } on FormatException {
        // A malformed device setting has no portable information.
      }
    }
    await db.delete('settings', where: 'key = ?', whereArgs: [key]);
  }

  // Installs templates from a restored zip through the normal install rules
  // (missing → installed, older here → updated, newer here → kept). A
  // template problem never fails the restore.
  Future<void> _installBackedUpTemplates(String dir) async {
    final folder = Directory(dir);
    if (!await folder.exists()) return;
    final store = TemplatePackStore();
    await for (final f in folder.list()) {
      if (f is! File || !f.path.endsWith('.invoiso')) continue;
      try {
        await store.install(await f.readAsBytes());
      } catch (_) {}
    }
  }

  // A zip starts with "PK"; a bare SQLite backup with "SQLite format 3".
  Future<bool> _isZip(String path) async {
    final raf = await File(path).open();
    try {
      final header = await raf.read(2);
      return header.length == 2 && header[0] == 0x50 && header[1] == 0x4B;
    } finally {
      await raf.close();
    }
  }

  Future<Map<String, dynamic>?> _inspectArchive(File zip, Directory out) async {
    final input = InputFileStream(zip.path);
    final names = <String>{};
    final actual = <String, String>{};
    try {
      final archive = ZipDecoder().decodeStream(input, verify: true);
      for (final entry in archive.files) {
        final parts = entry.name.split('/');
        if (entry.isDirectory && parts.last.isEmpty) parts.removeLast();
        if (parts.isEmpty || !parts.every(_safePart) || entry.isSymbolicLink) {
          throw const FormatException(
              'Backup contains an unsafe archive path.');
        }
        if (!entry.isFile) continue;
        final name = parts.join('/');
        if (!names.add(name.toLowerCase())) {
          throw const FormatException(
              'Backup contains duplicate archive paths.');
        }
        final companyEntry = parts.length >= 3 && parts.first == 'companies';
        final nested = companyEntry ? parts.sublist(2) : parts;
        if (!(name == _manifestName ||
            (nested.length == 1 && nested.first == _zipDbName) ||
            (nested.length == 3 && nested.first == _zipAttachmentsDir) ||
            (nested.length == 2 &&
                nested.first == _zipTemplatesDir &&
                nested.last.endsWith('.invoiso')))) {
          throw const FormatException(
              'Backup contains an unexpected archive entry.');
        }
        final target = joinAll([out.path, ...parts]);
        await Directory(dirname(target)).create(recursive: true);
        final stream = OutputFileStream(target);
        try {
          entry.writeContent(stream);
        } finally {
          await stream.close();
        }
        if (name != _manifestName) {
          actual[name] =
              (await sha256.bind(File(target).openRead()).first).toString();
        }
      }
    } finally {
      await input.close();
    }
    final manifest = File(join(out.path, _manifestName));
    if (!await manifest.exists()) {
      await SqliteSnapshot.validate(join(out.path, _zipDbName),
          maxVersion: DatabaseHelper().dbVersion);
      return null;
    }
    final data =
        jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
    if (data['version'] != 1 || !{'all', 'company'}.contains(data['scope'])) {
      throw const FormatException('Unsupported backup format version.');
    }
    final expected = data['sha256'] as Map<String, dynamic>;
    if (expected.length != actual.length ||
        actual.entries.any((entry) => expected[entry.key] != entry.value)) {
      throw const FormatException('Backup file checksums did not match.');
    }
    final companies = _companies(data);
    final schemas = data['schemas'] as Map<String, dynamic>;
    for (final company in companies) {
      final base = data['scope'] == 'all'
          ? join(out.path, 'companies', company.id)
          : out.path;
      final version = await SqliteSnapshot.validate(join(base, _zipDbName),
          maxVersion: DatabaseHelper().dbVersion);
      if (schemas[company.id] != version) {
        throw const FormatException('Backup schema metadata did not match.');
      }
    }
    return data;
  }

  List<CompanyProfile> _companies(Map<String, dynamic> data) {
    final profiles = (data['companies'] as List)
        .map((item) => CompanyProfile.fromJson(item as Map<String, dynamic>))
        .toList();
    final ids = <String>{};
    final files = <String>{};
    if (profiles.isEmpty ||
        (data['scope'] == 'company' && profiles.length != 1) ||
        !profiles.any((c) => c.id == data['activeCompany']) ||
        profiles.any((c) =>
            !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(c.id) ||
            !RegExp(r'^[A-Za-z0-9_-]+[.]db$').hasMatch(c.dbFileName) ||
            !ids.add(c.id) ||
            !files.add(c.dbFileName))) {
      throw const FormatException(
          'Backup company identities are invalid or ambiguous.');
    }
    return profiles;
  }

  // Create JSON export backup (excludes sensitive tables such as 'users')
  Future<String> _createJsonBackup(
    String backupName,
    String? customPath,
    String companyId,
  ) async {
    final backupDir = customPath != null
        ? (await ensureDirectory(customPath)).path
        : await _getBackupDirectory(companyId);
    final backupPath = join(backupDir, '$backupName$_jsonExtension');

    final backupData = await _exportDataToJson(await DatabaseHelper().database);

    await File(backupPath).writeAsString(jsonEncode(backupData));

    return backupPath;
  }

  // Export database data to JSON format (sensitive tables excluded)
  Future<Map<String, dynamic>> _exportDataToJson(Database database) async {
    final backupData = <String, dynamic>{};

    final tables = await database.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'");

    for (final table in tables) {
      final tableName = table['name'] as String;
      if (_excludedFromJsonExport.contains(tableName)) continue;
      final tableData = await database.query(tableName);
      backupData[tableName] = tableData;
    }

    backupData['_metadata'] = {
      'created_at': DateTime.now().toIso8601String(),
      'version': '1.0',
      'app_name': AppConfig.name,
      'backup_type': 'json_export',
      'record_count': backupData.length - 1,
    };

    return backupData;
  }

  // Restore from backup
  Future<String> previewRestore(String backupPath, {String? passphrase}) async {
    final cache = await getTemporaryDirectory();
    final dir = await cache.createTemp('invoiso_preview_');
    try {
      if (backupPath.endsWith(_jsonExtension)) {
        final json = jsonDecode(await File(backupPath).readAsString());
        if (json is! Map) throw const FormatException('Invalid JSON export.');
        return 'JSON data import: replaces business tables in the active company. User accounts are separate.';
      }
      final backup = await _openBackup(File(backupPath), dir, passphrase);
      final manifest = backup.manifest;
      if (manifest == null) {
        return 'Legacy backup: replaces the active company, including user accounts. Verify that it belongs to this business.';
      }
      final companies = _companies(manifest).map((c) => c.name).join(', ');
      final missing = manifest['missingAssets'] as List?;
      final scope = manifest['scope'] == 'all'
          ? 'Matching company databases will be replaced. Other companies will be kept.'
          : 'Replaces the active company database, including its user accounts.';
      return 'Backup date: ${manifest['createdAt']}\nCompanies: $companies\n$scope'
          '${missing == null ? '' : '\nSome files were already missing when this safety backup was made.'}';
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<String> backupFingerprint(String path) async =>
      (await sha256.bind(File(path).openRead()).first).toString();

  Future<bool> isEncryptedBackup(String path) =>
      BackupEncryption.isEncrypted(File(path));

  Future<({File database, Map<String, dynamic>? manifest})> _openBackup(
      File file, Directory dir, String? passphrase) async {
    if (!file.path.endsWith(_backupExtension)) {
      throw const FormatException('Select an .invoicedb backup file.');
    }
    File source = file;
    if (await BackupEncryption.isEncrypted(file)) {
      if (passphrase == null || passphrase.isEmpty) {
        throw const FormatException('Enter the backup recovery passphrase.');
      }
      source = File(join(dir.path, 'decrypted.zip'));
      await BackupEncryption.decrypt(file, source, passphrase);
    }
    if (await _isZip(source.path)) {
      final manifest = await _inspectArchive(source, dir);
      return (database: File(join(dir.path, _zipDbName)), manifest: manifest);
    }
    await SqliteSnapshot.validate(source.path,
        maxVersion: DatabaseHelper().dbVersion);
    return (database: source, manifest: null);
  }

  Future<BackupResult> restoreBackup({
    required String backupPath,
    String? passphrase,
    String? expectedFingerprint,
  }) =>
      _runBackupOperation(() async {
        final live = await DatabaseHelper().database;
        final original = File(backupPath);
        if (!await original.exists()) {
          throw const FormatException('Backup file not found.');
        }
        final support = Directory(dirname(live.path));
        if (await RestoreJournal.pending(support.path)) {
          throw StateError(
              'Restart Invoiso to recover the interrupted restore first.');
        }
        await for (final entity in support.list(followLinks: false)) {
          if (entity is Directory &&
              basename(entity.path).startsWith('.invoiso-restore-') &&
              DateTime.now()
                      .difference((await entity.stat()).modified)
                      .inHours >=
                  24) {
            await entity.delete(recursive: true);
          }
        }
        final stage = await support.createTemp('.invoiso-restore-');
        try {
          final file = expectedFingerprint == null
              ? original
              : await original
                  .copy(join(stage.path, 'selected${extension(backupPath)}'));
          if (expectedFingerprint != null &&
              await backupFingerprint(file.path) != expectedFingerprint) {
            throw const FormatException(
                'The selected file changed. Preview the backup again.');
          }
          final active = await CompanyRegistryService.getActiveCompanyId() ??
              defaultCompanyId;
          if (Platform.isAndroid) await RememberedSession.instance.clear();
          final name = await CompanyRegistryService.getActiveCompanyName();
          if (backupPath.endsWith(_jsonExtension)) {
            await _createDatabaseBackup(
                'pre_json_${const Uuid().v4()}', null, active, name,
                safety: true);
            await _restoreFromJsonBackup(file.path);
          } else {
            final unpack = await stage.createTemp('unpack-');
            final backup = await _openBackup(file, unpack, passphrase);
            await _restoreStaged(backup.database, backup.manifest, unpack,
                stage, live.path, active, name);
          }
          return BackupResult(
              success: true,
              message: 'Backup restored successfully',
              filePath: backupPath,
              timestamp: DateTime.now());
        } finally {
          if (!await RestoreJournal.pending(support.path)) {
            await stage.delete(recursive: true);
          }
        }
      });

  Future<void> _restoreStaged(
      File source,
      Map<String, dynamic>? manifest,
      Directory unpack,
      Directory stage,
      String activePath,
      String active,
      String activeName) async {
    final root = dirname(activePath);
    final all = manifest?['scope'] == 'all';
    final current = await CompanyRegistryService.listCompanies();
    final profiles =
        manifest == null ? <CompanyProfile>[] : _companies(manifest);
    // A portable single-company backup always targets the explicitly selected
    // current company. Reject a known different company unless the target is empty.
    if (!all && profiles.isNotEmpty && profiles.single.id != active) {
      final db = await DatabaseHelper().database;
      for (final table in [
        'invoices',
        'products',
        'customers',
        'purchase_bills'
      ]) {
        if ((await db.query(table, limit: 1)).isNotEmpty) {
          throw const FormatException(
              'This backup belongs to another company. Select an empty company before restoring.');
        }
      }
    }
    if (all) {
      for (final company in profiles) {
        if (current.any((c) =>
            (c.id == company.id) != (c.dbFileName == company.dbFileName))) {
          throw const FormatException(
              'A restored company conflicts with an existing database identity.');
        }
        if (!current.any((c) => c.dbFileName == company.dbFileName) &&
            await File(join(root, company.dbFileName)).exists()) {
          throw const FormatException(
              'A restored company conflicts with an unregistered database file.');
        }
      }
    }

    final moves = <RestoreMove>[];
    final destinations = <String>[];
    final templates = <String>[];
    void move(String live, String? incoming) {
      moves.add((
        live: live,
        incoming: incoming,
        previous: join(stage.path, 'original', moves.length.toString())
      ));
    }

    for (final company in all ? profiles : <CompanyProfile?>[null]) {
      final base = company == null
          ? unpack.path
          : join(unpack.path, 'companies', company.id);
      final path =
          company == null ? activePath : join(root, company.dbFileName);
      final incoming = join(stage.path, 'staged', basename(path));
      await Directory(dirname(incoming)).create(recursive: true);
      await (company == null ? source : File(join(base, _zipDbName)))
          .copy(incoming);
      final db = await DatabaseHelper().openValidatedFile(incoming);
      try {
        await _clearDeviceSettings(db);
        await SqliteSnapshot.validateConnection(db);
      } finally {
        await db.close();
      }
      destinations.add(path);
      // Move old sidecars away before opening the replacement.
      for (final suffix in ['-wal', '-shm', '-journal']) {
        move('$path$suffix', null);
      }
      move(path, incoming);
      final incomingPhotos = join(base, _zipAttachmentsDir);
      final photos = company == null
          ? InvoiceAttachmentService.companyDir
          : InvoiceAttachmentService.companyDirFor(root, company.dbFileName);
      move(photos,
          await Directory(incomingPhotos).exists() ? incomingPhotos : null);
      templates.add(join(base, _zipTemplatesDir));
    }
    if (all) {
      templates.add(join(unpack.path, _zipTemplatesDir));
      final registry = File(join(stage.path, 'registry.json'));
      await registry.writeAsString(
          jsonEncode({
            'active': manifest!['activeCompany'],
            'companies': [
              ...profiles.map((c) => c.toJson()),
              for (final c in current)
                if (!profiles.any((p) => p.id == c.id)) c.toJson(),
            ],
          }),
          flush: true);
      move(await CompanyRegistryService.recoveryMetadataPath, registry.path);
    }

    await DatabaseHelper().replaceDatabase(
      (_) => RestoreJournal.apply(root, moves, () async {
        for (final path in destinations) {
          await SqliteSnapshot.validate(path,
              maxVersion: DatabaseHelper().dbVersion);
        }
      }),
      safetyBackup: (db) => _createDatabaseBackup(
          'pre_restore_${const Uuid().v4()}', null, active, activeName,
          allCompanies: all, database: db, profiles: current, safety: true),
    );
    for (final folder in templates) {
      await _installBackedUpTemplates(folder);
    }
  }

  // Restore from JSON backup
  Future<void> _restoreFromJsonBackup(String backupPath) async {
    final jsonContent = await File(backupPath).readAsString();
    final backupData = jsonDecode(jsonContent) as Map<String, dynamic>;

    // Validate metadata version
    const supportedVersion = '1.0';
    final metadata = backupData['_metadata'] as Map<String, dynamic>?;
    if (metadata != null) {
      final backupVersion = metadata['version'] as String?;
      if (backupVersion != null && backupVersion != supportedVersion) {
        throw FormatException(
          'Incompatible backup version: $backupVersion. '
          'This backup was created with a newer version of the app.',
        );
      }
    }

    final database = await DatabaseHelper().database;

    // A backup from a newer build can carry tables/columns we don't have —
    // refuse up front instead of failing mid-restore with a raw SQL error.
    for (final entry in backupData.entries) {
      // android_metadata is sqflite's own table on Android, not app data.
      if (entry.key.startsWith('_') ||
          entry.key == 'android_metadata' ||
          entry.key == 'users') {
        continue;
      }
      if (!RegExp(r'^[a-z][a-z_0-9]*$').hasMatch(entry.key)) {
        throw const FormatException('Invalid table name in JSON export.');
      }
      final cols = (await database.rawQuery('PRAGMA table_info(${entry.key})'))
          .map((c) => c['name'] as String)
          .toSet();
      final unknown = cols.isEmpty
          ? entry.key
          : (entry.value as List<dynamic>)
              .expand((row) => (row as Map<String, dynamic>).keys)
              .where((k) => !cols.contains(k))
              .map((k) => '${entry.key}.$k')
              .firstOrNull;
      if (unknown != null) {
        throw FormatException(
          'This backup was created by a newer version of the app '
          '(unknown $unknown). Update the app to restore it.',
        );
      }
    }

    await database.transaction((txn) async {
      // Onboarding is device setup, not company data — a backup taken before
      // the wizard existed must not send the user through it again.
      final onboarding = await txn.query('settings',
          where: 'key = ?', whereArgs: ['onboarding_completed']);

      // Clear existing data in reverse FK order
      for (final tableName in _restoreTableOrder.reversed) {
        await txn.delete(tableName);
      }

      // Restore in FK-safe order (parents before children)
      for (final tableName in _restoreTableOrder) {
        if (!backupData.containsKey(tableName)) continue;
        final tableData = backupData[tableName] as List<dynamic>;
        for (final row in tableData) {
          final values = Map<String, dynamic>.from(row as Map<String, dynamic>);
          // Pre-v37 backups have no invoice_items.id.
          if (tableName == 'invoice_items' && values['id'] == null) {
            values['id'] = const Uuid().v4();
          }
          await txn.insert(
            tableName,
            values,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
      if (onboarding.isNotEmpty) {
        await txn.insert('settings', onboarding.first,
            conflictAlgorithm: ConflictAlgorithm.replace);
      }

      // Restore any tables not in the ordered list (excluding metadata keys)
      for (final entry in backupData.entries) {
        if (entry.key.startsWith('_') ||
            entry.key == 'android_metadata' ||
            entry.key == 'users') {
          continue;
        }
        if (_restoreTableOrder.contains(entry.key)) continue;
        final tableData = entry.value as List<dynamic>;
        for (final row in tableData) {
          await txn.insert(
            entry.key,
            row as Map<String, dynamic>,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
    });
  }

  // Get list of a company's available backups (its own store, plus — for the
  // default company only — the pre-multi-company flat store and the legacy
  // Documents store, so users upgrading from an earlier build still see the
  // backups they made before companies existed).
  Future<List<BackupInfo>> getBackupList(String companyId) async {
    final backups = <String, BackupInfo>{};

    for (final dirPath in {
      await _getBackupDirectory(companyId),
      if (companyId == defaultCompanyId) ...[
        await _legacyFlatBackupDirectory(),
        await _legacyBackupDirectory(),
      ],
    }) {
      final directory = Directory(dirPath);
      if (!await directory.exists()) continue;

      for (final file in await directory.list().toList()) {
        if (file is! File) continue;
        final fileName = basename(file.path);
        if (!fileName.endsWith(_backupExtension) &&
            !fileName.endsWith(_jsonExtension)) {
          continue;
        }
        if (backups.containsKey(fileName)) continue;
        final stat = await file.stat();
        backups[fileName] = BackupInfo(
          fileName: fileName,
          filePath: file.path,
          size: stat.size,
          createdAt: stat.modified,
          type: fileName.endsWith(_backupExtension)
              ? BackupType.database
              : BackupType.json,
        );
      }
    }

    final list = backups.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  Future<void> pruneInternalAutomaticBackups(String companyId) async {
    final files = await getBackupList(companyId);
    final automatic = files.where(
        (file) => AndroidBackupSchedule.dayFromName(file.fileName) != null);
    final retained = AndroidBackupSchedule.retainedFiles(
        automatic.map((file) => file.fileName));
    for (final file in automatic) {
      if (!retained.contains(file.fileName)) await deleteBackup(file.filePath);
    }
  }

  // Delete backup file
  Future<bool> deleteBackup(String backupPath) async {
    try {
      final file = File(backupPath);
      if (await file.exists()) {
        await file.delete();
        return true;
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  // Share backup file
  Future<void> shareBackup(String backupPath) async {
    final file = File(backupPath);
    if (await file.exists()) {
      await SharePlus.instance.share(ShareParams(files: [XFile(backupPath)]));
    }
  }

  // Filesystem-safe fragment for a backup filename — strips characters
  // invalid on Windows/Android and collapses whitespace so a business name
  // like "Acme / Sons: Ltd." doesn't break path handling on any platform.
  String _sanitizeForFilename(String name) {
    final cleaned = name
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '')
        .trim()
        .replaceAll(RegExp(r'\s+'), '_');
    return cleaned.isEmpty ? 'company' : cleaned;
  }

  Future<String?> pickBackup() async {
    final result = await FilePicker.platform.pickFiles(
        type: FileType.custom, allowedExtensions: ['invoicedb', 'json']);
    return result?.files.single.path;
  }

  // Download backup file to Downloads folder
  Future<BackupResult> downloadBackup(String backupPath) async {
    try {
      final file = File(backupPath);
      if (!await file.exists()) {
        return BackupResult(success: false, message: 'Backup file not found');
      }

      final downloadsDir = await _getDownloadsDirectory();
      final fileName = basename(backupPath);
      final newPath = join(downloadsDir.path, fileName);

      await file.copy(newPath);

      return BackupResult(
        success: true,
        message: 'Backup downloaded to Downloads folder',
        filePath: newPath,
        timestamp: DateTime.now(),
      );
    } catch (e) {
      return BackupResult(
          success: false, message: 'Download failed: ${e.toString()}');
    }
  }

  Future<bool> verifyBackup(String backupPath, {String? passphrase}) async {
    try {
      await previewRestore(backupPath, passphrase: passphrase);
      return true;
    } catch (_) {
      return false;
    }
  }

  // App-managed store for a company's rolling automatic backups. Lives
  // beside the database (getApplicationSupportDirectory) — a directory the
  // app already created and can always write to — so it never fails even
  // when the user's Documents folder is missing or redirected (Windows +
  // OneDrive). Grouped under the company's id so switching companies can't
  // mix one company's backups into another's list. Users get a copy
  // elsewhere via the Download / Share actions on each backup.
  Future<String> _getBackupDirectory(String companyId) async {
    final supportDir = await getApplicationSupportDirectory();
    return (await ensureDirectory(join(supportDir.path, 'backups', companyId)))
        .path;
  }

  // Where backups landed before per-company grouping existed; kept only for
  // [getBackupList] on the default company, so upgrading users still see
  // backups they made before companies existed.
  Future<String> _legacyFlatBackupDirectory() async {
    final supportDir = await getApplicationSupportDirectory();
    return join(supportDir.path, 'backups');
  }

  // Where even older builds saved backups; kept only for [getBackupList].
  Future<String> _legacyBackupDirectory() async {
    final docsDir = await getApplicationDocumentsDirectory();
    return join(docsDir.path, 'backups');
  }

  Future<Directory> _getDownloadsDirectory() async {
    if (Platform.isAndroid) {
      final dir = Directory('/storage/emulated/0/Download');
      if (await dir.exists()) return dir;
    }

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final path = (await getDownloadsDirectory())?.path ?? '';
      if (path.isNotEmpty) return ensureDirectory(path);
    }

    final docs = await getApplicationDocumentsDirectory();
    return ensureDirectory(docs.path);
  }
}
