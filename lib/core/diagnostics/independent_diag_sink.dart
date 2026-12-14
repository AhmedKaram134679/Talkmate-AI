import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// J-B-R27 Independent Runtime Diagnostic Sink (Dart Layer).
///
/// Persists structured, versioned JSONL (`schema_version = "j-b-r27.v1"`)
/// diagnostic events directly to an app-accessible file path without relying
/// on Android Logcat or Windows GUI stderr.
///
/// Design guarantees:
/// - Non-blocking `emit(...)`: enqueues synchronously and drains asynchronously.
/// - Bounded queue: drops newest events when full and increments `rejectedCount`.
/// - Append-only I/O with explicit `flush()` and size-bounded rotation (10 MB).
/// - Fail-closed: never throws into call, signaling, or UI paths.
class IndependentDiagSink {
  IndependentDiagSink({
    this.maxQueueCapacity = 4096,
    this.maxFileSizeBytes = 10 * 1024 * 1024,
    File? targetFileOverride,
  }) : _targetFile = targetFileOverride {
    _stopwatch.start();
    if (targetFileOverride != null) {
      _isInitialized = true;
    }
  }

  static const String schemaVersion = 'j-b-r27.v1';
  static const String dirName = 'talkmate_diagnostics';
  static const String fileName = 'dart_events.jsonl';

  static final IndependentDiagSink instance = IndependentDiagSink();

  final int maxQueueCapacity;
  final int maxFileSizeBytes;

  final Stopwatch _stopwatch = Stopwatch();
  final Queue<String> _queue = Queue<String>();

  File? _targetFile;
  bool _isInitialized = false;
  bool _initFailed = false;
  bool _isDraining = false;
  bool _isShuttingDown = false;
  int _nextEventId = 1;
  int _currentByteCount = 0;

  // Sink-health counters
  int _submittedCount = 0;
  int _persistedCount = 0;
  int _rejectedCount = 0;
  int _rejectedAfterShutdownCount = 0;
  int _writeFailureCount = 0;

  int get submittedCount => _submittedCount;
  int get persistedCount => _persistedCount;
  int get rejectedCount => _rejectedCount;
  int get rejectedAfterShutdownCount => _rejectedAfterShutdownCount;
  int get writeFailureCount => _writeFailureCount;
  int get pendingQueueLength => _queue.length;
  bool get isHealthy => !_initFailed && _writeFailureCount == 0;
  bool get isQueueComplete =>
      _rejectedCount == 0 && _writeFailureCount == 0 && _queue.isEmpty;
  String? get resolvedPath => _targetFile?.path;

  Map<String, Object?> healthSnapshot() => <String, Object?>{
        'schema_version': schemaVersion,
        'submitted': _submittedCount,
        'persisted': _persistedCount,
        'rejected': _rejectedCount,
        'rejected_after_shutdown': _rejectedAfterShutdownCount,
        'write_failures': _writeFailureCount,
        'pending_queue': _queue.length,
        'initialized': _isInitialized,
        'init_failed': _initFailed,
        'shutting_down': _isShuttingDown,
        'healthy': isHealthy,
        'writer_healthy': isHealthy,
        'queue_complete': isQueueComplete,
        'resolved_path': _targetFile?.path,
      };

  static String currentPlatformName() {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  /// Emits a structured diagnostic event following the `j-b-r27.v1` JSONL schema.
  ///
  /// Returns `true` if accepted into the bounded queue, `false` if rejected.
  bool emit({
    required String eventName,
    String? callId,
    String? correlationId,
    String? trackId,
    String? rendererId,
    int? textureId,
    String? direction,
    String? mediaKind,
    Map<String, Object?>? payload,
  }) {
    _submittedCount++;
    if (_isShuttingDown) {
      _rejectedCount++;
      _rejectedAfterShutdownCount++;
      return false;
    }
    if (_initFailed) {
      _rejectedCount++;
      return false;
    }
    if (_queue.length >= maxQueueCapacity) {
      _rejectedCount++;
      return false;
    }

    try {
      final record = <String, Object?>{
        'schema_version': schemaVersion,
        'event_id': _nextEventId++,
        'event_name': eventName,
        'timestamp_utc': DateTime.now().toUtc().toIso8601String(),
        'monotonic_ns': _stopwatch.elapsedMicroseconds * 1000,
        'platform': currentPlatformName(),
        'process_id': pid,
        'call_id': callId,
        'correlation_id': correlationId,
        'track_id': trackId,
        'renderer_id': rendererId,
        'texture_id': textureId,
        'direction': direction,
        'media_kind': mediaKind,
        'event_payload': payload ?? const <String, Object?>{},
      };

      _queue.add('${jsonEncode(record)}\n');
      _scheduleDrain();
      return true;
    } catch (_) {
      _rejectedCount++;
      return false;
    }
  }

  /// Parses a legacy `[CALL_DIAG] ...` line from `CallDiagLogger.log()` and
  /// mirrors it into the structured JSONL sink without altering existing logs.
  void emitFromLegacyLine(String rawLine) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) return;

    String eventName = 'DART_CALL_DIAG';
    String? callId;
    String? correlationId;
    String? trackId;
    int? textureId;

    final tagMatch = RegExp(r'\[CALL_DIAG\]\s+([A-Za-z0-9_]+)').firstMatch(trimmed);
    if (tagMatch != null) {
      eventName = tagMatch.group(1)!;
    }

    callId = _extractField(trimmed, 'call_id') ?? _extractField(trimmed, 'callId');
    correlationId = _extractField(trimmed, 'correlation_id') ??
        _extractField(trimmed, 'correlationId');
    trackId = _extractField(trimmed, 'track_id') ?? _extractField(trimmed, 'trackId');
    final texStr =
        _extractField(trimmed, 'texture_id') ?? _extractField(trimmed, 'textureId');
    if (texStr != null) {
      textureId = int.tryParse(texStr);
    }

    emit(
      eventName: eventName,
      callId: callId,
      correlationId: correlationId,
      trackId: trackId,
      textureId: textureId,
      direction: 'system',
      mediaKind: 'system',
      payload: <String, Object?>{'raw_message': trimmed},
    );
  }

  static String? _extractField(String text, String key) {
    final match = RegExp('$key=([^,\\s\\]\\)]+)').firstMatch(text);
    if (match == null) return null;
    final val = match.group(1);
    if (val == null || val == 'null' || val.isEmpty) return null;
    return val;
  }

  void _scheduleDrain() {
    if (_isDraining) return;
    _isDraining = true;
    scheduleMicrotask(_drain);
  }

  Future<void> _drain() async {
    try {
      if (!_isInitialized) {
        await _initStorage();
        if (_initFailed || _targetFile == null) {
          _rejectedCount += _queue.length;
          _queue.clear();
          return;
        }
      }

      final file = _targetFile;
      if (file == null) {
        _rejectedCount += _queue.length;
        _queue.clear();
        return;
      }

      while (_queue.isNotEmpty) {
        final buffer = StringBuffer();
        int chunkCount = 0;
        while (_queue.isNotEmpty && chunkCount < 200) {
          buffer.write(_queue.removeFirst());
          chunkCount++;
        }

        final content = buffer.toString();
        final bytes = utf8.encode(content).length;

        if (_currentByteCount + bytes > maxFileSizeBytes) {
          await _rotateFile(file);
        }

        try {
          await file.writeAsString(content, mode: FileMode.append, flush: true);
          _currentByteCount += bytes;
          _persistedCount += chunkCount;
        } catch (_) {
          _writeFailureCount += chunkCount;
        }
      }
    } catch (_) {
      _writeFailureCount++;
    } finally {
      _isDraining = false;
      if (_queue.isNotEmpty) {
        _scheduleDrain();
      }
    }
  }

  Future<void> _initStorage() async {
    try {
      Directory? baseDir;
      if (!kIsWeb && Platform.isAndroid) {
        // Use app-specific external files dir on Android so files can be
        // pulled via `adb pull /sdcard/Android/data/com.talkmate.ai/files/...`
        // on Release APKs without root or `run-as`, and with zero runtime permissions.
        baseDir = await getExternalStorageDirectory();
      }
      baseDir ??= await getApplicationSupportDirectory();

      final diagDir = Directory(p.join(baseDir.path, dirName));
      if (!await diagDir.exists()) {
        await diagDir.create(recursive: true);
      }

      final file = File(p.join(diagDir.path, fileName));
      if (await file.exists()) {
        _currentByteCount = await file.length();
      } else {
        await file.create(recursive: true);
        _currentByteCount = 0;
      }

      _targetFile = file;
      _isInitialized = true;
    } catch (_) {
      _initFailed = true;
    }
  }

  Future<void> _rotateFile(File file) async {
    try {
      // J-B-R27-POST.1: Numbered rotation (.1, .2, ...) preserves all rotated
      // JSONL files without overwriting older evidence.
      for (int seq = 1; seq <= 10000; seq++) {
        final candidate = File('${file.path}.$seq');
        if (!await candidate.exists()) {
          if (await file.exists()) {
            await file.rename(candidate.path);
          }
          await file.create(recursive: true);
          _currentByteCount = 0;
          return;
        }
      }
    } catch (_) {
      _writeFailureCount++;
    }
  }

  /// Waits until all currently queued events are flushed to disk.
  Future<void> flush() async {
    while (_isDraining || _queue.isNotEmpty) {
      if (!_isDraining && _queue.isNotEmpty) {
        _scheduleDrain();
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Graceful shutdown: stops accepting new events, drains previously accepted
  /// events up to [timeout], and returns an explicit persistence status map.
  Future<Map<String, Object?>> shutdown({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    _isShuttingDown = true;
    final deadline = DateTime.now().add(timeout);
    while ((_isDraining || _queue.isNotEmpty) &&
        DateTime.now().isBefore(deadline)) {
      if (!_isDraining && _queue.isNotEmpty) {
        _scheduleDrain();
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    final bool timedOut = _isDraining || _queue.isNotEmpty;
    final String status = timedOut
        ? 'FLUSH_TIMED_OUT'
        : (_writeFailureCount > 0 ? 'WRITE_FAILED' : 'DRAINED');

    return <String, Object?>{
      ...healthSnapshot(),
      'status': status,
      'shutdown_completed': !timedOut,
    };
  }

  @visibleForTesting
  void resetForTesting({File? targetFileOverride}) {
    _queue.clear();
    _targetFile = targetFileOverride;
    _isInitialized = targetFileOverride != null;
    _initFailed = false;
    _isDraining = false;
    _isShuttingDown = false;
    _nextEventId = 1;
    _currentByteCount = 0;
    _submittedCount = 0;
    _persistedCount = 0;
    _rejectedCount = 0;
    _rejectedAfterShutdownCount = 0;
    _writeFailureCount = 0;
  }
}
