import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File testLogFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('call_diag_test_');
    testLogFile = File('${tempDir.path}/talkmate_call_diag.log');
    CallDiagLogger.resetForTesting();
    CallDiagLogger.setFileForTesting(testLogFile);
  });

  tearDown(() async {
    CallDiagLogger.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('CallDiagLogger enqueues entries and flushes asynchronously in order',
      () async {
    CallDiagLogger.log('CALL_DIAG: [WINDOWS] EVENT_1 | callId: test-call-1');
    CallDiagLogger.log('CALL_DIAG: [WINDOWS] EVENT_2 | callId: test-call-1');
    CallDiagLogger.log('CALL_DIAG: [WINDOWS] EVENT_3 | callId: test-call-1');

    await CallDiagLogger.flushForTesting();

    expect(await testLogFile.exists(), isTrue);
    final content = await testLogFile.readAsString();

    expect(content.contains('EVENT_1'), isTrue);
    expect(content.contains('EVENT_2'), isTrue);
    expect(content.contains('EVENT_3'), isTrue);

    // Verify ordering
    final pos1 = content.indexOf('EVENT_1');
    final pos2 = content.indexOf('EVENT_2');
    final pos3 = content.indexOf('EVENT_3');
    expect(pos1 < pos2, isTrue);
    expect(pos2 < pos3, isTrue);
  });

  test('CallDiagLogger safely handles rotation when file size exceeds limit',
      () async {
    // Write 5MB to trigger rotation on next write
    final largeString = 'A' * (5 * 1024 * 1024);
    await testLogFile.writeAsString(largeString);
    CallDiagLogger.setFileForTesting(testLogFile,
        initialBytes: 5 * 1024 * 1024);

    CallDiagLogger.log('CALL_DIAG: [WINDOWS] POST_ROTATION_EVENT');
    await CallDiagLogger.flushForTesting();

    final backupFile = File('${testLogFile.path}.old');
    expect(await backupFile.exists(), isTrue);
    expect(await backupFile.length(), equals(5 * 1024 * 1024));

    final newContent = await testLogFile.readAsString();
    expect(newContent.contains('POST_ROTATION_EVENT'), isTrue);
  });
}
