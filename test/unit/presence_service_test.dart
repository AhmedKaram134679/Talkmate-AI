import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talkmate_ai/core/diagnostics/presence_diagnostics.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/services/presence_service.dart';
import 'package:talkmate_ai/utils/device_identity.dart';

class FakePresenceRpcClient implements PresenceRpcClient {
  int startCalls = 0;
  int heartbeatCalls = 0;
  int endCalls = 0;
  final List<String> heartbeatStatuses = [];
  final List<String> heartbeatSessionIds = [];
  final List<String> endedSessionIds = [];

  Completer<String?>? startCompleter;
  bool heartbeatReturnValue = true;
  bool throwOnHeartbeat = false;
  bool throwOnEnd = false;
  Duration? endDelay;

  @override
  Future<String?> startPresenceSession(String? deviceLabel) async {
    startCalls++;
    if (startCompleter != null) {
      return startCompleter!.future;
    }
    return '00000000-0000-4000-8000-00000000000$startCalls';
  }

  @override
  Future<bool> heartbeatPresenceSession(String sessionId, String status) async {
    heartbeatCalls++;
    heartbeatSessionIds.add(sessionId);
    heartbeatStatuses.add(status);
    if (throwOnHeartbeat) {
      throw Exception('transient network error');
    }
    return heartbeatReturnValue;
  }

  @override
  Future<bool> endPresenceSession(String sessionId) async {
    endCalls++;
    endedSessionIds.add(sessionId);
    if (endDelay != null) {
      await Future.delayed(endDelay!);
    }
    if (throwOnEnd) {
      throw Exception('network error during logout');
    }
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    DeviceIdentity.resetForTesting();
  });

  group('OP-04.20 PresenceService & DeviceIdentity Unit Tests', () {
    test('1 & 2. Login creates one session; repeated init does not duplicate',
        () async {
      final rpc = FakePresenceRpcClient();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final sid1 = await svc.startSessionForUser('user-a');
      final sid2 = await svc.startSessionForUser('user-a');

      expect(sid1, isNotNull);
      expect(sid2, equals(sid1));
      expect(rpc.startCalls, equals(1));
    });

    test('3. Concurrent initialization is single-flight', () async {
      final rpc = FakePresenceRpcClient()..startCompleter = Completer();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final f1 = svc.startSessionForUser('user-a');
      final f2 = svc.startSessionForUser('user-a');
      rpc.startCompleter!.complete('11111111-1111-4111-8111-111111111111');

      final results = await Future.wait([f1, f2]);
      expect(results[0], equals('11111111-1111-4111-8111-111111111111'));
      expect(results[1], equals('11111111-1111-4111-8111-111111111111'));
      expect(rpc.startCalls, equals(1));
    });

    test('4 & 5. Foreground starts heartbeat; paused stops heartbeat',
        () async {
      final rpc = FakePresenceRpcClient();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      await svc.startSessionForUser('user-a');
      expect(svc.isHeartbeatRunning, isTrue);

      await svc.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(svc.isHeartbeatRunning, isFalse);

      await svc.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(svc.isHeartbeatRunning, isTrue);
      expect(rpc.startCalls, equals(1));
    });

    test('6, 7 & 8. Heartbeat uses active UUID and maps statuses safely',
        () async {
      final rpc = FakePresenceRpcClient();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final sid = await svc.startSessionForUser('user-a');
      svc.setAppStatus(UserStatus.inCall);
      await svc.sendHeartbeat();

      svc.setAppStatus(UserStatus.away);
      await svc.sendHeartbeat();

      expect(rpc.heartbeatSessionIds, everyElement(equals(sid)));
      expect(rpc.heartbeatStatuses, equals(['busy', 'online']));
      expect(PresenceService.mapStatusToRpc(UserStatus.inRoomVoice), 'busy');
      expect(PresenceService.mapStatusToRpc(UserStatus.inRoomVideo), 'busy');
      expect(PresenceService.mapStatusToRpc(UserStatus.busy), 'busy');
      expect(PresenceService.mapStatusToRpc(UserStatus.online), 'online');
    });

    test('9 & 10. Transient network error preserves session & bounds retries',
        () async {
      final rpc = FakePresenceRpcClient()..throwOnHeartbeat = true;
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        retryDelays: const [
          Duration(milliseconds: 5),
          Duration(milliseconds: 10),
        ],
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final sid = await svc.startSessionForUser('user-a');
      await svc.sendHeartbeat();
      await Future.delayed(const Duration(milliseconds: 40));

      expect(svc.activeSessionId, equals(sid));
      expect(rpc.startCalls, equals(1));
      expect(rpc.heartbeatCalls, lessThanOrEqualTo(3));
    });

    test('11. Definitive false heartbeat recovers with fresh session',
        () async {
      final rpc = FakePresenceRpcClient()..heartbeatReturnValue = false;
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final sid1 = await svc.startSessionForUser('user-a');
      await svc.sendHeartbeat();

      expect(rpc.startCalls, equals(2));
      expect(svc.activeSessionId, isNot(equals(sid1)));
    });

    test('12 & 13. Logout terminates session and completes even on error/timeout',
        () async {
      final rpc = FakePresenceRpcClient();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        logoutTimeout: const Duration(milliseconds: 30),
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final sid = await svc.startSessionForUser('user-a');
      final ok = await svc.endSessionForLogout();
      expect(ok, isTrue);
      expect(rpc.endedSessionIds, contains(sid));
      expect(svc.activeSessionId, isNull);

      // Timeout case still clears local state safely
      rpc.endDelay = const Duration(milliseconds: 100);
      await svc.startSessionForUser('user-a');
      final timedOut = await svc.endSessionForLogout();
      expect(timedOut, isFalse);
      expect(svc.activeSessionId, isNull);
    });

    test('14 & 15. Account switch & stale async response cannot contaminate B',
        () async {
      final rpc = FakePresenceRpcClient()..startCompleter = Completer();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final staleA = svc.startSessionForUser('user-a');
      await svc.endSessionForLogout();

      // Switch to user B
      rpc.startCompleter = null;
      final sidB = await svc.startSessionForUser('user-b');
      expect(svc.activeUserId, equals('user-b'));
      expect(svc.activeSessionId, equals(sidB));

      // Complete stale A response late
      expect(await staleA, isNull);
      expect(svc.activeUserId, equals('user-b'));
      expect(svc.activeSessionId, equals(sidB));
    });

    test('16. DeviceIdentity.getId() is stable under concurrent calls',
        () async {
      final results = await Future.wait([
        DeviceIdentity.getId(),
        DeviceIdentity.getId(),
        DeviceIdentity.getId(),
      ]);
      expect(results[0], isNotEmpty);
      expect(results[1], equals(results[0]));
      expect(results[2], equals(results[0]));
    });

    test('Multi-device logical isolation: ending Device A does not clear Device B',
        () async {
      final rpcA = FakePresenceRpcClient();
      final rpcB = FakePresenceRpcClient();
      final devA = PresenceService.forTesting(
          rpcClient: rpcA, deviceIdProvider: () async => 'dev-a');
      final devB = PresenceService.forTesting(
          rpcClient: rpcB, deviceIdProvider: () async => 'dev-b');
      addTearDown(() {
        devA.dispose();
        devB.dispose();
      });

      await devA.startSessionForUser('user-a');
      final sidB = await devB.startSessionForUser('user-a');
      await devA.endSessionForLogout();

      expect(devA.activeSessionId, isNull);
      expect(devB.activeSessionId, equals(sidB));
    });

    test('OP-04.21.3.2: Empty UID logs presence_start_skipped_empty_uid and skips RPC',
        () async {
      final logs = <String>[];
      PresenceDiagnostics.testSink = logs.add;
      addTearDown(PresenceDiagnostics.resetForTesting);

      final rpc = FakePresenceRpcClient();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
      );
      addTearDown(svc.dispose);

      final sid = await svc.startSessionForUser('');
      expect(sid, isNull);
      expect(rpc.startCalls, equals(0));
      expect(logs.any((l) => l.contains('presence_start_skipped_empty_uid')), isTrue);
    });

    test('OP-04.21.3.2: Resume recovers session when _activeUserId is null & auth is active',
        () async {
      final rpc = FakePresenceRpcClient();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
        authUserIdProvider: () => 'user-recovered',
      );
      addTearDown(svc.dispose);

      expect(svc.activeUserId, isNull);
      await svc.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future.delayed(const Duration(milliseconds: 20));

      expect(rpc.startCalls, equals(1));
      expect(svc.activeUserId, equals('user-recovered'));
      expect(svc.activeSessionId, isNotNull);

      // Repeated resume does not create duplicate session
      await svc.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future.delayed(const Duration(milliseconds: 20));
      expect(rpc.startCalls, equals(1));
    });

    test('OP-04.21.3.2: Login overlapping with resume is single-flight (1 RPC)',
        () async {
      final rpc = FakePresenceRpcClient()..startCompleter = Completer();
      final svc = PresenceService.forTesting(
        rpcClient: rpc,
        deviceIdProvider: () async => 'dev-1',
        authUserIdProvider: () => 'user-a',
      );
      addTearDown(svc.dispose);

      final loginFuture = svc.startSessionForUser('user-a');
      await svc.didChangeAppLifecycleState(AppLifecycleState.resumed);
      rpc.startCompleter!.complete('22222222-2222-4222-8222-222222222222');

      final sid = await loginFuture;
      expect(sid, equals('22222222-2222-4222-8222-222222222222'));
      expect(rpc.startCalls, equals(1));
    });
  });
}
