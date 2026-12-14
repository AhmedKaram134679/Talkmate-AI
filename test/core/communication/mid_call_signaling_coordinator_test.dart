import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/communication/mid_call_signaling_coordinator.dart';

class _InMemorySignalStore implements MidCallSignalStore {
  final List<MidCallSignalRecord> records = <MidCallSignalRecord>[];
  int _seq = 0;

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
    final now = DateTime.now().toUtc();
    final rec = MidCallSignalRecord(
      id: 'sig-${++_seq}',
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
    records.add(rec);
    return rec;
  }

  @override
  Future<List<MidCallSignalRecord>> fetchPendingSignals({
    required String callId,
    required String receiverId,
  }) async {
    return records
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
    final idx = records.indexWhere((r) => r.id == signalId);
    if (idx != -1) {
      records[idx] = records[idx].copyWith(state: state);
    }
  }
}

void main() {
  const callId = 'e656130b-a8ce-4e23-bd87-01ed92a8b4a8';
  const winUser = '20f672ea-ebc9-49d1-9a8a-acd4fa703b7c';
  const andUser = '2ae1af25-46ff-417d-b5a0-449bbbc0c1c5';

  test('persists offer and recovers durably when Realtime Broadcast fails',
      () async {
    final store = _InMemorySignalStore();
    var winState = webrtc.RTCSignalingState.RTCSignalingStateStable;
    var andState = webrtc.RTCSignalingState.RTCSignalingStateStable;
    int offersAppliedOnAnd = 0;
    int answersAppliedOnWin = 0;

    final winCoord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: winUser,
      authorizedPeerIds: const {andUser},
      store: store,
      sendBroadcast: (_) async => throw Exception('realtime_down'),
      getSignalingState: (_) => winState,
      applyRemoteOffer: (_, __, ___) async => null,
      applyRemoteAnswer: (_, __, ___) async {
        answersAppliedOnWin++;
        winState = webrtc.RTCSignalingState.RTCSignalingStateStable;
      },
      onRemoteCameraStateChanged: (_, __, ___) {},
    );

    final andCoord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: andUser,
      authorizedPeerIds: const {winUser},
      store: store,
      sendBroadcast: (_) async => throw Exception('realtime_down'),
      getSignalingState: (_) => andState,
      applyRemoteOffer: (_, sdp, cid) async {
        offersAppliedOnAnd++;
        andState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        return 'v=0\r\nanswer-sdp';
      },
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (_, __, ___) {},
    );

    // Windows dispatches offer while Realtime is down.
    winState = webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
    final persistedOffer = await winCoord.dispatchOffer(
      receiverId: andUser,
      negotiationId: 'neg-001',
      sdp: 'v=0\r\noffer-sdp',
    );
    expect(persistedOffer, isNotNull);
    expect(store.records.length, 1);

    // Android recovers durably via DB fallback.
    final recoveredOnAnd = await andCoord.triggerRecovery(reason: 'reconnect');
    expect(recoveredOnAnd, 1);
    expect(offersAppliedOnAnd, 1);
    expect(store.records.first.state, MidCallSignalState.processed);

    // Windows recovers the persisted answer durably and returns to Stable.
    final recoveredOnWin = await winCoord.triggerRecovery(reason: 'reconnect');
    expect(recoveredOnWin, 1);
    expect(answersAppliedOnWin, 1);
    expect(winState, webrtc.RTCSignalingState.RTCSignalingStateStable);
    expect(winCoord.outstandingOfferForPeer(andUser), isNull);

    // Duplicate delivery of the same offer is idempotently ignored.
    final dupOutcome = await andCoord.handleIncomingSignal(persistedOffer!);
    expect(dupOutcome, SignalProcessOutcome.duplicateIgnored);
    expect(offersAppliedOnAnd, 1);

    winCoord.dispose();
    andCoord.dispose();
  });

  test('failed setRemoteDescription marks signal failed (never processed)',
      () async {
    final store = _InMemorySignalStore();
    final rec = await store.persistSignal(
      callId: callId,
      negotiationId: 'neg-fail',
      senderId: winUser,
      receiverId: andUser,
      type: MidCallSignalType.offer,
      payload: const {'sdp': 'v=0\r\nbad'},
      version: 1,
    );

    final andCoord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: andUser,
      authorizedPeerIds: const {winUser},
      store: store,
      sendBroadcast: (_) async {},
      getSignalingState: (_) =>
          webrtc.RTCSignalingState.RTCSignalingStateStable,
      applyRemoteOffer: (_, __, ___) async => throw StateError('sdp_error'),
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (_, __, ___) {},
    );

    final outcome = await andCoord.handleIncomingSignal(rec);
    expect(outcome, SignalProcessOutcome.applyFailed);
    expect(store.records.first.state, MidCallSignalState.failed);
    andCoord.dispose();
  });

  test('handles glare, unmatched answer, expired, and unauthorized signals',
      () async {
    final store = _InMemorySignalStore();
    final now = DateTime.now().toUtc();

    final coord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: winUser, // lexicographically smaller than andUser => polite
      authorizedPeerIds: const {andUser},
      store: store,
      sendBroadcast: (_) async {},
      getSignalingState: (_) =>
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer,
      applyRemoteOffer: (_, __, ___) async => 'ans',
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (_, __, ___) {},
      clock: () => now,
    );

    // Glare: polite peer defers colliding offer.
    final glareOffer = MidCallSignalRecord(
      id: 'g1',
      callId: callId,
      negotiationId: 'neg-glare',
      senderId: andUser,
      receiverId: winUser,
      type: MidCallSignalType.offer,
      payload: const {'sdp': 'v=0'},
      state: MidCallSignalState.pending,
      version: 1,
      createdAt: now,
      expiresAt: now.add(const Duration(seconds: 60)),
    );
    expect(await coord.handleIncomingSignal(glareOffer),
        SignalProcessOutcome.glareDeferred);

    // Unmatched answer ignored.
    final unmatchedAns = MidCallSignalRecord(
      id: 'a1',
      callId: callId,
      negotiationId: 'neg-unknown',
      senderId: andUser,
      receiverId: winUser,
      type: MidCallSignalType.answer,
      payload: const {'sdp': 'v=0'},
      state: MidCallSignalState.pending,
      version: 1,
      createdAt: now,
      expiresAt: now.add(const Duration(seconds: 60)),
    );
    expect(await coord.handleIncomingSignal(unmatchedAns),
        SignalProcessOutcome.unmatchedAnswerIgnored);

    // Expired signal ignored.
    final expired = MidCallSignalRecord(
      id: 'e1',
      callId: callId,
      negotiationId: 'neg-exp',
      senderId: andUser,
      receiverId: winUser,
      type: MidCallSignalType.offer,
      payload: const {'sdp': 'v=0'},
      state: MidCallSignalState.pending,
      version: 1,
      createdAt: now.subtract(const Duration(minutes: 5)),
      expiresAt: now.subtract(const Duration(minutes: 1)),
    );
    expect(await coord.handleIncomingSignal(expired),
        SignalProcessOutcome.expiredIgnored);

    // Unauthorized sender rejected.
    final unauth = MidCallSignalRecord(
      id: 'u1',
      callId: callId,
      negotiationId: 'neg-unauth',
      senderId: 'intruder-user',
      receiverId: winUser,
      type: MidCallSignalType.camera,
      payload: const {'is_video_on': true},
      state: MidCallSignalState.pending,
      version: 1,
      createdAt: now,
      expiresAt: now.add(const Duration(seconds: 60)),
    );
    expect(await coord.handleIncomingSignal(unauth),
        SignalProcessOutcome.unauthorizedIgnored);

    // After dispose, incoming signals are ignored.
    coord.dispose();
    expect(await coord.handleIncomingSignal(glareOffer),
        SignalProcessOutcome.callEndedIgnored);
  });

  test('camera state persists durably, skips duplicates, and rejects out-of-order',
      () async {
    final store = _InMemorySignalStore();
    bool? remoteCam;
    int? remoteCamVer;

    final sender = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: winUser,
      authorizedPeerIds: const {andUser},
      store: store,
      sendBroadcast: (_) async => throw Exception('realtime_down'),
      getSignalingState: (_) =>
          webrtc.RTCSignalingState.RTCSignalingStateStable,
      applyRemoteOffer: (_, __, ___) async => null,
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (_, __, ___) {},
    );

    final receiver = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: andUser,
      authorizedPeerIds: const {winUser},
      store: store,
      sendBroadcast: (_) async {},
      getSignalingState: (_) =>
          webrtc.RTCSignalingState.RTCSignalingStateStable,
      applyRemoteOffer: (_, __, ___) async => null,
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (_, isOn, v) {
        remoteCam = isOn;
        remoteCamVer = v;
      },
    );

    // Publish true, duplicate true (skipped), then false.
    final c1 = await sender.publishCameraState(receiverId: andUser, isVideoOn: true);
    final cDup = await sender.publishCameraState(receiverId: andUser, isVideoOn: true);
    final c2 = await sender.publishCameraState(receiverId: andUser, isVideoOn: false);
    expect(c1, isNotNull);
    expect(cDup, isNull);
    expect(c2, isNotNull);
    expect(c2!.version, 2);

    // Apply v2 first, then out-of-order v1 must be rejected as stale.
    expect(await receiver.handleIncomingSignal(c2), SignalProcessOutcome.applied);
    expect(remoteCam, isFalse);
    expect(remoteCamVer, 2);

    expect(await receiver.handleIncomingSignal(c1!), SignalProcessOutcome.staleIgnored);
    expect(remoteCam, isFalse);
    expect(remoteCamVer, 2);

    sender.dispose();
    receiver.dispose();
  });

  test('impolite peer ignores glare offer, single-flight recovery & timer cancel',
      () async {
    final store = _InMemorySignalStore();
    final now = DateTime.now().toUtc();
    int applyCount = 0;

    // andUser > winUser lexicographically => andUser is impolite
    final impoliteCoord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: andUser,
      authorizedPeerIds: const {winUser},
      store: store,
      sendBroadcast: (_) async {},
      getSignalingState: (_) =>
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer,
      applyRemoteOffer: (_, __, ___) async {
        applyCount++;
        return 'ans';
      },
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (_, __, ___) {},
      clock: () => now,
      maxRecoveryAttempts: 3,
      baseBackoff: const Duration(milliseconds: 50),
    );

    final glareOffer = MidCallSignalRecord(
      id: 'g-imp',
      callId: callId,
      negotiationId: 'neg-imp',
      senderId: winUser,
      receiverId: andUser,
      type: MidCallSignalType.offer,
      payload: const {'sdp': 'v=0'},
      state: MidCallSignalState.pending,
      version: 1,
      createdAt: now,
      expiresAt: now.add(const Duration(seconds: 60)),
    );
    expect(await impoliteCoord.handleIncomingSignal(glareOffer),
        SignalProcessOutcome.glareIgnored);
    expect(applyCount, 0);

    // Concurrent triggerRecovery calls remain single-flight.
    final results = await Future.wait<int>(<Future<int>>[
      impoliteCoord.triggerRecovery(reason: 't1'),
      impoliteCoord.triggerRecovery(reason: 't2'),
    ]);
    expect(results, <int>[0, 0]);

    // Bounded backoff schedules once and dispose() cancels cleanly.
    impoliteCoord.scheduleBoundedRecovery(reason: 'realtime_failed');
    expect(impoliteCoord.recoveryAttemptCount, 1);
    impoliteCoord.dispose();
    expect(impoliteCoord.isDisposed, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(impoliteCoord.recoveryAttemptCount, 1);
  });
}
