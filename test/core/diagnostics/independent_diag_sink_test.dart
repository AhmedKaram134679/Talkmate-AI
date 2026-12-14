import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:talkmate_ai/core/diagnostics/independent_diag_sink.dart';

void main() {
  late Directory tempDir;
  late File targetFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('j_b_r27_sink_test_');
    targetFile = File(p.join(tempDir.path, 'dart_events.jsonl'));
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('emits valid j-b-r27.v1 JSONL schema with all required fields', () async {
    final sink = IndependentDiagSink(targetFileOverride: targetFile);

    final accepted = sink.emit(
      eventName: 'REMOTE_RENDERER_INIT_DONE',
      callId: '995cbdcf-a70e-43c7-8ce2-9fb8048ac13a',
      correlationId: 'neg-test-001',
      trackId: 'video-track-1',
      rendererId: 'remote@1234',
      textureId: 42,
      direction: 'recv',
      mediaKind: 'video',
      payload: <String, Object?>{'width': 1280, 'height': 720},
    );

    expect(accepted, isTrue);
    await sink.flush();

    final lines = await targetFile.readAsLines();
    expect(lines.length, 1);

    final decoded = jsonDecode(lines.first) as Map<String, dynamic>;
    expect(decoded['schema_version'], IndependentDiagSink.schemaVersion);
    expect(decoded['event_id'], 1);
    expect(decoded['event_name'], 'REMOTE_RENDERER_INIT_DONE');
    expect(decoded['timestamp_utc'], isA<String>());
    expect(decoded['monotonic_ns'], isA<int>());
    expect(decoded['platform'], isA<String>());
    expect(decoded['process_id'], isA<int>());
    expect(decoded['call_id'], '995cbdcf-a70e-43c7-8ce2-9fb8048ac13a');
    expect(decoded['correlation_id'], 'neg-test-001');
    expect(decoded['track_id'], 'video-track-1');
    expect(decoded['renderer_id'], 'remote@1234');
    expect(decoded['texture_id'], 42);
    expect(decoded['direction'], 'recv');
    expect(decoded['media_kind'], 'video');
    expect(decoded['event_payload'], <String, dynamic>{'width': 1280, 'height': 720});

    expect(sink.submittedCount, 1);
    expect(sink.persistedCount, 1);
    expect(sink.rejectedCount, 0);
    expect(sink.writeFailureCount, 0);
  });

  test('handles nullable metadata fields and appends across sink reopens', () async {
    final sink1 = IndependentDiagSink(targetFileOverride: targetFile);
    sink1.emit(eventName: 'SESSION_A_EVENT');
    await sink1.flush();

    final sink2 = IndependentDiagSink(targetFileOverride: targetFile);
    sink2.emit(eventName: 'SESSION_B_EVENT');
    await sink2.flush();

    final lines = await targetFile.readAsLines();
    expect(lines.length, 2);

    final first = jsonDecode(lines[0]) as Map<String, dynamic>;
    final second = jsonDecode(lines[1]) as Map<String, dynamic>;
    expect(first['event_name'], 'SESSION_A_EVENT');
    expect(first['call_id'], isNull);
    expect(first['texture_id'], isNull);
    expect(second['event_name'], 'SESSION_B_EVENT');
  });

  test('enforces bounded queue and tracks rejected events accurately', () async {
    final sink = IndependentDiagSink(
      maxQueueCapacity: 5,
      targetFileOverride: targetFile,
    );

    int accepted = 0;
    int rejected = 0;
    for (int i = 0; i < 20; i++) {
      if (sink.emit(eventName: 'BURST_EVENT_$i')) {
        accepted++;
      } else {
        rejected++;
      }
    }

    expect(accepted, 5);
    expect(rejected, 15);
    expect(sink.submittedCount, 20);
    expect(sink.rejectedCount, 15);

    await sink.flush();
    expect(sink.persistedCount, 5);

    final lines = await targetFile.readAsLines();
    expect(lines.length, 5);
  });

  test('parses legacy CALL_DIAG lines into structured JSONL records', () async {
    final sink = IndependentDiagSink(targetFileOverride: targetFile);

    sink.emitFromLegacyLine(
      '[CALL_DIAG] REMOTE_RENDERER_SRC_OBJECT_ASSIGN_DONE: call_id=abc-123, correlation_id=neg-456, track_id=trk-789, texture_id=17',
    );
    await sink.flush();

    final lines = await targetFile.readAsLines();
    expect(lines.length, 1);

    final decoded = jsonDecode(lines.first) as Map<String, dynamic>;
    expect(decoded['event_name'], 'REMOTE_RENDERER_SRC_OBJECT_ASSIGN_DONE');
    expect(decoded['call_id'], 'abc-123');
    expect(decoded['correlation_id'], 'neg-456');
    expect(decoded['track_id'], 'trk-789');
    expect(decoded['texture_id'], 17);
    expect(
      (decoded['event_payload'] as Map<String, dynamic>)['raw_message'],
      contains('REMOTE_RENDERER_SRC_OBJECT_ASSIGN_DONE'),
    );
  });

  test('exposes accurate healthSnapshot counters', () async {
    final sink = IndependentDiagSink(targetFileOverride: targetFile);
    sink.emit(eventName: 'HEALTH_CHECK_EVENT');
    await sink.flush();

    final health = sink.healthSnapshot();
    expect(health['schema_version'], IndependentDiagSink.schemaVersion);
    expect(health['submitted'], 1);
    expect(health['persisted'], 1);
    expect(health['rejected'], 0);
    expect(health['write_failures'], 0);
    expect(health['pending_queue'], 0);
    expect(health['initialized'], isTrue);
    expect(health['init_failed'], isFalse);
    expect(health['healthy'], isTrue);
    expect(health['resolved_path'], targetFile.path);
  });

  test('rotates with numbered suffixes (.1, .2) without overwriting older files', () async {
    final sink = IndependentDiagSink(
      maxFileSizeBytes: 220,
      targetFileOverride: targetFile,
    );

    for (int i = 0; i < 6; i++) {
      sink.emit(
        eventName: 'ROTATION_TEST_EVENT_$i',
        payload: <String, Object?>{'index': i, 'pad': 'x' * 60},
      );
      await sink.flush();
    }

    final rotated1 = File('${targetFile.path}.1');
    final rotated2 = File('${targetFile.path}.2');
    expect(await rotated1.exists(), isTrue);
    expect(await rotated2.exists(), isTrue);
    expect(await targetFile.exists(), isTrue);

    // Every line in every rotated and active file must be valid JSONL.
    int totalLines = 0;
    for (final f in <File>[rotated1, rotated2, targetFile]) {
      final lines = await f.readAsLines();
      for (final line in lines) {
        final decoded = jsonDecode(line) as Map<String, dynamic>;
        expect(decoded['schema_version'], IndependentDiagSink.schemaVersion);
        totalLines++;
      }
    }
    expect(totalLines, greaterThanOrEqualTo(3));
  });

  test('records writer failure, marks sink unhealthy, and never stalls queue', () async {
    // Pointing targetFile at an existing directory forces File.writeAsString to fail.
    final blockingDirAsFile = File(tempDir.path);
    final sink = IndependentDiagSink(targetFileOverride: blockingDirAsFile);

    expect(sink.emit(eventName: 'WILL_FAIL_WRITE_1'), isTrue);
    expect(sink.emit(eventName: 'WILL_FAIL_WRITE_2'), isTrue);
    await sink.flush();

    expect(sink.writeFailureCount, 2);
    expect(sink.persistedCount, 0);
    expect(sink.pendingQueueLength, 0);
    expect(sink.isHealthy, isFalse);
    expect(sink.healthSnapshot()['healthy'], isFalse);
  });

  test('resetForTesting safely reinitializes sink state without duplicate writers', () async {
    final sink = IndependentDiagSink(targetFileOverride: targetFile);
    sink.emit(eventName: 'BEFORE_RESET');
    await sink.flush();

    final secondFile = File(p.join(tempDir.path, 'dart_events_reinit.jsonl'));
    sink.resetForTesting(targetFileOverride: secondFile);
    sink.emit(eventName: 'AFTER_RESET');
    await sink.flush();

    expect(sink.submittedCount, 1);
    expect(sink.persistedCount, 1);
    expect(sink.isHealthy, isTrue);
    final lines = await secondFile.readAsLines();
    expect(lines.length, 1);
    expect((jsonDecode(lines.first) as Map<String, dynamic>)['event_name'], 'AFTER_RESET');
  });

  test('shutdown drains accepted events, returns DRAINED, and rejects post-shutdown emits', () async {
    final sink = IndependentDiagSink(targetFileOverride: targetFile);
    expect(sink.emit(eventName: 'PRE_SHUTDOWN_1'), isTrue);
    expect(sink.emit(eventName: 'PRE_SHUTDOWN_2'), isTrue);

    final result = await sink.shutdown();
    expect(result['status'], 'DRAINED');
    expect(result['shutdown_completed'], isTrue);
    expect(result['persisted'], 2);
    expect(result['pending_queue'], 0);
    expect(result['queue_complete'], isTrue);

    // Post-shutdown submission must be rejected and counted explicitly.
    expect(sink.emit(eventName: 'POST_SHUTDOWN_REJECTED'), isFalse);
    expect(sink.rejectedAfterShutdownCount, 1);
    expect(sink.rejectedCount, 1);
    expect(sink.isQueueComplete, isFalse);
    expect(sink.isHealthy, isTrue); // writer is healthy, but queue is not complete
  });

  test('shutdown reports WRITE_FAILED when persistence errors occurred', () async {
    final blockingDirAsFile = File(tempDir.path);
    final sink = IndependentDiagSink(targetFileOverride: blockingDirAsFile);
    expect(sink.emit(eventName: 'FAIL_BEFORE_SHUTDOWN'), isTrue);

    final result = await sink.shutdown();
    expect(result['status'], 'WRITE_FAILED');
    expect(result['write_failures'], 1);
    expect(result['writer_healthy'], isFalse);
    expect(result['queue_complete'], isFalse);
  });
}
