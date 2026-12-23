import 'dart:io';

import 'package:sqflite/sqflite.dart';

/// Creates and checks standalone SQLite recovery files.
class SqliteSnapshot {
  static Future<int> validate(String path,
      {required int maxVersion, bool quick = false}) async {
    final file = File(path);
    if (!await file.exists() || await file.length() < 100) {
      throw const FormatException('The SQLite file is missing or incomplete.');
    }
    final db = await openDatabase(path, readOnly: true, singleInstance: false);
    try {
      final version = await db.getVersion();
      if (version > maxVersion) {
        throw FormatException(
            'Database v$version requires a newer version of Invoiso.');
      }
      if (version <= 0) {
        throw const FormatException('Database schema version is missing.');
      }
      await validateConnection(db, quick: quick);
      return version;
    } finally {
      await db.close();
    }
  }

  static Future<void> validateConnection(DatabaseExecutor db,
      {bool quick = false}) async {
    final result = await db
        .rawQuery(quick ? 'PRAGMA quick_check' : 'PRAGMA integrity_check');
    if (result.length != 1 || result.single.values.single != 'ok') {
      throw const FormatException('SQLite integrity check failed.');
    }
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    final names = tables.map((row) => row['name']).toSet();
    if (!names.containsAll({'users', 'invoices', 'products', 'settings'})) {
      throw const FormatException('Required Invoiso tables are missing.');
    }
  }

  static Future<int> create(Database db, String destination,
      {required int maxVersion}) async {
    final file = File(destination);
    if (await file.exists()) {
      throw StateError('Choose a new file for the SQLite snapshot.');
    }
    try {
      final sqlite = (await db.rawQuery('SELECT sqlite_version()'))
          .single
          .values
          .single
          .toString()
          .split('.')
          .map(int.parse)
          .toList();
      if (sqlite[0] > 3 || sqlite[1] >= 27) {
        // SQLite performs this copy under its own consistent read transaction,
        // including any committed pages still in the source WAL.
        await db.execute('VACUUM INTO ?', [destination]);
      } else {
        // Older Android SQLite: prevent other writers during the copy and only
        // copy a rollback-journal database with no pending sidecars.
        await db.transaction((txn) async {
          final mode =
              (await txn.rawQuery('PRAGMA journal_mode')).single.values.single;
          if (mode != 'delete' ||
              await File('${db.path}-wal').exists() ||
              await File('${db.path}-journal').exists()) {
            throw UnsupportedError(
                'This SQLite version cannot snapshot the current journal mode.');
          }
          await File(db.path).copy(destination);
        }, exclusive: true);
      }
      final output = await file.open(mode: FileMode.append);
      try {
        await output.flush();
      } finally {
        await output.close();
      }
      return await validate(destination, maxVersion: maxVersion);
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }
}
