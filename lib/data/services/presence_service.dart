import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/utils/device_identity.dart';

/// PresenceService: Keeps user's presence up-to-date in Supabase
/// - Sets status=online when app is resumed and user is logged in
/// - Sets status=offline and updates lastSeen when app goes to background/paused/detached
/// - Reacts to auth state changes
class PresenceService with WidgetsBindingObserver {
  PresenceService._();
  static final PresenceService instance = PresenceService._();

  IUserRepository get _repo => Get.find<IUserRepository>();
  StreamSubscription<bool>? _authSub;
  bool _initialized = false;
  int _transitionSeq = 0;

  void init() {
    if (_initialized) return;
    _initialized = true;
    WidgetsBinding.instance.addObserver(this);

    // Attach to auth changes
    try {
      final auth = Get.find<AuthController>();
      _authSub?.cancel();
      _authSub = auth.isLoggedInRx.listen((loggedIn) async {
        if (!_initialized) return;
        if (loggedIn) {
          await _setOnline();
        } else {
          await _setOffline();
        }
      });

      // Set initial status if already logged in
      if (auth.isLoggedIn) {
        _setOnline();
      }
    } catch (_) {}
  }

  Future<void> _setOnline() async {
    final seq = ++_transitionSeq;
    try {
      final auth = Get.find<AuthController>();
      final uid = auth.userId;
      if (uid.isEmpty || !_initialized) return;

      // Re-assert online status in database for immediate availability
      await _repo.updateStatus(uid, UserStatus.online);
      if (seq < _transitionSeq || !_initialized) return;

      // Per-device presence
      final deviceId = await DeviceIdentity.getId();
      if (seq < _transitionSeq || !_initialized) return;
      await _repo.updateDevicePresence(uid, deviceId,
          isOnline: true, appState: 'resumed');
    } catch (_) {}
  }

  Future<void> _setOffline() async {
    final seq = ++_transitionSeq;
    try {
      final auth = Get.find<AuthController>();
      final uid = auth.userId;
      if (uid.isEmpty || !_initialized) return;

      final deviceId = await DeviceIdentity.getId();
      if (seq < _transitionSeq || !_initialized) return;
      await _repo.updateDevicePresence(uid, deviceId,
          isOnline: false, appState: 'paused');
    } catch (_) {}
  }

  @override
  Future<void> didChangeAppLifecycleState(AppLifecycleState state) async {
    if (!_initialized) return;
    final deviceId = await DeviceIdentity.getId();
    final auth = Get.find<AuthController>();
    final uid = auth.userId;
    if (uid.isEmpty || !_initialized) return;

    final seq = ++_transitionSeq;
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(_setOnline());
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        if (seq < _transitionSeq || !_initialized) return;
        await _repo.updateDevicePresence(uid, deviceId,
            isOnline: false, appState: state.name);
        break;
      case AppLifecycleState.inactive:
        break;
    }
  }

  void dispose() {
    _initialized = false;
    _transitionSeq++;
    WidgetsBinding.instance.removeObserver(this);
    _authSub?.cancel();
    _authSub = null;
  }
}
