import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:invoiso/database/company_info_service.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/sqlite_snapshot.dart';
import 'package:invoiso/database/restore_journal.dart';
import 'package:invoiso/database/invoice_attachment_service.dart';
import 'package:invoiso/common/setting_key.dart';
import 'package:invoiso/models/company_profile.dart';
import 'package:invoiso/utils/machine_id.dart';
import 'package:invoiso/services/auth/remembered_session.dart';

class CompanySelectionRequired implements Exception {
  const CompanySelectionRequired();
}

const defaultCompanyId = 'default';
const _defaultDbFileName = 'invoice_manager.db';
const _registryPrefsKey = 'company_registry';
const _activeCompanyIdPrefsKey = 'active_company_id';
const _installationIdPrefsKey = 'installation_id';

/// Login screen's remembered username for one company — removed with it.
String loginUsernamePrefsKey(String companyId) => 'login_username_$companyId';

/// Device-level registry of companies (each backed by its own SQLite file —
/// see `DatabaseHelper`), plus the device-level data that must NOT live
/// inside any single company's database: which company is currently active,
/// and this installation's anonymous id. Stored in `shared_preferences`,
/// entirely separate from any company's own `settings` table.
class CompanyRegistryService {
  static Future<void>? _ensuring;

  static Future<void> ensureDefaultCompanyRegistered() =>
      _ensuring ??= _ensureRegistry().whenComplete(() => _ensuring = null);

  static Future<String> _dbDirPath() async {
    final dir = await getApplicationSupportDirectory();
    return dir.path;
  }

  static List<CompanyProfile> _decodeRegistry(Object? raw) {
    if (raw is! List) throw const FormatException('Invalid company registry.');
    final companies = raw
        .map((e) => CompanyProfile.fromJson(e as Map<String, dynamic>))
        .toList();
    final files = <String>{};
    final ids = <String>{};
    for (final company in companies) {
      if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(company.id) ||
          !RegExp(r'^[A-Za-z0-9_-]+[.]db$').hasMatch(company.dbFileName) ||
          !ids.add(company.id) ||
          !files.add(company.dbFileName)) {
        throw const FormatException(
            'Invalid or ambiguous company identifiers.');
      }
    }
    return companies;
  }

  static Future<File> _registryCopy() async =>
      File(join(await _dbDirPath(), 'company_registry.recovery.json'));

  static Future<List<CompanyProfile>> _readRegistry(
      SharedPreferences prefs) async {
    final raw = prefs.getString(_registryPrefsKey);
    if (raw == null || raw.isEmpty) return [];
    return _decodeRegistry(jsonDecode(raw));
  }

  static Future<void> _persistRegistry(SharedPreferences prefs,
      List<CompanyProfile> companies, String? active) async {
    final entries = companies.map((c) => c.toJson()).toList();
    final registry = jsonEncode(entries);
    final metadata = jsonEncode({'companies': entries, 'active': active});
    final file = await _registryCopy();
    final unchanged = await file.exists() &&
        utf8.decode(await file.readAsBytes(), allowMalformed: true) == metadata;
    final oldRegistry = prefs.get(_registryPrefsKey);
    final oldActive = prefs.get(_activeCompanyIdPrefsKey);
    if (unchanged && oldRegistry == registry && oldActive == active) return;

    final temporary =
        unchanged ? null : File('${file.path}.${const Uuid().v4()}.new');
    Future<bool> set(String key, String? value) =>
        value == null ? prefs.remove(key) : prefs.setString(key, value);

    try {
      await temporary?.writeAsString(metadata, flush: true);
      if (oldRegistry != registry && !await set(_registryPrefsKey, registry)) {
        throw StateError('Could not save the company registry.');
      }
      if (oldActive != active && !await set(_activeCompanyIdPrefsKey, active)) {
        throw StateError('Could not save the active company.');
      }
      // Commit the startup recovery copy last. A process interrupted earlier
      // still has the previous recovery copy to reconcile the preferences.
      await temporary?.rename(file.path);
    } catch (_) {
      await set(_registryPrefsKey, oldRegistry is String ? oldRegistry : null);
      await set(
          _activeCompanyIdPrefsKey, oldActive is String ? oldActive : null);
      rethrow;
    } finally {
      if (temporary != null && await temporary.exists()) {
        await temporary.delete();
      }
    }
  }

  static Future<String> get recoveryMetadataPath async =>
      (await _registryCopy()).path;

  static Future<void> _writeRegistry(
          SharedPreferences prefs, List<CompanyProfile> companies) =>
      _persistRegistry(
          prefs, companies, prefs.getString(_activeCompanyIdPrefsKey));

  /// Locate the selected company before any settings or authentication read.
  static Future<void> _ensureRegistry() async {
    await RestoreJournal.recover(await _dbDirPath());
    final prefs = await SharedPreferences.getInstance();
    List<CompanyProfile> companies = [];
    String? active;
    final hadMetadata = prefs.containsKey(_registryPrefsKey) ||
        prefs.containsKey(_activeCompanyIdPrefsKey);
    try {
      active = prefs.getString(_activeCompanyIdPrefsKey);
      companies = await _readRegistry(prefs);
    } catch (_) {
      // Reconcile using the app-private recovery copy or explicit selection.
    }
    final copy = await _registryCopy();
    final hadCopy = await copy.exists();
    if (hadCopy) {
      try {
        final saved =
            jsonDecode(await copy.readAsString()) as Map<String, dynamic>;
        final recovered = _decodeRegistry(saved['companies']);
        final selected = saved['active'] as String?;
        if (recovered.any((company) => company.id == selected)) {
          companies = recovered;
          active = selected;
        }
      } catch (_) {
        // An unreadable mirror never authorizes a new blank database.
      }
    }
    if (companies.any((company) => company.id == active)) {
      await _persistRegistry(prefs, companies, active);
      return;
    }

    final files = await _recoveryFiles();
    final dir = Directory(await _dbDirPath());
    final hasSidecars = await dir.exists() &&
        await dir.list(followLinks: false).any((file) =>
            RegExp(r'[.]db-(wal|journal|shm)$').hasMatch(basename(file.path)));
    if (companies.isEmpty &&
        ((!hadMetadata && !hadCopy && files.isEmpty && !hasSidecars) ||
            (!hadMetadata &&
                !hadCopy &&
                files.length == 1 &&
                files.single == _defaultDbFileName))) {
      final target = join(await _dbDirPath(), _defaultDbFileName);
      if (!await File(target).exists()) {
        final newDb = await DatabaseHelper().openValidatedFile(target);
        await newDb.close();
      }
      final profile = CompanyProfile(
        id: defaultCompanyId,
        name: await _readDefaultCompanyName() ?? 'My Company',
        dbFileName: _defaultDbFileName,
        createdAt: DateTime.now(),
      );
      await _persistRegistry(prefs, [profile], defaultCompanyId);
      return;
    }
    throw const CompanySelectionRequired();
  }

  static Future<List<String>> _recoveryFiles() async {
    final dir = Directory(await _dbDirPath());
    if (!await dir.exists()) return [];
    return [
      await for (final entity in dir.list(followLinks: false))
        if (entity is File &&
            RegExp(r'^[A-Za-z0-9_-]+[.]db$').hasMatch(basename(entity.path)))
          basename(entity.path),
    ]..sort();
  }

  static Future<List<CompanyProfile>> recoveryCandidates() async {
    final prefs = await SharedPreferences.getInstance();
    var known = <CompanyProfile>[];
    try {
      known = await _readRegistry(prefs);
    } catch (_) {}
    final dir = await _dbDirPath();
    final candidates = <CompanyProfile>[];
    for (final name in await _recoveryFiles()) {
      final path = join(dir, name);
      try {
        await SqliteSnapshot.validate(path,
            maxVersion: DatabaseHelper().dbVersion);
        final registered = known.where((c) => c.dbFileName == name).firstOrNull;
        if (registered != null) {
          candidates.add(registered);
          continue;
        }
        final id = name == _defaultDbFileName
            ? defaultCompanyId
            : RegExp(r'^invoice_manager_([a-f0-9-]{36})[.]db$')
                .firstMatch(name)
                ?.group(1);
        if (id == null) continue;
        final db =
            await openDatabase(path, readOnly: true, singleInstance: false);
        try {
          final rows =
              await db.query('company_info', columns: ['name'], limit: 1);
          candidates.add(CompanyProfile(
              id: id,
              dbFileName: name,
              name: rows.firstOrNull?['name']?.toString() ?? name,
              createdAt: await File(path).lastModified()));
        } finally {
          await db.close();
        }
      } catch (_) {
        // Preserve rejected files for manual recovery.
      }
    }
    return candidates;
  }

  static Future<void> selectRecoveryCompany(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final candidates = await recoveryCandidates();
    if (!candidates.any((entry) => entry.id == id)) {
      throw StateError('That company database is unavailable.');
    }
    var known = <CompanyProfile>[];
    try {
      known = await _readRegistry(prefs);
    } catch (_) {}
    if (Platform.isAndroid) await RememberedSession.instance.clear();
    await _persistRegistry(
        prefs,
        [
          ...known,
          for (final candidate in candidates)
            if (!known.any((entry) => entry.id == candidate.id)) candidate,
        ],
        id);
  }

  /// Reads `company_info.name` from the default company's file via a
  /// throwaway read-only connection — never touches the `DatabaseHelper`
  /// singleton. Returns null if the file doesn't exist yet (true first-run)
  /// or anything about it can't be read.
  static Future<String?> _readDefaultCompanyName() =>
      _readFromDefaultDbIfExists((db) async {
        final rows = await db.query('company_info', limit: 1);
        if (rows.isEmpty) return null;
        final name = rows.first['name'] as String?;
        return (name == null || name.isEmpty) ? null : name;
      });

  static Future<T?> _readFromDefaultDbIfExists<T>(
      Future<T?> Function(Database db) reader) async {
    final path = join(await _dbDirPath(), _defaultDbFileName);
    if (!await File(path).exists()) return null;
    // singleInstance: false — otherwise sqflite hands back DatabaseHelper's
    // already-open connection for this path, and the close() below kills it.
    final db = await openDatabase(path, readOnly: true, singleInstance: false);
    try {
      return await reader(db);
    } catch (_) {
      return null;
    } finally {
      await db.close();
    }
  }

  static Future<List<CompanyProfile>> listCompanies() async {
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    final activeId = prefs.getString(_activeCompanyIdPrefsKey);
    if (activeId == null) return companies;

    // The active company's label can drift from what it was called at
    // creation time (onboarding writes the real business name into that
    // company's own `company_info`, not into this registry) — resolve it
    // live so it never looks stale. Non-active companies keep their stored
    // label; their database isn't open, so there's nothing fresher to read.
    final activeInfo = await CompanyInfoService.getCompanyInfo();
    final activeName = activeInfo?.name;
    // The untouched seed placeholder is never fresher than a real label.
    if (activeName == null ||
        activeName.isEmpty ||
        activeName == seedCompanyName) {
      return companies;
    }

    return [
      for (final c in companies)
        c.id == activeId ? c.copyWith(name: activeName) : c,
    ];
  }

  static Future<String?> getActiveCompanyId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_activeCompanyIdPrefsKey);
  }

  /// Active company's display name, live-resolved the same way
  /// [listCompanies] resolves it for the active entry.
  static Future<String> getActiveCompanyName() async {
    final companies = await listCompanies();
    final activeId = await getActiveCompanyId();
    return companies.where((c) => c.id == activeId).firstOrNull?.name ??
        'My Company';
  }

  static Future<void> setActiveCompanyId(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    if (!companies.any((company) => company.id == id)) {
      throw ArgumentError('Unknown company id.');
    }
    await _persistRegistry(prefs, companies, id);
  }

  /// Registers a new company and its own database file. Does not switch to
  /// it — call `switchToCompany` afterwards.
  static Future<CompanyProfile> createCompany(String name) async {
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    final id = const Uuid().v4();
    final profile = CompanyProfile(
      id: id,
      name: name,
      dbFileName: 'invoice_manager_$id.db',
      createdAt: DateTime.now(),
    );
    final path = join(await _dbDirPath(), profile.dbFileName);
    final db = await DatabaseHelper().openValidatedFile(path);
    try {
      await db.update('company_info', {'name': name},
          where: 'name = ?', whereArgs: [seedCompanyName]);
    } finally {
      await db.close();
    }
    await _writeRegistry(prefs, [...companies, profile]);
    return profile;
  }

  /// Ignores an empty name or the seed placeholder — onboarding and Company
  /// Info sync whatever `company_info.name` holds, and on a fresh company DB
  /// that's still the placeholder, which must not replace a real label.
  static Future<void> renameCompany(String id, String name) async {
    if (name.trim().isEmpty || name == seedCompanyName) return;
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    await _writeRegistry(prefs, [
      for (final c in companies) c.id == id ? c.copyWith(name: name) : c,
    ]);
  }

  /// Refuses to delete the active company or the last remaining one —
  /// callers are expected to check `canDelete` first and disable the action,
  /// this is the hard guarantee.
  static Future<void> deleteCompany(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    final activeId = prefs.getString(_activeCompanyIdPrefsKey);
    if (id == activeId) {
      throw StateError('Cannot delete the active company.');
    }
    if (companies.length <= 1) {
      throw StateError('Cannot delete the only remaining company.');
    }
    final target = companies.where((c) => c.id == id).firstOrNull;
    if (target == null) return;

    await _writeRegistry(prefs, [
      for (final c in companies)
        if (c.id != id) c,
    ]);
    await prefs.remove(loginUsernamePrefsKey(id));

    final dbDir = await _dbDirPath();
    final path = join(dbDir, target.dbFileName);
    final file = File(path);
    if (await file.exists()) await file.delete();
    final attachments = Directory(
        InvoiceAttachmentService.companyDirFor(dbDir, target.dbFileName));
    if (await attachments.exists()) await attachments.delete(recursive: true);
  }

  /// Points `DatabaseHelper` at the given company's file and marks it
  /// active. Safe to call whether or not a connection is already open.
  static Future<void> switchToCompany(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    final profile = companies.where((c) => c.id == id).firstOrNull;
    if (profile == null) {
      throw ArgumentError('Unknown company id: $id');
    }
    final previous = companies
        .where((c) => c.id == prefs.getString(_activeCompanyIdPrefsKey))
        .firstOrNull;
    if (Platform.isAndroid && previous?.id != id) {
      await RememberedSession.instance.clear();
    }
    await DatabaseHelper().switchToFile(profile.dbFileName, allowCreate: false);
    try {
      await _persistRegistry(prefs, companies, id);
    } catch (_) {
      if (previous != null) {
        await DatabaseHelper()
            .switchToFile(previous.dbFileName, allowCreate: false);
      }
      rethrow;
    }
  }

  static Future<String> getActiveCompanyDbFileName() async {
    final prefs = await SharedPreferences.getInstance();
    final companies = await _readRegistry(prefs);
    final activeId = prefs.getString(_activeCompanyIdPrefsKey);
    final profile = companies.where((c) => c.id == activeId).firstOrNull;
    if (profile == null) throw const CompanySelectionRequired();
    return profile.dbFileName;
  }

  /// Unique identifier for this installation — device-level, so it stays
  /// stable across company switches. Used for anonymous analytics and the
  /// offline forgot-password reset-code scheme, both of which need one
  /// consistent id regardless of which company is currently active.
  static Future<String> getOrCreateInstallationId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_installationIdPrefsKey);
    if (existing != null && existing.isNotEmpty) return existing;

    // Pre-multi-company installs already generated one, stored inside the
    // default company's own settings table — migrate it forward so nobody's
    // reset-code identity or analytics id changes underneath them.
    final legacy = await _readFromDefaultDbIfExists((db) async {
      final rows = await db.query('settings',
          where: 'key = ?', whereArgs: [SettingKey.installationId.key]);
      if (rows.isEmpty) return null;
      return rows.first['value'] as String?;
    });

    // New installs: derive from the machine (same ID after a reinstall on this
    // device); random only when no machine ID is available.
    final id = (legacy != null && legacy.isNotEmpty)
        ? legacy
        : (await machineIdHash() ?? const Uuid().v4());
    await prefs.setString(_installationIdPrefsKey, id);
    return id;
  }
}
