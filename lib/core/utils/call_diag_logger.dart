import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:talkmate_ai/core/diagnostics/independent_diag_sink.dart';

/// Production-safe, non-blocking asynchronous diagnostic file sink for Windows & cross-platform diagnostics.
///
/// Features:
/// - Double-ended queue ([Queue]) for O(1) removals.
/// - Unbounded UI execution: `log()` enqueues immediately and returns synchronously.
/// - Serialized background worker drains queue via asynchronous chunked file I/O.
/// - File rotation/truncation guard when size exceeds ~5MB.
/// - Hard queue limit (10,000 entries) preventing unbounded memory usage.
/// - Fail-closed: Never throws or interrupts call signaling/lifecycle paths.
class CallDiagLogger {
  CallDiagLogger._();

  static const String fileName = 'talkmate_call_diag.log';
  static const int maxFileSizeBytes = 5 * 1024 * 1024; // 5 MB
  static const int maxQueueCapacity = 10000;

  static final Queue<String> _queue = Queue<String>();
  static bool _isDraining = false;
  static bool _isInitialized = false;
  static bool _initFailed = false;
  static File? _logFile;
  static int _currentByteCount = 0;
  static int _droppedCount = 0;

  // Visible for testing
  @visibleForTesting
  static void setFileForTesting(File file, {int initialBytes = 0}) {
    _logFile = file;
    _isInitialized = true;
    _initFailed = false;
    _currentByteCount = initialBytes;
    _droppedCount = 0;
  }

  // Visible for testing
  @visibleForTesting
  static void resetForTesting() {
    _queue.clear();
    _isDraining = false;
    _isInitialized = false;
    _initFailed = false;
    _logFile = null;
    _currentByteCount = 0;
    _droppedCount = 0;
  }

  // Visible for testing
  @visibleForTesting
  static int get queueLength => _queue.length;

  /// Log a diagnostic message without blocking the caller.
  ///
  /// Also mirrors to `debugPrint` for active debugging consoles.
  static void log(String message) {
    debugPrint(message);

    // J-B-R27: Mirror structured CALL_DIAG events into the independent JSONL sink
    // so Android Release APKs and Windows GUI builds persist machine-readable
    // diagnostics without depending on Logcat or stderr.
    IndependentDiagSink.instance.emitFromLegacyLine(message);
    if (message.contains('CALL_ENDED') ||
        message.contains('DISPOSE') ||
        message.contains('CLEANUP')) {
      unawaited(IndependentDiagSink.instance.flush());
    }

    if (_initFailed) return;

    if (_queue.length >= maxQueueCapacity) {
      _droppedCount++;
      if (_droppedCount % 500 == 1) {
        debugPrint(
            'CALL_DIAG_LOGGER_OVERFLOW: Queue limit reached, dropped $_droppedCount entries');
      }
      return;
    }

    final timestamp = DateTime.now().toIso8601String();
    final entry = '[$timestamp] $message\n';
    _queue.add(entry);

    _scheduleDrain();
  }

  static void _scheduleDrain() {
    if (_isDraining) return;
    _isDraining = true;
    scheduleMicrotask(_drain);
  }

  static Future<void> _drain() async {
    try {
      if (!_isInitialized) {
        await _initStorage();
        if (_initFailed || _logFile == null) {
          _queue.clear();
          return;
        }
      }

      final file = _logFile;
      if (file == null) {
        _queue.clear();
        return;
      }

      while (_queue.isNotEmpty) {
        final buffer = StringBuffer();
        if (_droppedCount > 0) {
          buffer.write(
              '[${DateTime.now().toIso8601String()}] [WARNING] Dropped $_droppedCount diagnostic entries due to queue limit.\n');
          _droppedCount = 0;
        }

        // Drain up to 200 items per chunk
        int count = 0;
        while (_queue.isNotEmpty && count < 200) {
          buffer.write(_queue.removeFirst());
          count++;
        }

        final content = buffer.toString();
        final bytes = content.length;

        // Rotation check: rotate if exceeding 5MB
        if (_currentByteCount + bytes > maxFileSizeBytes) {
          await _rotateLogFile(file);
        }

        await file.writeAsString(content, mode: FileMode.append, flush: true);
        _currentByteCount += bytes;
      }
    } catch (e) {
      debugPrint('CallDiagLogger drain error (non-fatal): $e');
    } finally {
      _isDraining = false;
      if (_queue.isNotEmpty) {
        _scheduleDrain();
      }
    }
  }

  static Future<void> _initStorage() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final targetPath = p.join(dir.path, fileName);
      final file = File(targetPath);
      final parentDir = file.parent;

      if (!await parentDir.exists()) {
        await parentDir.create(recursive: true);
      }

      if (await file.exists()) {
        _currentByteCount = await file.length();
      } else {
        await file.create(recursive: true);
        _currentByteCount = 0;
      }

      _logFile = file;
      _isInitialized = true;
    } catch (e) {
      debugPrint(
          'CallDiagLogger: Failed to initialize diagnostic file sink: $e');
      _initFailed = true;
    }
  }

  static Future<void> _rotateLogFile(File file) async {
    try {
      final backupPath = '${file.path}.old';
      final backupFile = File(backupPath);
      if (await backupFile.exists()) {
        await backupFile.delete();
      }
      if (await file.exists()) {
        await file.rename(backupPath);
      }
      await file.create(recursive: true);
      _currentByteCount = 0;
    } catch (e) {
      // If rotation fails, attempt simple truncation
      try {
        await file.writeAsString('', mode: FileMode.write);
        _currentByteCount = 0;
      } catch (_) {}
    }
  }

  /// Flushes all pending log entries to disk.
  /// Primarily used by tests to ensure all items are committed.
  @visibleForTesting
  static Future<void> flushForTesting() async {
    while (_isDraining || _queue.isNotEmpty) {
      if (!_isDraining && _queue.isNotEmpty) {
        _scheduleDrain();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Validates whether [id] is a well-formed UUID (v4/standard format).
  static bool isUUID(String? id) {
    if (id == null) return false;
    final trimmed = id.trim();
    if (trimmed.isEmpty) return false;
    final uuidRegex = RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        caseSensitive: false);
    return uuidRegex.hasMatch(trimmed);
  }

  /// Sanitizes a UUID string, returning null if invalid/whitespace/empty when [returnNullIfInvalid] is true.
  static String? sanitizeUUID(String? id, {bool returnNullIfInvalid = true}) {
    if (id == null) return null;
    final trimmed = id.trim();
    if (trimmed.isEmpty) return returnNullIfInvalid ? null : trimmed;
    final uuidRegex = RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        caseSensitive: false);
    if (!uuidRegex.hasMatch(trimmed)) {
      return returnNullIfInvalid ? null : trimmed;
    }
    return trimmed;
  }
}
