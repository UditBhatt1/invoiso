import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart';

typedef RestoreMove = ({String live, String? incoming, String previous});

/// The durable marker exists only for an explicitly confirmed restore. If
/// the process stops midway, the next startup rolls that restore back.
class RestoreJournal {
  static File _marker(String root) => File(join(root, '.invoiso-restore.json'));

  static Future<void> apply(String root, List<RestoreMove> moves,
      Future<void> Function() validate) async {
    final marker = _marker(root);
    if (await marker.exists()) {
      throw StateError(
          'An earlier restore must be resolved before another restore.');
    }
    final pending = File('${marker.path}.new');
    final entries = [
      for (final move in moves)
        {
          'live': move.live,
          'incoming': move.incoming,
          'previous': move.previous
        },
    ];
    await pending.writeAsString(jsonEncode(entries), flush: true);
    await pending.rename(marker.path);
    try {
      for (final move in moves) {
        if (await FileSystemEntity.type(move.live) !=
            FileSystemEntityType.notFound) {
          await _rename(move.live, move.previous);
        }
        if (move.incoming case final incoming?) {
          await _rename(incoming, move.live);
        }
      }
      await validate();
      await marker.delete();
    } catch (_) {
      await recover(root);
      rethrow;
    }
  }

  static Future<void> recover(String root) async {
    final marker = _marker(root);
    if (!await marker.exists()) return;
    final entries = jsonDecode(await marker.readAsString()) as List<dynamic>;
    final moves = <RestoreMove>[];
    for (final entry in entries) {
      final map = entry as Map<String, dynamic>;
      final live = map['live'] as String;
      final incoming = map['incoming'] as String?;
      final previous = map['previous'] as String;
      for (final path in [live, previous, if (incoming != null) incoming]) {
        if (!isWithin(root, normalize(path))) {
          throw const FormatException(
              'Restore journal contains an invalid path.');
        }
      }
      moves.add((live: live, incoming: incoming, previous: previous));
    }
    for (final move in moves.reversed) {
      final previousExists = await FileSystemEntity.type(move.previous) !=
          FileSystemEntityType.notFound;
      final incoming = move.incoming;
      if (incoming != null &&
          await FileSystemEntity.type(incoming) ==
              FileSystemEntityType.notFound &&
          await FileSystemEntity.type(move.live) !=
              FileSystemEntityType.notFound) {
        // Move the replacement back into staging before restoring the old file.
        // A second interruption can safely repeat this loop.
        await _rename(move.live, incoming);
      }
      if (previousExists) await _rename(move.previous, move.live);
    }
    await marker.delete();
  }

  static Future<void> _rename(String source, String destination) async {
    final type = await FileSystemEntity.type(source, followLinks: false);
    await Directory(dirname(destination)).create(recursive: true);
    if (type == FileSystemEntityType.directory) {
      await Directory(source).rename(destination);
    } else if (type == FileSystemEntityType.file) {
      await File(source).rename(destination);
    } else {
      throw StateError('An expected restore file is unavailable.');
    }
  }

  static Future<bool> pending(String root) => _marker(root).exists();
}
