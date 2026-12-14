import 'dart:async';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/core/communication/mid_call_signaling_coordinator.dart';

void main() {
  final fixedNow = DateTime.utc(2026, 12, 2, 20, 0, 0);
  final fixedExpires = fixedNow.add(const Duration(seconds: 90));

  Map<String, dynamic> makeRow({
    String id = 'sig-001',
    String callId = 'call-1',
    String negotiationId = 'neg-1',
    String senderId = 'user-a',
    String receiverId = 'user-b',
    String messageType = 'offer',
    Map<String, dynamic>? payload,
    int version = 1,
    DateTime? expiresAt,
  }) {
    return <String, dynamic>{
      'id': id,
      'call_id': callId,
      'negotiation_id': negotiationId,
      'sender_id': senderId,
      'receiver_id': receiverId,
      'message_type': messageType,
      'payload': payload ?? <String, dynamic>{'sdp': 'v=0', 'k': 1},
      'state': 'pending',
      'version': version,
      'created_at': fixedNow.toIso8601String(),
      'expires_at': (expiresAt ?? fixedExpires).toIso8601String(),
    };
  }

  group('J-B-R48 SupabaseMidCallSignalStore INSERT + 23505 + SELECT', () {
    test('1. First insertion succeeds without duplicate SELECT', () async {
      var selectCalls = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (row) async => <String, dynamic>{
          'id': 'sig-new',
          'created_at': fixedNow.toIso8601String(),
          ...row,
        },
        fetchByConflictKeyFn: ({
          required callId,
          required negotiationId,
          required messageType,
          required version,
        }) async {
          selectCalls++;
          return null;
        },
      );

      final rec = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'neg-1',
        senderId: 'user-a',
        receiverId: 'user-b',
        type: MidCallSignalType.offer,
        payload: <String, dynamic>{'sdp': 'v=0', 'k': 1},
        version: 1,
      );

      expect(rec.id, 'sig-new');
      expect(selectCalls, 0);
    });

    test('2. Identical duplicate (23505, different JSON key order) returns idempotent success', () async {
      var selectCalls = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'duplicate key value violates unique constraint',
          code: '23505',
        ),
        fetchByConflictKeyFn: ({
          required callId,
          required negotiationId,
          required messageType,
          required version,
        }) async {
          selectCalls++;
          return makeRow(payload: <String, dynamic>{'k': 1, 'sdp': 'v=0'});
        },
      );

      final rec = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'neg-1',
        senderId: 'user-a',
        receiverId: 'user-b',
        type: MidCallSignalType.offer,
        payload: <String, dynamic>{'sdp': 'v=0', 'k': 1},
        version: 1,
      );

      expect(rec.id, 'sig-001');
      expect(selectCalls, 1);
    });

    test('3. Duplicate with different payload is rejected', () async {
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'duplicate',
          code: '23505',
        ),
        fetchByConflictKeyFn: ({
          required callId,
          required negotiationId,
          required messageType,
          required version,
        }) async =>
            makeRow(payload: <String, dynamic>{'sdp': 'v=DIFFERENT', 'k': 1}),
      );

      await expectLater(
        () => store.persistSignal(
          callId: 'call-1',
          negotiationId: 'neg-1',
          senderId: 'user-a',
          receiverId: 'user-b',
          type: MidCallSignalType.offer,
          payload: <String, dynamic>{'sdp': 'v=0', 'k': 1},
          version: 1,
        ),
        throwsA(isA<MidCallSignalConflictException>()),
      );
    });

    test('4. Duplicate with different sender/receiver/expiration is rejected', () async {
      for (final mismatchedRow in [
        makeRow(senderId: 'user-evil'),
        makeRow(receiverId: 'user-other'),
        makeRow(expiresAt: fixedExpires.add(const Duration(seconds: 5))),
      ]) {
        final store = SupabaseMidCallSignalStore(
          null,
          clock: () => fixedNow,
          insertFn: (_) async => throw const PostgrestException(
            message: 'duplicate',
            code: '23505',
          ),
          fetchByConflictKeyFn: ({
            required callId,
            required negotiationId,
            required messageType,
            required version,
          }) async =>
              mismatchedRow,
        );

        await expectLater(
          () => store.persistSignal(
            callId: 'call-1',
            negotiationId: 'neg-1',
            senderId: 'user-a',
            receiverId: 'user-b',
            type: MidCallSignalType.offer,
            payload: <String, dynamic>{'sdp': 'v=0', 'k': 1},
            version: 1,
          ),
          throwsA(isA<MidCallSignalConflictException>()),
        );
      }
    });

    test('5. Non-23505 error propagates without duplicate SELECT', () async {
      var selectCalls = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'rls denied',
          code: '42501',
        ),
        fetchByConflictKeyFn: ({
          required callId,
          required negotiationId,
          required messageType,
          required version,
        }) async {
          selectCalls++;
          return makeRow();
        },
      );

      await expectLater(
        () => store.persistSignal(
          callId: 'call-1',
          negotiationId: 'neg-1',
          senderId: 'user-a',
          receiverId: 'user-b',
          type: MidCallSignalType.offer,
          payload: <String, dynamic>{'sdp': 'v=0', 'k': 1},
          version: 1,
        ),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      expect(selectCalls, 0);
    });

    test('6. Missing row or failed SELECT after 23505 fails explicitly', () async {
      final missingStore = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'duplicate',
          code: '23505',
        ),
        fetchByConflictKeyFn: ({
          required callId,
          required negotiationId,
          required messageType,
          required version,
        }) async =>
            null,
      );

      await expectLater(
        () => missingStore.persistSignal(
          callId: 'call-1',
          negotiationId: 'neg-1',
          senderId: 'user-a',
          receiverId: 'user-b',
          type: MidCallSignalType.offer,
          payload: <String, dynamic>{'sdp': 'v=0', 'k': 1},
          version: 1,
        ),
        throwsA(isA<MidCallSignalConflictException>()),
      );
    });
  });

  group('J-B-R48 Broadcast Fallback Behavior', () {
    MidCallSignalingCoordinator buildCoord({
      required MidCallSignalStore store,
      required Future<void> Function(MidCallSignalRecord) sendBroadcast,
    }) {
      return MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: store,
        sendBroadcast: sendBroadcast,
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async => null,
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );
    }

    test('7. Transient persistence failure (08006 / SocketException) triggers Broadcast fallback', () async {
      var broadcastCount = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const SocketException('network unreachable'),
      );
      final coord = buildCoord(
        store: store,
        sendBroadcast: (_) async => broadcastCount++,
      );

      final rec = await coord.dispatchOffer(
        receiverId: 'user-b',
        negotiationId: 'neg-1',
        sdp: 'v=0',
      );

      expect(rec, isNotNull);
      expect(rec!.id, startsWith('ephemeral-'));
      expect(broadcastCount, 1);
      coord.dispose();
    });

    test('10. Permanent RLS failure (42501) does NOT trigger Broadcast fallback', () async {
      var broadcastCount = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'new row violates row-level security policy',
          code: '42501',
        ),
      );
      final coord = buildCoord(
        store: store,
        sendBroadcast: (_) async => broadcastCount++,
      );

      await expectLater(
        () => coord.dispatchOffer(
          receiverId: 'user-b',
          negotiationId: 'neg-1',
          sdp: 'v=0',
        ),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      expect(broadcastCount, 0);
      coord.dispose();
    });

    test('11. Unknown exception is handled conservatively (no Broadcast fallback)', () async {
      var broadcastCount = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw StateError('unexpected failure'),
      );
      final coord = buildCoord(
        store: store,
        sendBroadcast: (_) async => broadcastCount++,
      );

      await expectLater(
        () => coord.publishCameraState(receiverId: 'user-b', isVideoOn: true),
        throwsA(isA<StateError>()),
      );
      expect(broadcastCount, 0);
      coord.dispose();
    });

    test('12. classifyMidCallPersistError enforces explicit conservative SQLSTATE allowlist', () {
      expect(
        classifyMidCallPersistError(MidCallSignalConflictException('x')),
        MidCallPersistErrorKind.conflictingDuplicate,
      );
      for (final transient in [
        const SocketException('offline'),
        TimeoutException('timed out'),
        const PostgrestException(message: 'conn', code: '08000'),
        const PostgrestException(message: 'conn', code: '08003'),
        const PostgrestException(message: 'conn', code: '08006'),
        const PostgrestException(message: 'cannot_connect_now', code: '57P03'),
      ]) {
        expect(
          classifyMidCallPersistError(transient),
          MidCallPersistErrorKind.transientTransport,
          reason: 'Expected transient for $transient',
        );
      }
      for (final permanentCode in [
        '57014', // query_canceled — MUST NOT be transient
        '53000', // insufficient_resources — MUST NOT be transient
        '53300', // too_many_connections — MUST NOT be transient
        '42501', // RLS / insufficient_privilege
        '23503', // FK violation
        '23514', // CHECK violation
        '23502', // NOT NULL violation
        '42P01', // undefined_table
        '99999', // unknown SQLSTATE
      ]) {
        expect(
          classifyMidCallPersistError(
            PostgrestException(message: 'err', code: permanentCode),
          ),
          MidCallPersistErrorKind.permanentDatabaseOrAuth,
          reason: 'Expected permanentDatabaseOrAuth for SQLSTATE $permanentCode',
        );
      }
      expect(
        classifyMidCallPersistError(StateError('unknown')),
        MidCallPersistErrorKind.unknownConservative,
      );
    });

    test('8. Conflicting duplicate (MidCallSignalConflictException) does NOT broadcast', () async {
      var broadcastCount = 0;
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'duplicate',
          code: '23505',
        ),
        fetchByConflictKeyFn: ({
          required callId,
          required negotiationId,
          required messageType,
          required version,
        }) async =>
            makeRow(payload: <String, dynamic>{'sdp': 'TAMPERED'}),
      );
      final coord = buildCoord(
        store: store,
        sendBroadcast: (_) async => broadcastCount++,
      );

      await expectLater(
        () => coord.dispatchOffer(
          receiverId: 'user-b',
          negotiationId: 'neg-1',
          sdp: 'v=0',
        ),
        throwsA(isA<MidCallSignalConflictException>()),
      );
      expect(broadcastCount, 0);
      coord.dispose();
    });

    test('9. Both persistence and Broadcast fail -> rethrows total signaling failure', () async {
      final store = SupabaseMidCallSignalStore(
        null,
        clock: () => fixedNow,
        insertFn: (_) async => throw const PostgrestException(
          message: 'db down',
          code: '08006',
        ),
      );
      final coord = buildCoord(
        store: store,
        sendBroadcast: (_) async => throw StateError('realtime down'),
      );

      await expectLater(
        () => coord.publishCameraState(receiverId: 'user-b', isVideoOn: true),
        throwsA(isA<PostgrestException>()),
      );
      coord.dispose();
    });
  });

  group('J-B-R51 Bounded Active-Call Reconciliation While Realtime Connected', () {
    test('13. Recovers persisted offer missed by Broadcast without any Realtime reconnect', () async {
      final pending = <MidCallSignalRecord>[
        MidCallSignalRecord.fromJson(makeRow(
          id: 'sig-missed-1',
          senderId: 'user-b',
          receiverId: 'user-a',
          payload: <String, dynamic>{'sdp': 'v=0-offer'},
        )),
      ];
      final appliedOffers = <String>[];
      var fetchCalls = 0;

      final fakeStore = _FakeReconciliationStore(
        onFetch: () async {
          fetchCalls++;
          return List<MidCallSignalRecord>.from(pending);
        },
        onUpdateState: (id, state) async {
          if (state == MidCallSignalState.processed) {
            pending.removeWhere((r) => r.id == id);
          }
        },
      );

      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: fakeStore,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (peer, sdp, cid) async {
          appliedOffers.add('$peer:$cid:$sdp');
          return null;
        },
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
        activeReconciliationInterval: const Duration(milliseconds: 25),
      );

      coord.startActiveReconciliation();
      coord.startActiveReconciliation();
      expect(coord.isActiveReconciliationRunning, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(fetchCalls, greaterThanOrEqualTo(1));
      expect(appliedOffers, ['user-b:neg-1:v=0-offer']);

      coord.dispose();
      expect(coord.isActiveReconciliationRunning, isFalse);
      final countAtDispose = fetchCalls;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(fetchCalls, countAtDispose);
    });

    test('14. Permanent RLS error (42501) stops active reconciliation immediately', () async {
      var fetchCalls = 0;
      final fakeStore = _FakeReconciliationStore(
        onFetch: () async {
          fetchCalls++;
          throw const PostgrestException(message: 'rls denied', code: '42501');
        },
        onUpdateState: (_, __) async {},
      );

      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: fakeStore,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async => null,
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
        activeReconciliationInterval: const Duration(milliseconds: 20),
      );

      coord.startActiveReconciliation();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(fetchCalls, 1);
      expect(coord.isActiveReconciliationRunning, isFalse);
      coord.dispose();
    });

    test('15. In-flight Call A fetch completing after dispose and Call B start applies 0 signals', () async {
      final fetchCompleter = Completer<List<MidCallSignalRecord>>();
      final appliedCallA = <String>[];
      final appliedCallB = <String>[];

      final storeA = _FakeReconciliationStore(
        onFetch: () => fetchCompleter.future,
        onUpdateState: (_, __) async {},
      );
      final coordA = MidCallSignalingCoordinator(
        callId: 'call-A',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: storeA,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, sdp, cid) async {
          appliedCallA.add('$cid:$sdp');
          return null;
        },
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );

      final inFlight = coordA.triggerRecovery(reason: 'active_reconciliation');
      // Call A ends and Call B starts while Call A's fetch is still in flight.
      coordA.dispose();

      final storeB = _FakeReconciliationStore(
        onFetch: () async => const <MidCallSignalRecord>[],
        onUpdateState: (_, __) async {},
      );
      final coordB = MidCallSignalingCoordinator(
        callId: 'call-B',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: storeB,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, sdp, cid) async {
          appliedCallB.add('$cid:$sdp');
          return null;
        },
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );

      // Complete Call A's stale fetch now.
      fetchCompleter.complete(<MidCallSignalRecord>[
        MidCallSignalRecord.fromJson(makeRow(
          id: 'sig-stale-A',
          callId: 'call-A',
          senderId: 'user-b',
          receiverId: 'user-a',
          payload: <String, dynamic>{'sdp': 'v=0-stale'},
        )),
      ]);
      final appliedCount = await inFlight;

      expect(appliedCount, 0);
      expect(appliedCallA, isEmpty);
      expect(appliedCallB, isEmpty);
      coordB.dispose();
    });

    test('16. Overlapping triggerRecovery calls execute only one fetch (single-flight)', () async {
      final fetchCompleter = Completer<List<MidCallSignalRecord>>();
      var fetchCalls = 0;

      final store = _FakeReconciliationStore(
        onFetch: () {
          fetchCalls++;
          return fetchCompleter.future;
        },
        onUpdateState: (_, __) async {},
      );
      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: store,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async => null,
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );

      final f1 = coord.triggerRecovery(reason: 'reconnect');
      final f2 = coord.triggerRecovery(reason: 'active_reconciliation');
      expect(fetchCalls, 1);

      fetchCompleter.complete(const <MidCallSignalRecord>[]);
      await Future.wait([f1, f2]);
      expect(fetchCalls, 1);
      coord.dispose();
    });
  });

  group('J-B-R53 Deterministic FakeAsync Timer Lifecycle Verification', () {
    test('T1. Timer cancellation after call termination (45s fake time, 0 post-dispose fetches)', () {
      fakeAsync((async) {
        var fetchCalls = 0;
        var appliedCount = 0;
        final store = _FakeReconciliationStore(
          onFetch: () async {
            fetchCalls++;
            return const <MidCallSignalRecord>[];
          },
          onUpdateState: (_, __) async {},
        );
        final coord = MidCallSignalingCoordinator(
          callId: 'call-A',
          localUserId: 'user-a',
          authorizedPeerIds: const {'user-b'},
          store: store,
          sendBroadcast: (_) async {},
          getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
          applyRemoteOffer: (_, __, ___) async {
            appliedCount++;
            return null;
          },
          applyRemoteAnswer: (_, __, ___) async {},
          onRemoteCameraStateChanged: (_, __, ___) {},
          clock: () => fixedNow,
        );

        coord.startActiveReconciliation();
        async.elapse(const Duration(seconds: 15));
        expect(fetchCalls, 1);

        coord.dispose();
        expect(coord.isActiveReconciliationRunning, isFalse);

        async.elapse(const Duration(seconds: 45));
        expect(fetchCalls, 1);
        expect(appliedCount, 0);
      });
    });

    test('T2. Session replacement isolation (Call A disposed + Call B runs 2 intervals)', () {
      fakeAsync((async) {
        final callAFetchCompleter = Completer<List<MidCallSignalRecord>>();
        var fetchA = 0;
        var fetchB = 0;
        final appliedA = <String>[];
        final appliedB = <String>[];

        final coordA = MidCallSignalingCoordinator(
          callId: 'call-A',
          localUserId: 'user-a',
          authorizedPeerIds: const {'user-b'},
          store: _FakeReconciliationStore(
            onFetch: () {
              fetchA++;
              return callAFetchCompleter.future;
            },
            onUpdateState: (_, __) async {},
          ),
          sendBroadcast: (_) async {},
          getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
          applyRemoteOffer: (_, sdp, cid) async {
            appliedA.add('$cid:$sdp');
            return null;
          },
          applyRemoteAnswer: (_, __, ___) async {},
          onRemoteCameraStateChanged: (_, __, ___) {},
          clock: () => fixedNow,
        );

        coordA.startActiveReconciliation();
        async.elapse(const Duration(seconds: 15));
        expect(fetchA, 1);

        // Session replaced: dispose Call A, start Call B.
        coordA.dispose();

        final coordB = MidCallSignalingCoordinator(
          callId: 'call-B',
          localUserId: 'user-a',
          authorizedPeerIds: const {'user-b'},
          store: _FakeReconciliationStore(
            onFetch: () async {
              fetchB++;
              return const <MidCallSignalRecord>[];
            },
            onUpdateState: (_, __) async {},
          ),
          sendBroadcast: (_) async {},
          getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
          applyRemoteOffer: (_, sdp, cid) async {
            appliedB.add('$cid:$sdp');
            return null;
          },
          applyRemoteAnswer: (_, __, ___) async {},
          onRemoteCameraStateChanged: (_, __, ___) {},
          clock: () => fixedNow,
        );
        coordB.startActiveReconciliation();

        // Complete stale Call A fetch after Call B is active.
        callAFetchCompleter.complete(<MidCallSignalRecord>[
          MidCallSignalRecord.fromJson(makeRow(
            id: 'sig-A-stale',
            callId: 'call-A',
            senderId: 'user-b',
            receiverId: 'user-a',
          )),
        ]);
        async.flushMicrotasks();

        // Advance 30s (two 15s intervals).
        async.elapse(const Duration(seconds: 30));

        expect(fetchA, 1);
        expect(appliedA, isEmpty);
        expect(appliedB, isEmpty);
        expect(fetchB, 2);

        coordB.dispose();
      });
    });

    test('T3. Idempotent start/stop/dispose and post-dispose start rejected', () {
      fakeAsync((async) {
        var fetchCalls = 0;
        final coord = MidCallSignalingCoordinator(
          callId: 'call-1',
          localUserId: 'user-a',
          authorizedPeerIds: const {'user-b'},
          store: _FakeReconciliationStore(
            onFetch: () async {
              fetchCalls++;
              return const <MidCallSignalRecord>[];
            },
            onUpdateState: (_, __) async {},
          ),
          sendBroadcast: (_) async {},
          getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
          applyRemoteOffer: (_, __, ___) async => null,
          applyRemoteAnswer: (_, __, ___) async {},
          onRemoteCameraStateChanged: (_, __, ___) {},
          clock: () => fixedNow,
        );

        coord.startActiveReconciliation();
        coord.startActiveReconciliation();
        coord.startActiveReconciliation();
        async.elapse(const Duration(seconds: 15));
        expect(fetchCalls, 1);

        coord.stopActiveReconciliation();
        coord.stopActiveReconciliation();
        coord.dispose();
        coord.dispose();
        coord.startActiveReconciliation();
        expect(coord.isActiveReconciliationRunning, isFalse);

        async.elapse(const Duration(seconds: 45));
        expect(fetchCalls, 1);
      });
    });

    test('T4. Permanent 42501 error stops active reconciliation across 45s fake time', () {
      fakeAsync((async) {
        var fetchCalls = 0;
        final coord = MidCallSignalingCoordinator(
          callId: 'call-1',
          localUserId: 'user-a',
          authorizedPeerIds: const {'user-b'},
          store: _FakeReconciliationStore(
            onFetch: () async {
              fetchCalls++;
              throw const PostgrestException(message: 'rls denied', code: '42501');
            },
            onUpdateState: (_, __) async {},
          ),
          sendBroadcast: (_) async {},
          getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
          applyRemoteOffer: (_, __, ___) async => null,
          applyRemoteAnswer: (_, __, ___) async {},
          onRemoteCameraStateChanged: (_, __, ___) {},
          clock: () => fixedNow,
        );

        coord.startActiveReconciliation();
        async.elapse(const Duration(seconds: 15));
        expect(fetchCalls, 1);
        expect(coord.isActiveReconciliationRunning, isFalse);

        async.elapse(const Duration(seconds: 45));
        expect(fetchCalls, 1);
        coord.dispose();
      });
    });

    test('T5. In-flight recovery completion after dispose never mutates PeerConnection or store state', () {
      fakeAsync((async) {
        final fetchCompleter = Completer<List<MidCallSignalRecord>>();
        var offerApplied = 0;
        var stateUpdated = 0;

        final coord = MidCallSignalingCoordinator(
          callId: 'call-1',
          localUserId: 'user-a',
          authorizedPeerIds: const {'user-b'},
          store: _FakeReconciliationStore(
            onFetch: () => fetchCompleter.future,
            onUpdateState: (_, __) async => stateUpdated++,
          ),
          sendBroadcast: (_) async {},
          getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
          applyRemoteOffer: (_, __, ___) async {
            offerApplied++;
            return 'v=0-answer';
          },
          applyRemoteAnswer: (_, __, ___) async {},
          onRemoteCameraStateChanged: (_, __, ___) {},
          clock: () => fixedNow,
        );

        coord.triggerRecovery(reason: 'active_reconciliation');
        coord.dispose();

        fetchCompleter.complete(<MidCallSignalRecord>[
          MidCallSignalRecord.fromJson(makeRow(
            id: 'sig-late',
            callId: 'call-1',
            senderId: 'user-b',
            receiverId: 'user-a',
          )),
        ]);
        async.flushMicrotasks();

        expect(offerApplied, 0);
        expect(stateUpdated, 0);
      });
    });
  });

  group('J-B-R55 Simulated PostgreSQL Trigger-Parity Verification', () {
    test('T1. Camera signal transitions pending -> processed via trigger-parity store', () async {
      final store = _SimulatedPgTriggerStore();
      final cam = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'cam-user-b-1',
        senderId: 'user-b',
        receiverId: 'user-a',
        type: MidCallSignalType.camera,
        payload: const <String, dynamic>{'is_video_on': true},
        version: 1,
      );
      bool? observedVideo;
      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: store,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async => null,
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, isOn, __) => observedVideo = isOn,
        clock: () => fixedNow,
      );

      final outcome = await coord.handleIncomingSignal(cam);
      expect(outcome, SignalProcessOutcome.applied);
      expect(observedVideo, isTrue);
      expect(store.stateOf(cam.id), MidCallSignalState.processed);
      expect(
        await store.fetchPendingSignals(callId: 'call-1', receiverId: 'user-a'),
        isEmpty,
      );
      coord.dispose();
    });

    test('T2. Stale Offer transitions pending -> processed without applying stale SDP', () async {
      final store = _SimulatedPgTriggerStore();
      var appliedSdpCount = 0;
      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: store,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async {
          appliedSdpCount++;
          return 'v=0-answer';
        },
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );

      final offerV2 = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'neg-2',
        senderId: 'user-b',
        receiverId: 'user-a',
        type: MidCallSignalType.offer,
        payload: const <String, dynamic>{'sdp': 'v=0-offer-2'},
        version: 2,
      );
      expect(await coord.handleIncomingSignal(offerV2), SignalProcessOutcome.applied);
      expect(appliedSdpCount, 1);
      expect(store.stateOf(offerV2.id), MidCallSignalState.processed);

      final staleOfferV1 = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'neg-1',
        senderId: 'user-b',
        receiverId: 'user-a',
        type: MidCallSignalType.offer,
        payload: const <String, dynamic>{'sdp': 'v=0-offer-1'},
        version: 1,
      );
      final staleOutcome = await coord.handleIncomingSignal(staleOfferV1);
      expect(staleOutcome, SignalProcessOutcome.staleIgnored);
      expect(appliedSdpCount, 1);
      expect(store.stateOf(staleOfferV1.id), MidCallSignalState.processed);
      coord.dispose();
    });

    test('T3. Failed older offer superseded by newer offer transitions failed -> processed', () async {
      final store = _SimulatedPgTriggerStore();
      var shouldFailOffer = true;
      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: store,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async {
          if (shouldFailOffer) throw Exception('transient sdp error');
          return 'v=0-answer';
        },
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );

      final offerV1 = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'neg-1',
        senderId: 'user-b',
        receiverId: 'user-a',
        type: MidCallSignalType.offer,
        payload: const <String, dynamic>{'sdp': 'v=0-offer-1'},
        version: 1,
      );
      expect(await coord.handleIncomingSignal(offerV1), SignalProcessOutcome.applyFailed);
      expect(store.stateOf(offerV1.id), MidCallSignalState.failed);

      shouldFailOffer = false;
      final offerV2 = await store.persistSignal(
        callId: 'call-1',
        negotiationId: 'neg-2',
        senderId: 'user-b',
        receiverId: 'user-a',
        type: MidCallSignalType.offer,
        payload: const <String, dynamic>{'sdp': 'v=0-offer-2'},
        version: 2,
      );
      expect(await coord.handleIncomingSignal(offerV2), SignalProcessOutcome.applied);
      expect(store.stateOf(offerV2.id), MidCallSignalState.processed);

      // Recovery fetches remaining failed offerV1 and marks it processed (staleIgnored).
      await coord.triggerRecovery(reason: 'active_reconciliation');
      expect(store.stateOf(offerV1.id), MidCallSignalState.processed);
      expect(
        await store.fetchPendingSignals(callId: 'call-1', receiverId: 'user-a'),
        isEmpty,
      );
      coord.dispose();
    });

    test('T4 & T5 & T6. Complete trigger-parity state transition matrix & terminal-state protection', () async {
      Future<bool> canTransition(
        MidCallSignalState from,
        MidCallSignalState to,
      ) async {
        final store = _SimulatedPgTriggerStore();
        final id = store.seedWithState(from);
        try {
          await store.updateSignalState(signalId: id, state: to);
          return true;
        } on PostgrestException catch (e) {
          expect(e.code, 'P0001');
          return false;
        }
      }

      // From pending
      expect(await canTransition(MidCallSignalState.pending, MidCallSignalState.processing), isTrue);
      expect(await canTransition(MidCallSignalState.pending, MidCallSignalState.processed), isTrue);
      expect(await canTransition(MidCallSignalState.pending, MidCallSignalState.failed), isTrue);
      expect(await canTransition(MidCallSignalState.pending, MidCallSignalState.expired), isTrue);
      expect(await canTransition(MidCallSignalState.pending, MidCallSignalState.pending), isFalse);

      // From processing
      expect(await canTransition(MidCallSignalState.processing, MidCallSignalState.processed), isTrue);
      expect(await canTransition(MidCallSignalState.processing, MidCallSignalState.failed), isTrue);
      expect(await canTransition(MidCallSignalState.processing, MidCallSignalState.expired), isTrue);
      expect(await canTransition(MidCallSignalState.processing, MidCallSignalState.pending), isFalse);

      // From failed
      expect(await canTransition(MidCallSignalState.failed, MidCallSignalState.processing), isTrue);
      expect(await canTransition(MidCallSignalState.failed, MidCallSignalState.processed), isTrue);
      expect(await canTransition(MidCallSignalState.failed, MidCallSignalState.expired), isTrue);
      expect(await canTransition(MidCallSignalState.failed, MidCallSignalState.pending), isFalse);

      // Terminal states: processed & expired
      for (final terminal in [MidCallSignalState.processed, MidCallSignalState.expired]) {
        for (final target in MidCallSignalState.values) {
          expect(await canTransition(terminal, target), isFalse);
        }
      }
    });

    test('T7. Trigger error in updateSignalState is classified as permanent and does not crash coordinator', () async {
      final rejectingStore = _FakeReconciliationStore(
        onFetch: () async => const <MidCallSignalRecord>[],
        onUpdateState: (_, __) async {
          throw const PostgrestException(
            message: 'Invalid state transition from pending to processed',
            code: 'P0001',
          );
        },
      );
      expect(
        classifyMidCallPersistError(
          const PostgrestException(message: 'trigger error', code: 'P0001'),
        ),
        MidCallPersistErrorKind.permanentDatabaseOrAuth,
      );

      final coord = MidCallSignalingCoordinator(
        callId: 'call-1',
        localUserId: 'user-a',
        authorizedPeerIds: const {'user-b'},
        store: rejectingStore,
        sendBroadcast: (_) async {},
        getSignalingState: (_) => webrtc.RTCSignalingState.RTCSignalingStateStable,
        applyRemoteOffer: (_, __, ___) async => null,
        applyRemoteAnswer: (_, __, ___) async {},
        onRemoteCameraStateChanged: (_, __, ___) {},
        clock: () => fixedNow,
      );

      final cam = MidCallSignalRecord.fromJson(makeRow(
        id: 'sig-cam-err',
        callId: 'call-1',
        negotiationId: 'cam-1',
        senderId: 'user-b',
        receiverId: 'user-a',
        messageType: 'camera',
        payload: const <String, dynamic>{'is_video_on': true},
      ));
      // Coordinator remains resilient while logging diagnostic metadata.
      expect(await coord.handleIncomingSignal(cam), SignalProcessOutcome.applied);
      coord.dispose();
    });
  });
}

/// Simulated PostgreSQL trigger-parity store faithful to
/// `guard_call_signaling_events_update()` in `20261202063000_add_call_signaling_recovery.sql`.
/// NOTE: This is simulated trigger parity (not live PostgreSQL execution).
class _SimulatedPgTriggerStore implements MidCallSignalStore {
  final Map<String, MidCallSignalRecord> _rows = <String, MidCallSignalRecord>{};
  int _seq = 0;

  MidCallSignalState? stateOf(String id) => _rows[id]?.state;

  String seedWithState(MidCallSignalState state) {
    final id = 'seed-${++_seq}';
    final now = DateTime.utc(2026, 12, 3, 4, 0, 0);
    _rows[id] = MidCallSignalRecord(
      id: id,
      callId: 'call-1',
      negotiationId: 'neg-$_seq',
      senderId: 'user-b',
      receiverId: 'user-a',
      type: MidCallSignalType.offer,
      payload: const <String, dynamic>{'sdp': 'v=0'},
      state: state,
      version: _seq,
      createdAt: now,
      expiresAt: now.add(const Duration(seconds: 90)),
    );
    return id;
  }

  @override
  Future<MidCallSignalRecord> persistSignal({
    required String callId,
    required String negotiationId,
    required String senderId,
    required String receiverId,
    required MidCallSignalType type,
    required Map<String, dynamic> payload,
    required int version,
    Duration ttl = const Duration(seconds: 90),
  }) async {
    final id = 'sig-${++_seq}';
    final now = DateTime.utc(2026, 12, 3, 4, 0, 0);
    final record = MidCallSignalRecord(
      id: id,
      callId: callId,
      negotiationId: negotiationId,
      senderId: senderId,
      receiverId: receiverId,
      type: type,
      payload: payload,
      state: MidCallSignalState.pending,
      version: version,
      createdAt: now,
      expiresAt: now.add(ttl),
    );
    _rows[id] = record;
    return record;
  }

  @override
  Future<List<MidCallSignalRecord>> fetchPendingSignals({
    required String callId,
    required String receiverId,
  }) async {
    return _rows.values
        .where((r) =>
            r.callId == callId &&
            r.receiverId == receiverId &&
            (r.state == MidCallSignalState.pending ||
                r.state == MidCallSignalState.failed))
        .toList();
  }

  @override
  Future<void> updateSignalState({
    required String signalId,
    required MidCallSignalState state,
  }) async {
    final old = _rows[signalId];
    if (old == null) return;

    // Faithful replica of guard_call_signaling_events_update() in SQL:
    if (old.state == MidCallSignalState.processed ||
        old.state == MidCallSignalState.expired) {
      throw PostgrestException(
        message: 'Cannot transition call_signaling_events from terminal state ${old.state.name} to ${state.name}',
        code: 'P0001',
      );
    }
    if (old.state == MidCallSignalState.pending &&
        state != MidCallSignalState.processing &&
        state != MidCallSignalState.processed &&
        state != MidCallSignalState.failed &&
        state != MidCallSignalState.expired) {
      throw PostgrestException(
        message: 'Invalid state transition from pending to ${state.name}',
        code: 'P0001',
      );
    }
    if (old.state == MidCallSignalState.processing &&
        state != MidCallSignalState.processed &&
        state != MidCallSignalState.failed &&
        state != MidCallSignalState.expired) {
      throw PostgrestException(
        message: 'Invalid state transition from processing to ${state.name}',
        code: 'P0001',
      );
    }
    if (old.state == MidCallSignalState.failed &&
        state != MidCallSignalState.processing &&
        state != MidCallSignalState.processed &&
        state != MidCallSignalState.expired) {
      throw PostgrestException(
        message: 'Invalid state transition from failed to ${state.name}',
        code: 'P0001',
      );
    }

    _rows[signalId] = old.copyWith(state: state);
  }
}

class _FakeReconciliationStore implements MidCallSignalStore {
  _FakeReconciliationStore({
    required this.onFetch,
    required this.onUpdateState,
  });

  final Future<List<MidCallSignalRecord>> Function() onFetch;
  final Future<void> Function(String signalId, MidCallSignalState state)
      onUpdateState;

  @override
  Future<List<MidCallSignalRecord>> fetchPendingSignals({
    required String callId,
    required String receiverId,
  }) =>
      onFetch();

  @override
  Future<MidCallSignalRecord> persistSignal({
    required String callId,
    required String negotiationId,
    required String senderId,
    required String receiverId,
    required MidCallSignalType type,
    required Map<String, dynamic> payload,
    required int version,
    Duration ttl = const Duration(seconds: 90),
  }) =>
      throw UnimplementedError();

  @override
  Future<void> updateSignalState({
    required String signalId,
    required MidCallSignalState state,
  }) =>
      onUpdateState(signalId, state);
}
