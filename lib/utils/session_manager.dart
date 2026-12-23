import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:invoiso/services/analytics/cloudflare_analytics_service.dart';
import 'package:invoiso/services/auth/remembered_session.dart';

class SessionManager {
  static Timer? _timer;
  static VoidCallback? _onTimeout;
  static Duration? _duration = const Duration(minutes: 30);
  static DateTime? _lastActivity;
  static bool _hooksAdded = false;
  static final _lifecycle = _SessionLifecycle();

  static void initialize(VoidCallback onTimeout) {
    _onTimeout = onTimeout;
    _lastActivity = DateTime.now();
    _duration = const Duration(minutes: 30);
    unawaited(CloudflareAnalyticsService.sendHeartbeat());
    if (!_hooksAdded) {
      GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
      HardwareKeyboard.instance.addHandler(_onKey);
      WidgetsBinding.instance.addObserver(_lifecycle);
      _hooksAdded = true;
    }
    _checkTimeout();
    unawaited(reloadTimeout());
  }

  static Future<void> reloadTimeout() async {
    final owner = _onTimeout;
    if (owner == null) return;
    try {
      final value = await RememberedSession.timeout();
      if (_onTimeout != owner) return;
      _duration = value;
      _checkTimeout();
    } catch (_) {
      // Keep the active default if the preference is inaccessible.
    }
  }

  static void onUserActivity() {
    if (_onTimeout == null) return;
    if (_checkTimeout()) return;
    _lastActivity = DateTime.now();
    _checkTimeout();
    if (Platform.isAndroid) _persistActivity();
  }

  static void _persistActivity({bool force = false}) {
    unawaited(RememberedSession.instance
        .touch(force: force)
        .catchError((Object _) {}));
  }

  static bool _checkTimeout() {
    _timer?.cancel();
    final timeout = _duration;
    final activity = _lastActivity;
    final callback = _onTimeout;
    if (timeout == null || activity == null || callback == null) return false;
    final elapsed = DateTime.now().difference(activity);
    if (elapsed.isNegative || elapsed >= timeout) {
      dispose();
      callback();
      return true;
    }
    _timer = Timer(timeout - elapsed, _checkTimeout);
    return false;
  }

  static void dispose() {
    _timer?.cancel();
    _timer = null;
    _onTimeout = null;
    _lastActivity = null;
    if (_hooksAdded) {
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
      HardwareKeyboard.instance.removeHandler(_onKey);
      WidgetsBinding.instance.removeObserver(_lifecycle);
      _hooksAdded = false;
    }
  }

  static void _onPointer(PointerEvent event) {
    if (event is PointerDownEvent) onUserActivity();
  }

  static bool _onKey(KeyEvent event) {
    onUserActivity();
    return false;
  }
}

class _SessionLifecycle extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      SessionManager._checkTimeout();
    }
  }
}

typedef VoidCallback = void Function();
