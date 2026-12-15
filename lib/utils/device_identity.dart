import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talkmate_ai/core/diagnostics/presence_diagnostics.dart';
import 'package:uuid/uuid.dart';

class DeviceIdentity {
  static const String _deviceIdKey = 'device_id';
  static String? _cachedId;
  static Future<String>? _inFlight;

  /// Returns a persistent unique ID for this device.
  /// Single-flight memoized so concurrent callers never generate conflicting IDs.
  /// Failures are not permanently cached.
  static Future<String> getId() {
    if (_cachedId != null && _cachedId!.isNotEmpty) {
      return Future.value(_cachedId!);
    }
    _inFlight ??= _loadOrCreate().catchError((Object e) {
      _inFlight = null;
      throw e;
    });
    return _inFlight!;
  }

  static Future<String> _loadOrCreate() async {
    final corr = PresenceDiagnostics.nextCorrelationId('device_id');
    final sw = Stopwatch()..start();
    PresenceDiagnostics.log(
      event: 'device_identity_init_started',
      operation: 'device_identity_init',
      level: 'DEBUG',
      correlationId: corr,
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      var id = prefs.getString(_deviceIdKey);
      final reused = id != null && id.isNotEmpty;

      if (!reused) {
        id = const Uuid().v4();
        await prefs.setString(_deviceIdKey, id);
      }

      _cachedId = id;
      sw.stop();
      PresenceDiagnostics.log(
        event: reused ? 'device_identity_reused' : 'device_identity_generated',
        operation: 'device_identity_init',
        result: 'success',
        durationMs: sw.elapsedMilliseconds,
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(id),
      );
      return id;
    } catch (e) {
      sw.stop();
      PresenceDiagnostics.log(
        event: 'device_identity_init_failed',
        operation: 'device_identity_init',
        level: 'ERROR',
        result: 'failure',
        durationMs: sw.elapsedMilliseconds,
        errorType: PresenceDiagnostics.classifyError(e),
        correlationId: corr,
      );
      rethrow;
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _cachedId = null;
    _inFlight = null;
  }
}
