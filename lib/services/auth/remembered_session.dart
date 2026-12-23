import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:invoiso/database/user_service.dart';
import 'package:invoiso/models/user.dart';
import 'package:invoiso/utils/device_secrets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class RememberedSession {
  RememberedSession(this._storage);
  static final instance = RememberedSession(DeviceSecrets());

  static const _name = 'session';
  static const _armedKey = 'android_remember_session_armed';
  static const timeoutChoices = [5, 15, 30, 60, 120, 0];
  static const _timeoutKey = 'android_inactivity_minutes';
  final DeviceSecrets _storage;
  Map<String, Object?>? _session;
  Future<void> _pending = Future.value();
  DateTime? _lastWrite;

  static Future<Duration?> timeout() async {
    if (!Platform.isAndroid) return const Duration(minutes: 30);
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getInt(_timeoutKey);
    final minutes = timeoutChoices.contains(value) ? value! : 30;
    return minutes == 0 ? null : Duration(minutes: minutes);
  }

  static Future<void> setTimeout(int minutes) async {
    if (!timeoutChoices.contains(minutes)) throw ArgumentError.value(minutes);
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setInt(_timeoutKey, minutes)) {
      throw StateError('Could not save the session timeout.');
    }
  }

  static String _accountStamp(User user, String revision) => sha256
      .convert(utf8.encode(jsonEncode([
        user.id,
        user.username,
        user.userType,
        user.password,
        user.salt,
        revision,
      ])))
      .toString();

  Future<void> remember(String company, User user) async {
    if (!user.passwordChanged || !validRole(user)) return;
    final revision = await UserService.sessionRevision(user.id);
    _session = {
      'company': company,
      'user': user.id,
      'stamp': _accountStamp(user, revision)
    };
    await touch(force: true);
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(_armedKey, true)) {
      throw StateError('Could not save the remember-me setting.');
    }
  }

  static bool validRole(User user) =>
      user.userType == 'admin' || user.userType == 'user';

  Future<User?> restore(String company, Duration? timeout,
      {DateTime? clock}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_armedKey) != true) return null;
      final raw = await _storage.read(_name);
      if (raw == null) return null;
      final value = jsonDecode(raw) as Map<String, Object?>;
      final last = DateTime.parse(value['last'] as String);
      final age = (clock ?? DateTime.now()).difference(last);
      if (value['company'] != company ||
          (timeout != null && (age.isNegative || age >= timeout))) {
        await clear();
        return null;
      }
      final id = value['user'] as String;
      final user = await UserService.getUserById(id);
      if (user == null ||
          !user.passwordChanged ||
          !validRole(user) ||
          value['stamp'] !=
              _accountStamp(user, await UserService.sessionRevision(id))) {
        await clear();
        return null;
      }
      _session = value;
      await touch(force: true);
      return user;
    } catch (_) {
      // An unavailable device key or an invalid record requires password login.
      _session = null;
      return null;
    }
  }

  Future<void> touch({bool force = false}) async {
    final current = _session;
    if (current == null) return;
    final now = DateTime.now();
    final last = _lastWrite;
    if (!force &&
        last != null &&
        now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastWrite = now;
    final data =
        jsonEncode({...current, 'last': now.toUtc().toIso8601String()});
    await _enqueue(() => _storage.write(_name, data));
  }

  Future<void> clear() async {
    _session = null;
    _lastWrite = null;
    final prefs = await SharedPreferences.getInstance();
    final revoked = await prefs.setBool(_armedKey, false);
    try {
      await _enqueue(() => _storage.delete(_name));
    } catch (_) {
      if (!revoked) rethrow;
    }
  }

  Future<void> _enqueue(Future<void> Function() operation) {
    final next = _pending.then((_) => operation());
    _pending = next.catchError((Object _) {});
    return next;
  }
}
