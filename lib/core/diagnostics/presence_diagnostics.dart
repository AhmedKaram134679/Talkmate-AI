import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileMode, Platform, SocketException;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Structured, secret-safe, Release-mode persistent diagnostic logger for
/// cross-platform (Android + Windows) Presence & Auth observability (OP-04.21.2.1).
class PresenceDiagnostics {
  PresenceDiagnostics._();

  static const String prefix = '[PRESENCE_DIAG]';
  static const String appVersion = '1.0.0+1';
  static const int maxFileBytes = 2 * 1024 * 1024; // 2 MB per file (4 MB cap)

  static int _corrSeq = 0;
  static File? _logFile;
  static Future<File?>? _initFuture;
  static Future<void> _writeChain = Future.value();

  @visibleForTesting
  static void Function(String line)? testSink;

  @visibleForTesting
  static String? platformOverride;

  @visibleForTesting
  static String? buildModeOverride;

  @visibleForTesting
  static Future<Directory> Function()? logDirectoryProvider;

  static String get platformName {
    if (platformOverride != null) return platformOverride!;
    if (kIsWeb) return 'web';
    try {
      if (Platform.isAndroid) return 'android';
      if (Platform.isWindows) return 'windows';
      return Platform.operatingSystem;
    } catch (_) {
      return 'unknown';
    }
  }

  static String get buildMode {
    if (buildModeOverride != null) return buildModeOverride!;
    if (kReleaseMode) return 'release';
    if (kProfileMode) return 'profile';
    return 'debug';
  }

  static String get _fileName => '${platformName}_presence_$buildMode.log';

  static String? get currentLogFilePath => _logFile?.path;

  static String nextCorrelationId(String op) {
    _corrSeq++;
    return '${platformName}_${op}_$_corrSeq';
  }

  /// Non-reversible truncated reference for correlation without exposing full UUIDs/device IDs.
  static String? redactRef(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    if (raw.length <= 8) return '***';
    return '${raw.substring(0, 4)}...${raw.substring(raw.length - 4)}';
  }

  /// Classifies an exception without ever returning raw sensitive payloads.
  static String classifyError(Object error) {
    if (error is TimeoutException) return 'timeout';
    if (error is SocketException) return 'network_error';
    final msg = error.toString().toLowerCase();
    if (msg.contains('socket') ||
        msg.contains('network') ||
        msg.contains('connection') ||
        msg.contains('host lookup')) {
      return 'network_error';
    }
    if (msg.contains('timeout')) return 'timeout';
    if (msg.contains('401') ||
        msg.contains('403') ||
        msg.contains('42501') ||
        msg.contains('jwt') ||
        msg.contains('unauthenticated')) {
      return 'auth_error';
    }
    return 'unknown_error';
  }

  /// Initializes the persistent platform-specific log file without blocking UI.
  static Future<File?> ensureInitialized() {
    if (_logFile != null) return Future.value(_logFile);
    _initFuture ??= _resolveLogFile().catchError((Object e) {
      _initFuture = null;
      debugPrint('$prefix {"event":"diag_file_init_failed","error_type":"${classifyError(e)}"}');
      return null;
    });
    return _initFuture!;
  }

  static Future<File?> _resolveLogFile() async {
    if (kIsWeb) return null;
    Directory baseDir;
    if (logDirectoryProvider != null) {
      baseDir = await logDirectoryProvider!();
    } else if (Platform.isAndroid) {
      // External app-specific dir (/sdcard/Android/data/<pkg>/files/diagnostics)
      // is extractable via `adb pull` on non-debuggable Release APKs.
      baseDir = (await getExternalStorageDirectory()) ??
          await getApplicationSupportDirectory();
    } else {
      baseDir = await getApplicationSupportDirectory();
    }

    final diagDir = Directory('${baseDir.path}${Platform.pathSeparator}diagnostics');
    if (!await diagDir.exists()) {
      await diagDir.create(recursive: true);
    }
    _logFile = File('${diagDir.path}${Platform.pathSeparator}$_fileName');
    return _logFile;
  }

  static void _enqueueDiskWrite(String line) {
    if (kIsWeb) return;
    _writeChain = _writeChain.then((_) async {
      try {
        final file = await ensureInitialized();
        if (file == null) return;
        if (await file.exists()) {
          final len = await file.length();
          if (len >= maxFileBytes) {
            final rotated = File('${file.path}.1');
            if (await rotated.exists()) {
              await rotated.delete();
            }
            await file.rename(rotated.path);
          }
        }
        await file.writeAsString('$line\n', mode: FileMode.append, flush: true);
      } catch (e) {
        debugPrint('$prefix {"event":"diag_file_write_failed","error_type":"${classifyError(e)}"}');
      }
    });
  }

  /// Waits for all queued persistent log writes to flush to disk.
  @visibleForTesting
  static Future<void> flushForTesting() => _writeChain;

  @visibleForTesting
  static void resetForTesting() {
    _logFile = null;
    _initFuture = null;
    _writeChain = Future.value();
    testSink = null;
    platformOverride = null;
    buildModeOverride = null;
    logDirectoryProvider = null;
  }

  static void log({
    required String event,
    required String operation,
    String level = 'INFO',
    String? result,
    int? durationMs,
    int? attempt,
    int? delayMs,
    String? errorCode,
    String? errorType,
    String? correlationId,
    String? sessionRef,
    String? appLifecycleState,
    String? previousLifecycleState,
    String? presenceStatus,
  }) {
    final payload = <String, dynamic>{
      'timestamp_utc': DateTime.now().toUtc().toIso8601String(),
      'level': level,
      'event': event,
      'platform': platformName,
      'application_version': appVersion,
      'build_mode': buildMode,
      'operation': operation,
    };
    if (result != null) payload['result'] = result;
    if (durationMs != null) payload['duration_ms'] = durationMs;
    if (attempt != null) payload['attempt'] = attempt;
    if (delayMs != null) payload['delay_ms'] = delayMs;
    if (errorCode != null) payload['error_code'] = errorCode;
    if (errorType != null) payload['error_type'] = errorType;
    if (correlationId != null) payload['correlation_id'] = correlationId;
    if (sessionRef != null) payload['session_reference'] = sessionRef;
    if (appLifecycleState != null) {
      payload['app_lifecycle_state'] = appLifecycleState;
    }
    if (previousLifecycleState != null) {
      payload['previous_lifecycle_state'] = previousLifecycleState;
    }
    if (presenceStatus != null) payload['presence_status'] = presenceStatus;

    final line = '$prefix ${jsonEncode(payload)}';
    final sink = testSink;
    if (sink != null) {
      sink(line);
      return;
    }

    // Always persist to rotating Release-safe disk file (non-blocking).
    _enqueueDiskWrite(line);

    if (!kReleaseMode || level == 'ERROR' || level == 'WARNING') {
      debugPrint(line);
    }
  }
}
