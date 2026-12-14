import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/communication/mid_call_signaling_coordinator.dart';

/// Controlled fake durable store mirroring `public.call_signaling_events`
/// including immutable-column and state-machine transition enforcement.
class _StateMachineFakeStore implements MidCallSignalStore {
  final List<MidCallSignalRecord> rows = <MidCallSignalRecord>[];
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
      id: 'row-${++_seq}',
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
    rows.add(rec);
    return rec;
  }

  @override
  Future<List<MidCallSignalRecord>> fetchPendingSignals({
    required String callId,
    required String receiverId,
  }) async {
    return rows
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
    final idx = rows.indexWhere((r) => r.id == signalId);
    if (idx == -1) return;
    final oldState = rows[idx].state;
    // Mirror `guard_call_signaling_events_update()` terminal-state rules.
    if (oldState == MidCallSignalState.processed ||
        oldState == MidCallSignalState.expired) {
      throw StateError('Cannot transition from terminal state $oldState');
    }
    rows[idx] = rows[idx].copyWith(state: state);
  }
}

void main() {
  const callId = 'e656130b-a8ce-4e23-bd87-01ed92a8b4a8';
  const winUid = '20f672ea-ebc9-49d1-9a8a-acd4fa703b7c';
  const andUid = '2ae1af25-46ff-417d-b5a0-449bbbc0c1c5';

  test('end-to-end two-peer Offer/Answer + camera recovery across Realtime outage',
      () async {
    final store = _StateMachineFakeStore();
    var winSigState = webrtc.RTCSignalingState.RTCSignalingStateStable;
    var andSigState = webrtc.RTCSignalingState.RTCSignalingStateStable;
    bool? andObservedWinCam;
    int andObservedWinCamVer = 0;
    final List<String> broadcastLog = <String>[];

    final winCoord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: winUid,
      authorizedPeerIds: {andUid},
      store: store,
      sendBroadcast: (rec) async {
        broadcastLog.add('win->${rec.type.name}:v${rec.version}');
        throw Exception('realtime_subscription_failed');
      },
      getSignalingState: (_) => winSigState,
      applyRemoteOffer: (_, __, ___) async => null,
      applyRemoteAnswer: (peerId, sdp, cid) async {
        expect(peerId, andUid);
        expect(sdp, 'v=0\r\nandroid-answer');
        expect(cid, 'neg-win-cam-1');
        winSigState = webrtc.RTCSignalingState.RTCSignalingStateStable;
      },
      onRemoteCameraStateChanged: (_, __, ___) {},
    );

    final andCoord = MidCallSignalingCoordinator(
      callId: callId,
      localUserId: andUid,
      authorizedPeerIds: {winUid},
      store: store,
      sendBroadcast: (rec) async {
        broadcastLog.add('and->${rec.type.name}:v${rec.version}');
        throw Exception('realtime_subscription_failed');
      },
      getSignalingState: (_) => andSigState,
      applyRemoteOffer: (peerId, sdp, cid) async {
        expect(peerId, winUid);
        expect(sdp, 'v=0\r\nwindows-offer');
        expect(cid, 'neg-win-cam-1');
        andSigState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        return 'v=0\r\nandroid-answer';
      },
      applyRemoteAnswer: (_, __, ___) async {},
      onRemoteCameraStateChanged: (peerId, isVideoOn, version) {
        expect(peerId, winUid);
        andObservedWinCam = isVideoOn;
        andObservedWinCamVer = version;
      },
    );

    // 1. Windows enables camera & dispatches offer + camera state while Realtime is down.
    winSigState = webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
    await winCoord.dispatchOffer(
      receiverId: andUid,
      negotiationId: 'neg-win-cam-1',
      sdp: 'v=0\r\nwindows-offer',
    );
    await winCoord.publishCameraState(receiverId: andUid, isVideoOn: true);
    expect(broadcastLog, contains('win->offer:v1'));
    expect(broadcastLog, contains('win->camera:v1'));

    // 2. Android Realtime reconnect triggers recovery -> applies offer, persists answer, recovers camera.
    final andApplied = await andCoord.triggerRecovery(reason: 'realtime_reconnected');
    expect(andApplied, 2);
    expect(andObservedWinCam, isTrue);
    expect(andObservedWinCamVer, 1);

    // 3. Windows Realtime reconnect triggers recovery -> applies durable answer & returns to Stable.
    final winApplied = await winCoord.triggerRecovery(reason: 'realtime_reconnected');
    expect(winApplied, 1);
    expect(winSigState, webrtc.RTCSignalingState.RTCSignalingStateStable);
    expect(winCoord.outstandingOfferForPeer(andUid), isNull);

    // 4. All 3 durable rows (offer, camera, answer) reached terminal `processed`.
    expect(store.rows.length, 3);
    expect(store.rows.every((r) => r.state == MidCallSignalState.processed), isTrue);

    // 5. Disposal blocks any subsequent state updates.
    winCoord.dispose();
    andCoord.dispose();
    expect(await andCoord.triggerRecovery(reason: 'after_dispose'), 0);
  });
}
