import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:invoiso/backup/backup_manager.dart';
import 'package:invoiso/database/company_registry_service.dart';
import 'package:invoiso/database/database_helper.dart';
import 'package:invoiso/database/restore_journal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:invoiso/utils/device_secrets.dart';
import 'package:path/path.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AndroidBackupStorage {
  static const _storage = MethodChannel('invoiso/backup_storage');
  static const _picker = MethodChannel('invoiso/backup_picker');

  static Future<bool> acquire({bool schedule = false}) async =>
      !Platform.isAndroid ||
      await _storage.invokeMethod<bool>('acquire', {'schedule': schedule}) ==
          true;

  static Future<void> release({bool schedule = false}) async {
    if (Platform.isAndroid) {
      await _storage.invokeMethod<void>('release', {'schedule': schedule});
    }
  }

  static Future<String?> chooseFolder() =>
      _picker.invokeMethod<String>('chooseFolder');
  static Future<String?> export(String file) =>
      _picker.invokeMethod<String>('export', {'path': file});
  static Future<List<String>> list(String folder) async =>
      await _storage.invokeListMethod<String>('list', {'folder': folder}) ?? [];
  static Future<void> write(String folder, String path) =>
      _storage.invokeMethod<void>('write', {'folder': folder, 'path': path});
  static Future<void> deleteAutomatic(String folder, String name) => _storage
      .invokeMethod<void>('deleteAutomatic', {'folder': folder, 'name': name});

  static Future<int?> freeBytes(String folder) =>
      _storage.invokeMethod<int>('freeBytes', {'folder': folder});

  static Future<void> schedule(bool enabled, int hours,
      {bool ensure = false}) async {
    if (await _storage.invokeMethod<bool>('schedule',
            {'enabled': enabled, 'hours': hours, 'ensure': ensure}) !=
        true) {
      throw StateError('Android could not schedule backups.');
    }
  }
}

class AndroidBackupSchedule extends WidgetsBindingObserver {
  static final instance = AndroidBackupSchedule();
  static const enabled = 'automatic_backup_enabled';
  static const folder = 'automatic_backup_folder';
  static const cadence = 'automatic_backup_check_hours';
  static const lastSuccess = 'automatic_backup_success';
  static const lastAttempt = 'automatic_backup_attempt';
  static const lastResult = 'automatic_backup_result';
  static const lastSize = 'automatic_backup_size';
  static const _history = 'automatic_backup_verified_files';
  static const _lastState = 'automatic_backup_source_state';
  static const passphraseKey = 'backup-passphrase';
  static final _secrets = DeviceSecrets();
  bool _observing = false;

  static String dayKey(DateTime local) =>
      '${local.year.toString().padLeft(4, '0')}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';

  static String weekKey(DateTime date) =>
      dayKey(DateTime.utc(date.year, date.month, date.day)
          .subtract(Duration(days: date.weekday - 1)));

  static String? dayFromName(String filename) {
    final day = RegExp(r'^auto_(\d{4}-\d{2}-\d{2})_[0-9T.:-]+[.]invoicedb$')
        .firstMatch(filename)
        ?.group(1);
    final decoded = day == null ? null : DateTime.tryParse(day);
    return decoded != null && dayKey(decoded) == day ? day : null;
  }

  static Set<String> retainedFiles(Iterable<String> verified) {
    final sorted = verified.where((name) => dayFromName(name) != null).toList()
      ..sort((a, b) => b.compareTo(a));
    final days = <String>{};
    final weeks = <String>{};
    final retain = <String>{};
    for (final name in sorted) {
      final day = dayFromName(name)!;
      final date = DateTime.tryParse(day);
      if (date == null) continue;
      if (days.length < 7 && days.add(day)) retain.add(name);
      if (weeks.length < 4 && weeks.add(weekKey(date))) retain.add(name);
    }
    return retain;
  }

  void start() {
    if (!Platform.isAndroid || _observing) return;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
    _checkInForeground();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _checkInForeground();
  }

  Future<void> _checkInForeground() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (prefs.getBool(enabled) != true) return;
      try {
        // Force-stop can remove a previously registered job.
        await AndroidBackupStorage.schedule(true, prefs.getInt(cadence) ?? 12,
            ensure: true);
      } catch (_) {
        // An overdue foreground backup can still run.
      }
      await runDue();
    } catch (_) {
      // Optional backup checks never block startup or foreground billing.
    }
  }

  // Only an administrator can enable this via the Backup and Restore screen.
  static Future<bool> runDue({bool headless = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getBool(enabled) != true ||
        !await AndroidBackupStorage.acquire(schedule: true)) {
      return false;
    }
    var openedHeadless = false;
    try {
      final now = DateTime.now();
      final day = dayKey(now);
      final destination = prefs.getString(folder);
      final previous =
          DateTime.tryParse(prefs.getString(lastSuccess) ?? '')?.toLocal();
      if (previous != null && dayKey(previous) == day && destination != null) {
        final files = await AndroidBackupStorage.list(destination);
        if (files.any((file) => dayFromName(file) == day)) return true;
      }
      final attempt = DateTime.tryParse(prefs.getString(lastAttempt) ?? '');
      if (attempt != null &&
          now.difference(attempt).inMinutes >= 0 &&
          now.difference(attempt).inMinutes < 60) {
        return false;
      }
      await prefs.setString(lastAttempt, now.toUtc().toIso8601String());
      if (destination == null) {
        throw StateError('Choose an external backup folder.');
      }

      final passphrase = await _secrets.read(passphraseKey);
      if (passphrase == null || passphrase.isEmpty) {
        throw StateError(
            'Configure a recovery passphrase before making automatic backups.');
      }
      final external = (await AndroidBackupStorage.list(destination)).toSet();
      final known = (prefs.getStringList(_history) ?? const <String>[])
          .where(external.contains)
          .toSet();
      if (headless) {
        // Headless work never initializes, migrates or recovers business data.
        final support = await getApplicationSupportDirectory();
        if (await RestoreJournal.pending(support.path)) {
          throw StateError(
              'Open Invoiso to finish recovery before backing up.');
        }
        final path = await CompanyRegistryService.getActiveCompanyDbFileName();
        DatabaseHelper().setActiveFileNameBeforeFirstOpen(path,
            allowCreate: false, allowMigration: false);
        openedHeadless = true;
      }
      final companyId = await CompanyRegistryService.getActiveCompanyId();
      if (companyId == null) {
        throw StateError('Open an existing company before backing up.');
      }
      final database = await DatabaseHelper().database;
      final companies = await CompanyRegistryService.listCompanies();
      final company =
          companies.firstWhere((profile) => profile.id == companyId);
      final sourceState = StringBuffer();
      for (final profile in companies) {
        sourceState.write('${profile.id}:${profile.name}:');
        for (final suffix in ['', '-wal']) {
          final stat = await File(
                  join(dirname(database.path), '${profile.dbFileName}$suffix'))
              .stat();
          sourceState
              .write('${stat.modified.microsecondsSinceEpoch}/${stat.size};');
        }
      }
      if (known.any((name) => dayFromName(name) == day)) return true;
      // Metadata is an optimization only. Always take a fresh weekly point.
      if (previous != null &&
          known.isNotEmpty &&
          weekKey(now) == weekKey(previous) &&
          sourceState.toString() == prefs.getString(_lastState)) {
        await prefs.setString(lastResult,
            'No database changes detected. Existing backup retained.');
        return true;
      }
      final result = await BackupManager().createBackup(
        companyId: companyId,
        companyName: company.name,
        allCompanies: true,
        passphrase: passphrase,
        automaticDay: day,
      );
      if (!result.success || result.filePath == null) {
        throw StateError(result.message);
      }
      final path = result.filePath!;
      await AndroidBackupStorage.write(destination, path);
      final filename = basename(path);
      known.add(filename);
      // Record the verified new point before deleting any obsolete ones.
      final recorded = await prefs.setStringList(_history, known.toList());
      if (!recorded) {
        throw StateError(
            'The file was saved but backup history could not be updated.');
      }
      await prefs.setString(lastSuccess, now.toUtc().toIso8601String());
      await prefs.setInt(lastSize, await File(path).length());
      await prefs.setString(_lastState, sourceState.toString());
      await prefs.setString(lastResult, 'Encrypted backup saved and verified.');
      final obsolete = known.difference(retainedFiles(known));
      for (final file in obsolete) {
        try {
          await AndroidBackupStorage.deleteAutomatic(destination, file);
          known.remove(file);
        } catch (_) {
          // Keep the old checkpoint on any storage failure.
        }
      }
      await prefs.setStringList(_history, known.toList());
      await BackupManager().pruneInternalAutomaticBackups(companyId);
      return true;
    } catch (error) {
      final message = error is StateError
          ? error.message
          : error is PlatformException
              ? error.message
              : null;
      await prefs.setString(lastResult,
          'Backup failed. ${message ?? 'Check backup settings and storage.'}');
      return false;
    } finally {
      if (openedHeadless) {
        try {
          await DatabaseHelper().close();
        } catch (_) {}
      }
      await AndroidBackupStorage.release(schedule: true);
    }
  }
}
