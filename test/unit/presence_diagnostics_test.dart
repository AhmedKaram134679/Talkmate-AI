import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talkmate_ai/core/diagnostics/presence_diagnostics.dart';
import 'package:talkmate_ai/data/services/presence_service.dart';
import 'package:talkmate_ai/utils/device_identity.dart';

class _DiagFakeRpc implements PresenceRpcClient {
  bool failStart = false;
  bool hbReturn = true;
  Object? hbError;
  bool endReturn = true;
  int startSeq = 0;

  @override
  Future<String?> startPresenceSession(String? deviceLabel) async {
    if (failStart) throw const SocketException('secret-jwt-eyJhbGciOiJIUzI1NiJ9');
    startSeq++;
    return 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeee$startSeq';
  }

  @override
  Future<bool> heartbeatPresenceSession(String sessionId, String status) async {
    if (hbError != null) throw hbError!;
    return hbReturn;
  }

  @override
  Future<bool> endPresenceSession(String sessionId) async => endReturn;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captured = <Map<String, dynamic>>[];

  setUp(() {
    captured.clear();
    SharedPreferences.setMockInitialValues({});
    DeviceIdentity.resetForTesting();
    PresenceDiagnostics.platformOverride = 'android';
    PresenceDiagnostics.testSink = (line) {
      expect(line.startsWith(PresenceDiagnostics.prefix), isTrue);
      final jsonStr = line.substring(PresenceDiagnostics.prefix.length).trim();
      captured.add(jsonDecode(jsonStr) as Map<String, dynamic>);
    };
  });

  tearDown(() {
    PresenceDiagnostics.testSink = null;
    PresenceDiagnostics.platformOverride = null;
  });

  List<String> eventNames() =>
      captured.map((e) => e['event'] as String).toList();

  group('OP-04.21.2 Cross-Platform Presence Diagnostics Tests', () {
    test('DeviceIdentity logs generation and reuse without raw ID', () async {
      final id1 = await DeviceIdentity.getId();
      expect(eventNames(), contains('device_identity_init_started'));
      expect(eventNames(), contains('device_identity_generated'));
      expect(captured.toString(), isNot(contains(id1)));

      captured.clear();
      DeviceIdentity.resetForTesting();
      final id2 = await DeviceIdentity.getId();
      expect(id2, equals(id1));
      expect(eventNames(), contains('device_identity_reused'));
      expect(captured.toString(), isNot(contains(id2)));
    });

    test('Start success, duplicate prevention, and secret-safe failure',
        () async {
      final rpc = _DiagFakeRpc();
      final svc = PresenceService.forTesting(
          rpcClient: rpc, deviceIdProvider: () async => 'dev-1');
      addTearDown(svc.dispose);

      final sid = await svc.startSessionForUser('u1');
      await svc.startSessionForUser('u1');
      expect(eventNames(), containsAll([
        'presence_start_requested',
        'presence_start_rpc_started',
        'presence_start_rpc_succeeded',
        'presence_start_duplicate_prevented',
      ]));
      expect(captured.toString(), isNot(contains(sid!)));

      // Sensitive exception must not leak JWT payload
      captured.clear();
      final rpcFail = _DiagFakeRpc()..failStart = true;
      final svcFail = PresenceService.forTesting(
          rpcClient: rpcFail, deviceIdProvider: () async => 'dev-1');
      addTearDown(svcFail.dispose);
      await svcFail.startSessionForUser('u2');
      expect(eventNames(), contains('presence_start_rpc_failed'));
      expect(captured.toString(), isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
    });

    test('Heartbeat success, false result, network error, timeout, and retry',
        () async {
      final rpc = _DiagFakeRpc();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        retryDelays: const [Duration(milliseconds: 5)],
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      await svc.startSessionForUser('u1');
      captured.clear();

      // Success
      await svc.sendHeartbeat();
      expect(eventNames(), contains('presence_heartbeat_succeeded'));

      // Network error -> retry scheduled -> recovery
      captured.clear();
      rpc.hbError = const SocketException('offline');
      await svc.sendHeartbeat();
      expect(eventNames(), contains('presence_heartbeat_failed'));
      expect(eventNames(), contains('presence_heartbeat_retry_scheduled'));
      expect(
        captured.firstWhere((e) => e['event'] == 'presence_heartbeat_failed')[
            'error_type'],
        equals('network_error'),
      );

      // Timeout classification
      captured.clear();
      rpc.hbError = TimeoutException('rpc timeout');
      await svc.sendHeartbeat();
      expect(
        captured.firstWhere((e) => e['event'] == 'presence_heartbeat_failed')[
            'error_type'],
        equals('timeout'),
      );

      // Distinct false RPC result
      captured.clear();
      rpc.hbError = null;
      rpc.hbReturn = false;
      await svc.sendHeartbeat();
      expect(eventNames(), contains('presence_heartbeat_returned_false'));
    });

    test('Session end success and false result logged distinctly', () async {
      final rpc = _DiagFakeRpc();
      final svc = PresenceService.forTesting(
          rpcClient: rpc, deviceIdProvider: () async => 'dev-1');
      addTearDown(svc.dispose);

      await svc.startSessionForUser('u1');
      captured.clear();
      await svc.endSessionForLogout();
      expect(eventNames(), contains('presence_end_rpc_succeeded'));

      rpc.endReturn = false;
      await svc.startSessionForUser('u1');
      captured.clear();
      await svc.endSessionForLogout();
      expect(eventNames(), contains('presence_end_rpc_returned_false'));
    });

    test('Android and Windows lifecycle events carry platform & prev/new state',
        () async {
      final rpc = _DiagFakeRpc();
      final svc = PresenceService.forTesting(
          rpcClient: rpc, deviceIdProvider: () async => 'dev-1');
      addTearDown(svc.dispose);

      PresenceDiagnostics.platformOverride = 'android';
      await svc.didChangeAppLifecycleState(AppLifecycleState.paused);
      PresenceDiagnostics.platformOverride = 'windows';
      await svc.didChangeAppLifecycleState(AppLifecycleState.resumed);

      final lifeEvents = captured
          .where((e) => e['event'] == 'presence_lifecycle_transition')
          .toList();
      expect(lifeEvents.length, equals(2));
      expect(lifeEvents[0]['platform'], equals('android'));
      expect(lifeEvents[0]['app_lifecycle_state'], equals('paused'));
      expect(lifeEvents[1]['platform'], equals('windows'));
      expect(lifeEvents[1]['previous_lifecycle_state'], equals('paused'));
      expect(lifeEvents[1]['app_lifecycle_state'], equals('resumed'));
    });

    test('Release-mode persistent file logging writes JSON with build_mode=release',
        () async {
      final tmpDir = await Directory.systemTemp.createTemp('presence_diag_test_');
      addTearDown(() async {
        PresenceDiagnostics.resetForTesting();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      PresenceDiagnostics.resetForTesting();
      PresenceDiagnostics.platformOverride = 'android';
      PresenceDiagnostics.buildModeOverride = 'release';
      PresenceDiagnostics.logDirectoryProvider = () async => tmpDir;

      PresenceDiagnostics.log(
        event: 'presence_start_rpc_succeeded',
        operation: 'start_presence_session',
        result: 'success',
        durationMs: 42,
        correlationId: 'android_start_1',
        sessionRef: PresenceDiagnostics.redactRef('11111111-2222-4333-8444-555555555555'),
      );
      await PresenceDiagnostics.flushForTesting();

      final logPath = PresenceDiagnostics.currentLogFilePath;
      expect(logPath, isNotNull);
      expect(logPath!, endsWith('android_presence_release.log'));
      final content = await File(logPath).readAsString();
      expect(content, contains('"build_mode":"release"'));
      expect(content, contains('"application_version":"1.0.0+1"'));
      expect(content, contains('"session_reference":"1111...5555"'));
      expect(content, isNot(contains('11111111-2222-4333-8444-555555555555')));
    });
  });
}
