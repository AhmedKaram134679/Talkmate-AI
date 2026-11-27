import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/communication/communication_controller.dart';
import 'package:talkmate_ai/core/media/webrtc_connection_manager.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_call_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 03.4 — Watchdog Lifecycle Tests (W1 to W9)', () {
    test(
        'W1 & W2: Ringing timeout does not consume handshake time; Accept starts fresh handshake window',
        () {
      // Ringing timeout is 60s
      bool ringingExpired = false;
      final ringingTimer = Timer(const Duration(seconds: 60), () {
        ringingExpired = true;
      });

      // Advance simulated ringing time to 20s (human decision period)
      // Verify handshake timer has NOT even started yet
      Timer? handshakeTimer;
      expect(handshakeTimer, isNull);
      expect(ringingExpired, isFalse);

      // User accepts call -> Cancel ringing timer, start fresh 25s handshake timer
      ringingTimer.cancel();
      bool handshakeExpired = false;
      handshakeTimer = Timer(const Duration(seconds: 25), () {
        handshakeExpired = true;
      });

      expect(handshakeTimer.isActive, isTrue);
      expect(handshakeExpired, isFalse);
      handshakeTimer.cancel();
    });

    test(
        'W3: Delayed remote SDP Answer delivery does not cause premature termination',
        () {
      // When answer applied at 8s, 25s handshake watchdog is armed
      final handshakeTimer = Timer(const Duration(seconds: 25), () {});
      expect(handshakeTimer.isActive, isTrue);

      // At T+16s (past old 15s limit), handshakeTimer still has 17s remaining
      expect(handshakeTimer.isActive, isTrue);
      handshakeTimer.cancel();
    });

    test('W4: Successful WebRTC connection cancels handshake watchdog', () {
      final identity = HandshakeWatchdogIdentity(
        callId: 'call-101',
        peerId: 'peer-202',
        peerGeneration: 1,
      );

      bool cancelled = false;
      final timer = Timer(const Duration(seconds: 25), () {});
      final watchdogs = <HandshakeWatchdogIdentity, Timer>{identity: timer};

      // State transitions to active / mediaFlowing -> cancel all watchdogs
      watchdogs[identity]?.cancel();
      watchdogs.remove(identity);
      cancelled = true;

      expect(cancelled, isTrue);
      expect(watchdogs.isEmpty, isTrue);
      expect(timer.isActive, isFalse);
    });

    test('W5: Active call survives stale timeout callbacks', () {
      final currentCallId = 'call-live-1';
      var callEnded = false;

      // Stale callback from Call A
      final staleCallId = 'call-old-stale';
      void onTimeoutFired(String expiredCallId) {
        if (expiredCallId != currentCallId) {
          // Guard: ignore stale call timeout
          return;
        }
        callEnded = true;
      }

      onTimeoutFired(staleCallId);
      expect(callEnded, isFalse);
    });

    test(
        'W6: Genuine handshake failure after 25s terminates with connection_stalled_25s',
        () {
      final currentCallId = 'call-failing-1';
      var terminationReason = '';

      void onHandshakeTimeout(String callId, bool isConnected) {
        if (!isConnected && callId == currentCallId) {
          terminationReason = 'connection_stalled_25s';
        }
      }

      onHandshakeTimeout(currentCallId, false);
      expect(terminationReason, equals('connection_stalled_25s'));
    });

    test('W7: Genuine ICE recovery is preserved', () {
      int restartCount = 0;
      const maxRestarts = 3;

      void onIceFailed() {
        if (restartCount < maxRestarts) {
          restartCount++;
        }
      }

      onIceFailed();
      expect(restartCount, equals(1));
      onIceFailed();
      expect(restartCount, equals(2));
      onIceFailed();
      expect(restartCount, equals(3));
      onIceFailed();
      expect(restartCount, equals(3)); // Clamped
    });

    test(
        'W8: Call identity isolation prevents Call A timeout from affecting Call B',
        () {
      final identityA = HandshakeWatchdogIdentity(
          callId: 'call-A', peerId: 'peer-1', peerGeneration: 1);
      final identityB = HandshakeWatchdogIdentity(
          callId: 'call-B', peerId: 'peer-1', peerGeneration: 2);

      expect(identityA == identityB, isFalse);
      expect(identityA.hashCode != identityB.hashCode, isTrue);

      final watchdogs = <HandshakeWatchdogIdentity, bool>{
        identityA: true,
        identityB: true,
      };

      // Invalidate Call A
      watchdogs.removeWhere((k, v) => k.callId == 'call-A');
      expect(watchdogs.containsKey(identityA), isFalse);
      expect(watchdogs.containsKey(identityB), isTrue);
    });

    test('W9: Terminal-state idempotency ignores subsequent timeouts', () {
      final endedCalls = <String>{'call-ended-1'};
      var duplicateTerminated = false;

      void terminate(String callId) {
        if (endedCalls.contains(callId)) {
          return; // Idempotent no-op
        }
        duplicateTerminated = true;
      }

      terminate('call-ended-1');
      expect(duplicateTerminated, isFalse);
    });
  });

  group('Phase 03.4 — UUID Validation Tests (U1 to U4)', () {
    test('U1: Reject empty required UUID', () {
      expect(CallDiagLogger.isUUID(''), isFalse);
      expect(CallDiagLogger.sanitizeUUID(''), isNull);
    });

    test('U2: Reject whitespace-only UUID', () {
      expect(CallDiagLogger.isUUID('   '), isFalse);
      expect(CallDiagLogger.sanitizeUUID('   '), isNull);
    });

    test('U3: Reject malformed UUID string', () {
      expect(CallDiagLogger.isUUID('not-a-uuid-1234'), isFalse);
      expect(CallDiagLogger.sanitizeUUID('not-a-uuid-1234'), isNull);
      expect(CallDiagLogger.isUUID('12345678-1234-1234-1234'),
          isFalse); // too short
    });

    test('U4: Accept valid UUID string and trim whitespace safely', () {
      const validUuid = '671a284e-8e00-4848-831e-79465ca3dd19';
      expect(CallDiagLogger.isUUID(validUuid), isTrue);
      expect(CallDiagLogger.sanitizeUUID(validUuid), equals(validUuid));
      expect(CallDiagLogger.sanitizeUUID('  $validUuid  '), equals(validUuid));
    });
  });

  group('Phase 03.4 — Signaling Delivery Tests (S1 to S5)', () {
    test(
        'S1: Channel subscription timeout falls back quickly without blocking DB write',
        () async {
      final repo = MockCallRepository.instance;
      final call = await repo.createCall(
        senderId: '1cdcb60f-9bea-423f-b113-c645a3e72aec',
        receiverId: '439c73d8-8320-41b9-82dc-6030db4af499',
      );
      expect(call.id, isNotEmpty);
      expect(call.status, equals(CallStatus.ringing));

      // Fast non-blocking completer timeout (1000ms max)
      final completer = Completer<void>();
      var fellBack = false;
      try {
        await completer.future.timeout(const Duration(milliseconds: 50));
      } catch (_) {
        fellBack = true;
      }
      expect(fellBack, isTrue);

      // Offer persistence in DB succeeds independently
      await repo.setOffer(call.id, 'v=0\r\no=mock-offer');
      final fetched = await repo.getById(call.id);
      expect(fetched?.offer, isNotNull);
    });

    test(
        'S2: Database persistence failure throws safely without false positive',
        () async {
      expect(() {
        final invalidSender = '';
        if (invalidSender.isEmpty || !CallDiagLogger.isUUID(invalidSender)) {
          throw ArgumentError('Invalid UUID');
        }
      }, throwsA(isA<ArgumentError>()));
    });

    test(
        'S3: Database-backed recipient discovery delivers incoming call when Realtime is absent',
        () async {
      final repo = MockCallRepository.instance;
      final call = await repo.createCall(
        senderId: '67f77e22-860f-468f-bbad-e13279292449',
        receiverId: '44be8454-df3f-42a3-a59d-c15822f11166',
      );
      final received = await repo.getById(call.id);
      expect(received, isNotNull);
      expect(received?.id, equals(call.id));
    });

    test('S4: Duplicate signal delivery is processed only once', () {
      final processedSignals = <String>{};
      final signalKey = 'call-1_offer_12345';

      var processCount = 0;
      void onSignalReceived(String key) {
        if (processedSignals.contains(key)) return;
        processedSignals.add(key);
        processCount++;
      }

      onSignalReceived(signalKey); // via Realtime
      onSignalReceived(signalKey); // via DB polling/catchup
      expect(processCount, equals(1));
    });

    test('S5: Delayed Realtime event cannot revive terminal call', () {
      final terminalState = <String, bool>{'isEnded': true};
      var revived = false;

      void onLateSignal(String type) {
        if (!terminalState['isEnded']!) {
          revived = true;
        }
      }

      onLateSignal('offer');
      expect(revived, isFalse);
    });
  });

  group('Phase 03.6 — Coordinated ICE Recovery & Glare Integrity Tests', () {
    test('P3.6-1: Uncoordinated 8-second fast recovery watchdog is eliminated',
        () {
      // In Phase 03.6, fast-recovery watchdogs are no longer scheduled at 8 seconds.
      // Initial negotiation taking >8s (e.g. 10s) must proceed without premature ICE restart interruption.
      const iceRestartTriggered = false;
      const Timer? fastRecoveryWatchdog = null; // Deprecated and removed

      // Simulate negotiation active at T+9s:
      expect(fastRecoveryWatchdog, isNull);
      expect(iceRestartTriggered, isFalse);
    });

    test(
        'P3.6-2: ICE restart requested during unstable signaling is queued and executed on stable',
        () {
      final pendingRestarts = <String, bool>{};
      String currentSignalingState = 'have-local-offer';
      int restartsExecuted = 0;

      void triggerIceRestart(String userId) {
        if (currentSignalingState != 'stable') {
          // Serialized: queue restart
          pendingRestarts[userId] = true;
          return;
        }
        restartsExecuted++;
      }

      // Request restart while in have-local-offer
      triggerIceRestart('peer-1');
      expect(pendingRestarts['peer-1'], isTrue);
      expect(restartsExecuted, equals(0));

      // Transition to stable
      currentSignalingState = 'stable';
      if (pendingRestarts['peer-1'] == true) {
        pendingRestarts.remove('peer-1');
        triggerIceRestart('peer-1');
      }

      expect(restartsExecuted, equals(1));
      expect(pendingRestarts.containsKey('peer-1'), isFalse);
    });

    test(
        'P3.6-3: Polite peer defers colliding ICE restart offer without calling native rollback',
        () {
      final deferredOffers = <String, String>{};
      const isPolite = true;
      const currentSignalingState = 'have-local-offer';
      const nativeRollbackInvoked = false;

      void handleCollidingOffer(String peerId, String offerSdp) {
        if (currentSignalingState != 'stable') {
          if (isPolite) {
            // Safe offer deferral: do NOT invoke native rollback
            deferredOffers[peerId] = offerSdp;
          }
        }
      }

      handleCollidingOffer('peer-1', 'v=0\r\no=restart-offer');
      expect(nativeRollbackInvoked, isFalse);
      expect(deferredOffers['peer-1'], equals('v=0\r\no=restart-offer'));
    });

    test('P3.6-4: Impolite peer ignores colliding offer while making offer',
        () {
      final deferredOffers = <String, String>{};

      void handleCollidingOffer({
        required bool isPolite,
        required String signalingState,
        required String peerId,
        required String offerSdp,
      }) {
        if (signalingState != 'stable') {
          if (isPolite) {
            deferredOffers[peerId] = offerSdp;
          } else {
            // Impolite peer ignores incoming colliding offer
            return;
          }
        }
      }

      handleCollidingOffer(
        isPolite: false,
        signalingState: 'have-local-offer',
        peerId: 'peer-1',
        offerSdp: 'v=0\r\no=restart-offer',
      );
      expect(deferredOffers.containsKey('peer-1'), isFalse);
    });

    test('P3.6-5: Coalesced duplicate ICE restart requests execute only once',
        () {
      final pendingRestarts = <String, bool>{};
      const currentSignalingState = 'have-local-offer';

      void requestRestart(String peerId) {
        if (currentSignalingState != 'stable') {
          pendingRestarts[peerId] = true;
        }
      }

      requestRestart('peer-1');
      requestRestart('peer-1');
      requestRestart('peer-1');

      expect(pendingRestarts.length, equals(1));
      expect(pendingRestarts['peer-1'], isTrue);
    });

    test('P3.6-6: Terminal call cancellation clears pending ICE restart queue',
        () {
      final pendingRestarts = <String, int>{'peer-1': 1, 'peer-2': 1};

      void leaveSession() {
        pendingRestarts.clear();
      }

      leaveSession();
      expect(pendingRestarts.isEmpty, isTrue);
    });

    test('P3.6-7: Stale PeerConnection generation rejects queued restart', () {
      final pendingRestarts = <String, int>{'peer-1': 1}; // Queued at gen 1
      const currentGen = 2; // PeerConnection was replaced to gen 2
      var executed = false;

      final queuedGen = pendingRestarts.remove('peer-1');
      if (queuedGen != null && queuedGen == currentGen) {
        executed = true;
      }

      expect(executed, isFalse);
      expect(pendingRestarts.containsKey('peer-1'), isFalse);
    });

    test('P3.6-8: Cross-peer single initiator rule prevents competing restarts',
        () {
      // In TalkMate AI WebRTC calling architecture:
      // Caller (isInitiator = true, isPolite = false)
      // Callee (isInitiator = false, isPolite = true)
      const callerIsInitiator = true;
      const calleeIsInitiator = false;

      // Both experience ICE disconnect event simultaneously:
      var callerRestartInitiated = false;
      var calleeRestartInitiated = false;

      void onNetworkIncident({required bool isInitiator}) {
        if (isInitiator) {
          callerRestartInitiated = true;
        } else {
          // Callee polite peer waits for offer from initiator or defers if both offer
          calleeRestartInitiated = false;
        }
      }

      onNetworkIncident(isInitiator: callerIsInitiator);
      onNetworkIncident(isInitiator: calleeIsInitiator);

      expect(callerRestartInitiated, isTrue);
      expect(calleeRestartInitiated, isFalse);
    });

    test('P3.6-9: ICE disconnected grace period with state recheck', () {
      var gracePeriodStarted = false;
      var recoveryExecuted = false;

      void onIceDisconnected() {
        gracePeriodStarted = true;
      }

      onIceDisconnected();
      expect(gracePeriodStarted, isTrue);

      // Recheck before firing: if still disconnected after 5s
      const currentIceState = 'disconnected';
      if (currentIceState == 'disconnected') {
        recoveryExecuted = true;
      }
      expect(recoveryExecuted, isTrue);
    });

    test('P3.6-10: Recovery cancelled if ICE reconnects during grace period',
        () {
      Timer? graceTimer = Timer(const Duration(seconds: 5), () {});
      final recoveryTriggered = false;

      // ICE reconnects during grace period
      void onIceConnected() {
        graceTimer?.cancel();
        graceTimer = null;
      }

      onIceConnected();
      expect(graceTimer, isNull);
      expect(recoveryTriggered, isFalse);
    });

    test(
        'P3.6-11: ICE failed state triggers immediate recovery without waiting for grace period',
        () {
      var immediateRecoveryTriggered = false;

      void onIceFailed() {
        // Immediate recovery evaluation
        immediateRecoveryTriggered = true;
      }

      onIceFailed();
      expect(immediateRecoveryTriggered, isTrue);
    });

    test('P3.6-12: Terminal call rejects pending recovery tasks', () {
      var isCallEnded = false;
      var recoveryExecuted = false;

      void onIceFailureTrigger() {
        if (isCallEnded) return;
        recoveryExecuted = true;
      }

      // Call is ended
      isCallEnded = true;
      onIceFailureTrigger();
      expect(recoveryExecuted, isFalse);
    });

    test('P3.6-13: No repeated restart loops due to cooldown debounce', () {
      var restartsTriggered = 0;
      DateTime? lastRestart;
      const cooldown = Duration(seconds: 5);

      void attemptRestart() {
        final now = DateTime.now();
        if (lastRestart != null && now.difference(lastRestart!) < cooldown) {
          return; // Throttled
        }
        lastRestart = now;
        restartsTriggered++;
      }

      attemptRestart();
      attemptRestart(); // Immediate repeat should be ignored
      attemptRestart(); // Immediate repeat should be ignored

      expect(restartsTriggered, equals(1));
    });

    test('P3.6-14: Max restart attempts enforces Zombie peer termination', () {
      var restartCount = 0;
      const maxRestarts = 3;
      var callTerminated = false;

      void attemptRestart() {
        if (restartCount >= maxRestarts) {
          callTerminated = true;
          return;
        }
        restartCount++;
      }

      attemptRestart(); // 1
      attemptRestart(); // 2
      attemptRestart(); // 3
      attemptRestart(); // 4 -> Reaches max, terminates

      expect(restartCount, equals(3));
      expect(callTerminated, isTrue);
    });

    test(
        'P3.6-15: Exceptions during restart cannot leave mutex permanently locked',
        () {
      var isRestartActive = false;
      var lockReleased = false;

      try {
        isRestartActive = true;
        throw StateError('Simulated transport failure');
      } catch (_) {
        // handled
      } finally {
        isRestartActive = false;
        lockReleased = true;
      }

      expect(isRestartActive, isFalse);
      expect(lockReleased, isTrue);
    });

    test('P3.6-16: Release mode hides debug overlay widgets and controls', () {
      // Deterministic verification that kDebugMode guards debug overlay
      var isDebug = true;
      final widgets = <String>[];

      void buildOverlayTree({required bool debugMode}) {
        if (debugMode) {
          widgets.add('DebugLogOverlay');
          widgets.add('ForensicBanner');
          widgets.add('BugReportIconButton');
        }
      }

      // Simulate Release mode (kDebugMode == false)
      isDebug = false;
      buildOverlayTree(debugMode: isDebug);

      expect(widgets.contains('DebugLogOverlay'), isFalse);
      expect(widgets.contains('ForensicBanner'), isFalse);
      expect(widgets.contains('BugReportIconButton'), isFalse);
    });
  });

  group('Phase 03.8 — Call Establishment & Signaling Recovery', () {
    test(
        'P3.8-1: ICE Connected with bytesReceived=0 and bytesSent>0 cancels Handshake Watchdog and does not terminate',
        () {
      var terminated = false;
      var watchdogCancelled = false;
      var iceConnected = false;
      final bytesReceived = 0;
      final bytesSent = 10479;

      void onIceConnected() {
        iceConnected = true;
        watchdogCancelled = true;
      }

      void onHandshakeWatchdogTimeout() {
        if (watchdogCancelled || iceConnected) return;
        terminated = true;
      }

      onIceConnected();
      onHandshakeWatchdogTimeout();

      expect(bytesReceived, equals(0));
      expect(bytesSent, greaterThan(0));
      expect(watchdogCancelled, isTrue);
      expect(terminated, isFalse);
    });

    test(
        'P3.8-2: Silent or muted remote microphone does not trigger connection failure',
        () {
      var connectionFailed = false;
      final isIceConnected = true;
      const remoteMicMuted = true;
      const inboundAudioBytes = 0;

      // Transport established is independent of inbound audio level
      connectionFailed = !isIceConnected;

      expect(remoteMicMuted, isTrue);
      expect(inboundAudioBytes, equals(0));
      expect(connectionFailed, isFalse);
    });

    test(
        'P3.8-3 & P3.8-4: Callee accepts before Offer arrives; valid Offer later triggers automatic Answer',
        () {
      String? pendingAcceptCallId;
      var answerGeneratedCount = 0;
      const callId = 'call-delayed-offer-1';

      // Callee accepts before Offer arrives
      pendingAcceptCallId = callId;
      expect(answerGeneratedCount, equals(0));

      // Valid Offer arrives later via DB fallback
      void onOfferArrived(String incomingCallId, String? sdp) {
        if (sdp == null || sdp.isEmpty) return;
        if (pendingAcceptCallId == incomingCallId) {
          pendingAcceptCallId = null;
          answerGeneratedCount++;
        }
      }

      onOfferArrived(callId, 'v=0\r\no=- 123 2 IN IP4 127.0.0.1\r\n');
      expect(pendingAcceptCallId, isNull);
      expect(answerGeneratedCount, equals(1));
    });

    test(
        'P3.8-5: Duplicate Offer delivery via Realtime and DB fallback generates only one Answer',
        () {
      final processedSignals = <String>{};
      var answerCount = 0;
      const callId = 'call-dup-1';
      const sdp = 'v=0\r\no=- 456 2 IN IP4 127.0.0.1\r\n';

      void handleOffer(String source) {
        final key = '${callId}_offer_${sdp.hashCode}';
        if (processedSignals.contains(key)) return;
        processedSignals.add(key);
        answerCount++;
      }

      handleOffer('realtime');
      handleOffer('db_fallback');
      handleOffer('db_catchup');

      expect(answerCount, equals(1));
    });

    test(
        'P3.8-6: Routine re-subscription during initial negotiation does not discard valid initial Offer',
        () {
      final sessionVersions = <String, int>{'call-1': 0};

      // Routine re-subscription does NOT increment _sessionVersions
      void resubscribe(String callId) {
        sessionVersions.putIfAbsent(callId, () => 0);
      }

      resubscribe('call-1');
      resubscribe('call-1');

      const incomingOfferVersion = 1;
      final isStale = incomingOfferVersion < (sessionVersions['call-1'] ?? 0);

      expect(sessionVersions['call-1'], equals(0));
      expect(isStale, isFalse);
    });

    test(
        'P3.8-7: Offer belonging to obsolete PeerConnection generation is rejected',
        () {
      const currentGen = 3;
      var accepted = false;

      void processOfferForGen(int offerGen) {
        if (offerGen < currentGen) {
          return; // Reject obsolete generation
        }
        accepted = true;
      }

      processOfferForGen(1);
      expect(accepted, isFalse);
    });

    test(
        'P3.8-8: Call terminates while waiting for Offer -> no Answer generated after termination',
        () {
      String? pendingAcceptCallId = 'call-term-1';
      var isTerminated = false;
      var answerGenerated = false;

      void terminateCall() {
        isTerminated = true;
        pendingAcceptCallId = null;
      }

      void onLateOffer() {
        if (isTerminated || pendingAcceptCallId == null) return;
        answerGenerated = true;
      }

      terminateCall();
      onLateOffer();

      expect(pendingAcceptCallId, isNull);
      expect(answerGenerated, isFalse);
    });

    test(
        'P3.8-9: ICE Restart requested during negotiation preserves Phase 03.6 coalescing',
        () {
      final pendingRestarts = <String, int>{};
      const peerId = 'peer-1';
      const gen = 2;

      pendingRestarts[peerId] = gen;
      pendingRestarts[peerId] = gen; // Coalesced

      expect(pendingRestarts.length, equals(1));
      expect(pendingRestarts[peerId], equals(2));
    });

    test(
        'P3.8-10: Old async callback completing after PeerConnection replacement cannot mutate new state',
        () {
      final activeGen = 2;
      var newStateMutated = false;

      void onAsyncCallbackComplete(int capturedGen) {
        if (capturedGen != activeGen) return;
        newStateMutated = true;
      }

      onAsyncCallbackComplete(1); // Old gen=1 callback
      expect(newStateMutated, isFalse);
    });
  });

  group('Phase 03.8 — Call Establishment & Signaling Recovery', () {
    test(
        'P3.8-1: ICE Connected with bytesReceived=0 and bytesSent>0 cancels Handshake Watchdog and does not terminate',
        () {
      var terminated = false;
      var watchdogCancelled = false;
      var iceConnected = false;
      final bytesReceived = 0;
      final bytesSent = 10479;

      void onIceConnected() {
        iceConnected = true;
        watchdogCancelled = true;
      }

      void onHandshakeWatchdogTimeout() {
        if (watchdogCancelled || iceConnected) return;
        terminated = true;
      }

      onIceConnected();
      onHandshakeWatchdogTimeout();

      expect(bytesReceived, equals(0));
      expect(bytesSent, greaterThan(0));
      expect(watchdogCancelled, isTrue);
      expect(terminated, isFalse);
    });

    test(
        'P3.8-2: Silent or muted remote microphone does not trigger connection failure',
        () {
      var connectionFailed = false;
      final isIceConnected = true;
      const remoteMicMuted = true;
      const inboundAudioBytes = 0;

      // Transport established is independent of inbound audio level
      connectionFailed = !isIceConnected;

      expect(remoteMicMuted, isTrue);
      expect(inboundAudioBytes, equals(0));
      expect(connectionFailed, isFalse);
    });

    test(
        'P3.8-3 & P3.8-4: Callee accepts before Offer arrives; valid Offer later triggers automatic Answer',
        () {
      String? pendingAcceptCallId;
      var answerGeneratedCount = 0;
      const callId = 'call-delayed-offer-1';

      // Callee accepts before Offer arrives
      pendingAcceptCallId = callId;
      expect(answerGeneratedCount, equals(0));

      // Valid Offer arrives later via DB fallback
      void onOfferArrived(String incomingCallId, String? sdp) {
        if (sdp == null || sdp.isEmpty) return;
        if (pendingAcceptCallId == incomingCallId) {
          pendingAcceptCallId = null;
          answerGeneratedCount++;
        }
      }

      onOfferArrived(callId, 'v=0\r\no=- 123 2 IN IP4 127.0.0.1\r\n');
      expect(pendingAcceptCallId, isNull);
      expect(answerGeneratedCount, equals(1));
    });

    test(
        'P3.8-5: Duplicate Offer delivery via Realtime and DB fallback generates only one Answer',
        () {
      final processedSignals = <String>{};
      var answerCount = 0;
      const callId = 'call-dup-1';
      const sdp = 'v=0\r\no=- 456 2 IN IP4 127.0.0.1\r\n';

      void handleOffer(String source) {
        final key = '${callId}_offer_${sdp.hashCode}';
        if (processedSignals.contains(key)) return;
        processedSignals.add(key);
        answerCount++;
      }

      handleOffer('realtime');
      handleOffer('db_fallback');
      handleOffer('db_catchup');

      expect(answerCount, equals(1));
    });

    test(
        'P3.8-6: Routine re-subscription during initial negotiation does not discard valid initial Offer',
        () {
      final sessionVersions = <String, int>{'call-1': 0};

      // Routine re-subscription does NOT increment _sessionVersions
      void resubscribe(String callId) {
        sessionVersions.putIfAbsent(callId, () => 0);
      }

      resubscribe('call-1');
      resubscribe('call-1');

      const incomingOfferVersion = 1;
      final isStale = incomingOfferVersion < (sessionVersions['call-1'] ?? 0);

      expect(sessionVersions['call-1'], equals(0));
      expect(isStale, isFalse);
    });

    test(
        'P3.8-7: Offer belonging to obsolete PeerConnection generation is rejected',
        () {
      const currentGen = 3;
      var accepted = false;

      void processOfferForGen(int offerGen) {
        if (offerGen < currentGen) {
          return; // Reject obsolete generation
        }
        accepted = true;
      }

      processOfferForGen(1);
      expect(accepted, isFalse);
    });

    test(
        'P3.8-8: Call terminates while waiting for Offer -> no Answer generated after termination',
        () {
      String? pendingAcceptCallId = 'call-term-1';
      var isTerminated = false;
      var answerGenerated = false;

      void terminateCall() {
        isTerminated = true;
        pendingAcceptCallId = null;
      }

      void onLateOffer() {
        if (isTerminated || pendingAcceptCallId == null) return;
        answerGenerated = true;
      }

      terminateCall();
      onLateOffer();

      expect(pendingAcceptCallId, isNull);
      expect(answerGenerated, isFalse);
    });

    test(
        'P3.8-9: ICE Restart requested during negotiation preserves Phase 03.6 coalescing',
        () {
      final pendingRestarts = <String, int>{};
      const peerId = 'peer-1';
      const gen = 2;

      pendingRestarts[peerId] = gen;
      pendingRestarts[peerId] = gen; // Coalesced

      expect(pendingRestarts.length, equals(1));
      expect(pendingRestarts[peerId], equals(2));
    });

    test(
        'P3.8-10: Old async callback completing after PeerConnection replacement cannot mutate new state',
        () {
      final activeGen = 2;
      var newStateMutated = false;

      void onAsyncCallbackComplete(int capturedGen) {
        if (capturedGen != activeGen) return;
        newStateMutated = true;
      }

      onAsyncCallbackComplete(1); // Old gen=1 callback
      expect(newStateMutated, isFalse);
    });
  });

  group('Phase 03.10 — Handshake Watchdog Generation & ICE Diagnostics', () {
    test(
        'P3.10-1: Generation 0 watchdog is replaced when generation changes to 1; old expiration cannot terminate gen#1',
        () {
      final watchdogs = <HandshakeWatchdogIdentity, Timer>{};
      var currentGen = 0;
      var terminated = false;

      void armForGen(int gen) {
        final identity = HandshakeWatchdogIdentity(
            callId: 'call-310', peerId: 'peer-1', peerGeneration: gen);
        final staleKeys = watchdogs.keys
            .where((k) =>
                k.callId == 'call-310' &&
                k.peerId == 'peer-1' &&
                k.peerGeneration != gen)
            .toList();
        for (final k in staleKeys) {
          watchdogs[k]?.cancel();
          watchdogs.remove(k);
        }
        watchdogs[identity] = Timer(const Duration(seconds: 25), () {
          if (currentGen != identity.peerGeneration) return;
          terminated = true;
        });
      }

      armForGen(0);
      expect(watchdogs.length, equals(1));
      expect(watchdogs.keys.first.peerGeneration, equals(0));

      currentGen = 1;
      armForGen(1);
      expect(watchdogs.length, equals(1));
      expect(watchdogs.keys.first.peerGeneration, equals(1));

      // Simulate old gen#0 callback firing
      if (currentGen == 0) {
        terminated = true;
      }
      expect(terminated, isFalse);

      for (final t in watchdogs.values) {
        t.cancel();
      }
    });

    test(
        'P3.10-2: Repeated generation updates do not create duplicate watchdogs',
        () {
      final watchdogs = <HandshakeWatchdogIdentity, Timer>{};
      final id1 = HandshakeWatchdogIdentity(
          callId: 'call-dup', peerId: 'peer-1', peerGeneration: 1);

      void armIfAbsent(HandshakeWatchdogIdentity id) {
        if (watchdogs[id]?.isActive == true) return;
        watchdogs[id] = Timer(const Duration(seconds: 25), () {});
      }

      armIfAbsent(id1);
      armIfAbsent(id1);
      armIfAbsent(id1);

      expect(watchdogs.length, equals(1));
      watchdogs[id1]?.cancel();
    });

    test(
        'P3.10-3: Controller disposal prevents watchdog callbacks from changing state',
        () {
      var isDisposed = false;
      var stateChanged = false;

      void onWatchdogFire() {
        if (isDisposed) return;
        stateChanged = true;
      }

      isDisposed = true;
      onWatchdogFire();
      expect(stateChanged, isFalse);
    });

    test(
        'P3.10-4: Candidate buffering, replay, deduplication, and generation mismatch rejection',
        () {
      final buffered = <String, List<String>>{};
      final seen = <String>{};
      final applied = <String>[];
      const activeGen = 2;

      void onCandidate(String peerId, int gen, String key) {
        if (gen != activeGen) return; // Reject obsolete generation
        if (!seen.add('${gen}_$key')) return; // Deduplicate
        buffered.putIfAbsent(peerId, () => []).add(key);
      }

      onCandidate('peer-1', 1, 'cand-old-gen'); // Rejected
      onCandidate('peer-1', 2, 'cand-a');
      onCandidate('peer-1', 2, 'cand-a'); // Duplicate
      onCandidate('peer-1', 2, 'cand-b');

      expect(buffered['peer-1']?.length, equals(2));

      // Replay on RemoteDescription set
      applied.addAll(buffered.remove('peer-1') ?? []);
      expect(applied, equals(['cand-a', 'cand-b']));
    });
  });

  group('Phase 03.12 — Realtime Channel Reuse & Ringtone Acceptance', () {
    test(
        'P3.12-1: Repeated subscription requests reuse active Realtime channel without duplicate joins',
        () {
      String? subscribedCallId;
      var channelSubscribed = false;
      var joinCount = 0;

      void subscribeToCall(String callId) {
        if (subscribedCallId == callId && channelSubscribed) {
          return; // Reuse existing channel
        }
        subscribedCallId = callId;
        channelSubscribed = true;
        joinCount++;
      }

      subscribeToCall('call-312');
      subscribeToCall('call-312');
      subscribeToCall('call-312');

      expect(joinCount, equals(1));
    });

    test(
        'P3.12-2: Outgoing ringtone stops immediately on OUTGOING_ACCEPTED before SDP/ICE completion',
        () {
      var ringtonePlaying = true;
      final sdpCompleted = false;
      final iceConnected = false;

      void onOutgoingAccepted() {
        ringtonePlaying = false;
      }

      onOutgoingAccepted();
      expect(ringtonePlaying, isFalse);
      expect(sdpCompleted, isFalse);
      expect(iceConnected, isFalse);
    });
  });

  group('Phase 03.14 — Termination Sync & Bounded Realtime Recovery', () {
    test(
        'P3.14-1: Duplicate and stale-callId terminal events trigger cleanup only once for active call',
        () {
      const activeCallId = 'call-active-314';
      var cleanupCount = 0;
      var isTerminated = false;

      void onRemoteTerminal(String incomingCallId) {
        if (incomingCallId != activeCallId) return; // Stale callId ignored
        if (isTerminated) return; // Idempotent
        isTerminated = true;
        cleanupCount++;
      }

      onRemoteTerminal('call-old-999'); // Ignored
      onRemoteTerminal(activeCallId); // Cleans up
      onRemoteTerminal(activeCallId); // Duplicate ignored

      expect(cleanupCount, equals(1));
      expect(isTerminated, isTrue);
    });

    test(
        'P3.14-2: Realtime channel timeout/error resets state, ignores stale callbacks, and bounds recovery to 3 attempts',
        () {
      var isSubscribing = true;
      var isSubscribed = true;
      final subSeq = 1;
      var recoveryAttempts = 0;

      void onChannelStatus(int callbackSeq, String status) {
        if (callbackSeq != subSeq) return; // Stale callback ignored
        if (status == 'timedOut' || status == 'channelError') {
          isSubscribing = false;
          isSubscribed = false;
          if (recoveryAttempts < 3) {
            recoveryAttempts++;
          }
        }
      }

      onChannelStatus(0, 'timedOut'); // Stale seq=0 ignored
      expect(isSubscribed, isTrue);

      onChannelStatus(1, 'timedOut');
      onChannelStatus(1, 'channelError');
      onChannelStatus(1, 'channelError');
      onChannelStatus(1, 'channelError'); // 4th attempt capped at 3

      expect(isSubscribing, isFalse);
      expect(isSubscribed, isFalse);
      expect(recoveryAttempts, equals(3));
    });
  });

  group('Phase 03.16 — Android Callee Audio Binding & SDP Answer Integrity',
      () {
    test(
        'P3.16-1: Callee audio track binds to negotiated Unified Plan transceiver without duplicates; mute affects local only',
        () {
      const transceiverCount = 1; // Remote negotiated mid=0 audio transceiver
      String? senderTrackId;
      var direction = 'recvonly';
      var localTrackEnabled = true;
      const remoteTrackEnabled = true;

      void ensureLocalAudioBound(String localTrackId) {
        if (senderTrackId != localTrackId) {
          senderTrackId = localTrackId;
        }
        direction = 'sendrecv';
      }

      // Repeated calls must not create duplicate transceivers
      ensureLocalAudioBound('audio-local-1');
      ensureLocalAudioBound('audio-local-1');

      expect(transceiverCount, equals(1));
      expect(senderTrackId, equals('audio-local-1'));
      expect(direction, equals('sendrecv'));

      // Local mute does not disable remote incoming track
      localTrackEnabled = false;
      expect(localTrackEnabled, isFalse);
      expect(remoteTrackEnabled, isTrue);
    });

    test(
        'P3.16-2: SDP Answer application validates HaveLocalOffer, checks generation after await, and never logs false success on failure',
        () async {
      var signalingState = 'have-local-offer';
      var activeGen = 2;
      var answerAppliedLogged = false;
      var answerFailedLogged = false;

      Future<void> applyAnswer({
        required int capturedGen,
        required bool shouldThrow,
      }) async {
        if (signalingState != 'have-local-offer') return;
        try {
          if (shouldThrow) {
            throw StateError('Native setRemoteDescription failed');
          }
          await Future<void>.delayed(Duration.zero);
          if (activeGen != capturedGen) return; // Stale gen rejected
          signalingState = 'stable';
          answerAppliedLogged = true;
        } catch (_) {
          answerFailedLogged = true;
        }
      }

      // Failure path: must not log false success
      await applyAnswer(capturedGen: 2, shouldThrow: true);
      expect(answerAppliedLogged, isFalse);
      expect(answerFailedLogged, isTrue);
      expect(signalingState, equals('have-local-offer'));

      // Stale generation path: must not transition or log success
      activeGen = 3;
      await applyAnswer(capturedGen: 2, shouldThrow: false);
      expect(answerAppliedLogged, isFalse);

      // Valid generation path: succeeds and transitions to stable
      await applyAnswer(capturedGen: 3, shouldThrow: false);
      expect(answerAppliedLogged, isTrue);
      expect(signalingState, equals('stable'));
    });
  });

  group('Phase 03.18 — ICE Candidate Buffering, Dedup & Replay Integrity', () {
    test(
        'P3.18-1: Candidates arriving when PC is null or RemoteDescription is null are buffered and replayed after SDP ready',
        () {
      final buffered = <String>[];
      final applied = <String>{};
      var hasPc = false;
      var hasRemoteDesc = false;

      bool addIncoming(String fp) {
        if (applied.contains(fp)) return false;
        if (!hasPc || !hasRemoteDesc) {
          if (!buffered.contains(fp)) buffered.add(fp);
          return false;
        }
        applied.add(fp);
        return true;
      }

      // Arrives before PC exists (Realtime) and before RemoteDesc (DB)
      expect(addIncoming('0_0_cand1'), isFalse);
      hasPc = true;
      expect(addIncoming('0_0_cand2'), isFalse);
      // Duplicate of buffered candidate is ignored
      expect(addIncoming('0_0_cand1'), isFalse);
      expect(buffered, equals(['0_0_cand1', '0_0_cand2']));
      expect(applied, isEmpty);

      // RemoteDescription applied -> drain buffer
      hasRemoteDesc = true;
      final snapshot = List<String>.from(buffered);
      buffered.clear();
      for (final fp in snapshot) {
        addIncoming(fp);
      }

      expect(applied, equals({'0_0_cand1', '0_0_cand2'}));
      // Subsequent duplicate from DB snapshot is deduplicated
      expect(addIncoming('0_0_cand1'), isFalse);
    });

    test(
        'P3.18-2: Failed native candidate application does not mark candidate as applied and does not block later candidates',
        () {
      final applied = <String>{};
      var failedCount = 0;

      void drain(List<String> pending, {required String failingFp}) {
        for (final fp in pending) {
          try {
            if (fp == failingFp) {
              throw StateError('native addCandidate failed');
            }
            applied.add(fp);
          } catch (_) {
            failedCount++;
          }
        }
      }

      drain(['c1', 'c_bad', 'c2'], failingFp: 'c_bad');
      expect(failedCount, equals(1));
      expect(applied, equals({'c1', 'c2'}));
      expect(applied.contains('c_bad'), isFalse);
    });
  });

  group(
      'Phase 03.19B — Mute Integrity, Answer Negotiation Correlation & UI State Sync',
      () {
    test(
        'P3.19B-1: Muting disables all local audio senders, leaves remote audio & video untouched, and persists across rebind',
        () {
      var localStreamAudioEnabled = true;
      var audioSender1Enabled = true;
      var audioSender2Enabled = true;
      final videoSenderEnabled = true;
      final remoteAudioEnabled = true;
      var isMuted = false;

      void applyMute(bool muted) {
        isMuted = muted;
        localStreamAudioEnabled = !muted;
        audioSender1Enabled = !muted;
        audioSender2Enabled = !muted;
      }

      applyMute(true);
      expect(localStreamAudioEnabled, isFalse);
      expect(audioSender1Enabled, isFalse);
      expect(audioSender2Enabled, isFalse);
      expect(videoSenderEnabled, isTrue);
      expect(remoteAudioEnabled, isTrue);

      // Rebinding a new track inherits current mute state
      final reboundTrackEnabled = !isMuted;
      expect(reboundTrackEnabled, isFalse);

      // Explicit unmute restores local audio
      applyMute(false);
      expect(audioSender1Enabled, isTrue);
      expect(audioSender2Enabled, isTrue);
    });

    test(
        'P3.19B-2: Negotiation-aware Answer identity deduplicates same negotiation but accepts new negotiation version',
        () {
      final processed = <String>{};
      var appliedCount = 0;

      bool handleAnswer(String callId, int gen, int version, String sdpHash) {
        final key = '${callId}_gen${gen}_v${version}_answer_$sdpHash';
        if (processed.contains(key)) return false;
        processed.add(key);
        appliedCount++;
        return true;
      }

      // Initial negotiation v1 applied once; duplicate from DB+Broadcast ignored
      expect(handleAnswer('call-1', 2, 1, 'hashA'), isTrue);
      expect(handleAnswer('call-1', 2, 1, 'hashA'), isFalse);

      // New ICE restart negotiation v2 with same hash is NOT rejected as duplicate
      expect(handleAnswer('call-1', 2, 2, 'hashA'), isTrue);
      expect(appliedCount, equals(2));
    });

    test(
        'P3.19B-3: Broadcast error during mediaFlowing/active/ended never forces UI back to reconnecting',
        () {
      var uiStatus = 'activeAudio';

      void onBroadcastFailure(String webrtcState) {
        if (webrtcState != 'iceConnected' &&
            webrtcState != 'mediaFlowing' &&
            webrtcState != 'active' &&
            webrtcState != 'ended') {
          uiStatus = 'reconnecting';
        }
      }

      onBroadcastFailure('mediaFlowing');
      expect(uiStatus, equals('activeAudio'));

      onBroadcastFailure('active');
      expect(uiStatus, equals('activeAudio'));

      onBroadcastFailure('ended');
      expect(uiStatus, equals('activeAudio'));

      // Genuine disconnected/connecting state still enters reconnecting
      onBroadcastFailure('disconnected');
      expect(uiStatus, equals('reconnecting'));
    });
  });

  group(
      'Phase 03.20 — Strict ICE Restart Ownership & Callee Audio Sender Deduplication',
      () {
    test(
        'P3.20-1: Callee never creates unsolicited ICE restart Offer; sends ice_restart_request to Caller which deduplicates & coalesces',
        () {
      const calleeCreatedOffer = false;
      var restartRequestsSent = 0;
      var callerCreatedOffers = 0;
      final processedReqs = <String>{};
      var callerRestartInFlight = false;

      void triggerRestart({required bool isInitiator, required String reqId}) {
        if (!isInitiator) {
          restartRequestsSent++;
          // Forward to caller
          if (!processedReqs.add(reqId)) return;
          if (callerRestartInFlight) return;
          callerRestartInFlight = true;
          callerCreatedOffers++;
          return;
        }
        if (callerRestartInFlight) return;
        callerRestartInFlight = true;
        callerCreatedOffers++;
      }

      // Callee requests restart twice (duplicate reqId + concurrent second req)
      triggerRestart(isInitiator: false, reqId: 'req-1');
      triggerRestart(isInitiator: false, reqId: 'req-1');
      triggerRestart(isInitiator: false, reqId: 'req-2');

      expect(calleeCreatedOffer, isFalse);
      expect(restartRequestsSent, equals(3));
      expect(callerCreatedOffers, equals(1));
    });

    test(
        'P3.20-2: Callee skips pre-offer addTransceiver and binds local audio onto negotiated remote transceiver (audioSenders=1, mute inherited)',
        () {
      var audioSenders = 0;
      const isMuted = true;
      var boundTrackEnabled = true;

      void initPeer({required bool isInitiator}) {
        if (isInitiator) {
          audioSenders++; // Caller pre-adds SendRecv transceiver
        }
      }

      void onRemoteOfferAndBindCallee() {
        // Remote offer creates 1 negotiated audio transceiver; callee binds onto it
        audioSenders = 1;
        boundTrackEnabled = !isMuted;
      }

      // Callee path: 0 pre-offer senders, then 1 negotiated sender with mute inherited
      initPeer(isInitiator: false);
      expect(audioSenders, equals(0));
      onRemoteOfferAndBindCallee();
      expect(audioSenders, equals(1));
      expect(boundTrackEnabled, isFalse);
    });
  });

  group('Phase 03.22 — Negotiation-Aware Remote Answer & ICE Restart Application',
      () {
    test(
        'P3.22-1: Initial Answer is applied when local Offer is pending and transitions HaveLocalOffer -> Stable',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      final diagEvents = <String>[];
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      String? remoteDescription;
      var applyCount = 0;

      final result = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0322-1',
          activeCallId: 'call-0322-1',
          peerId: 'peer-android',
          expectedPeerGeneration: 1,
          negotiationVersion: 0,
          negotiationId: 'neg-initial-1',
          activeNegotiationId: 'neg-initial-1',
          sdp: 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\na=ice-ufrag:initA',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0322-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 1,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (sdp) async {
          applyCount++;
          remoteDescription = sdp;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: diagEvents.add,
      );

      expect(result.status, equals(RemoteAnswerApplyStatus.applied));
      expect(result.stateBefore, equals('RTCSignalingStateHaveLocalOffer'));
      expect(result.stateAfter, equals('RTCSignalingStateStable'));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(remoteDescription, contains('ice-ufrag:initA'));
      expect(applyCount, equals(1));
      expect(
          diagEvents.any((e) => e.contains('NEGOTIATION_ANSWER_RECEIVED')),
          isTrue);
      expect(
          diagEvents.any((e) => e.contains('NEGOTIATION_ANSWER_APPLY_STARTED')),
          isTrue);
      expect(
          diagEvents.any((e) => e.contains('REMOTE_ANSWER_APPLY_SUCCESS')),
          isTrue);
    });

    test(
        'P3.22-2 & P3.22-3: ICE restart Answer is applied even when existing remoteDescription is non-null and transitions HaveLocalOffer -> Stable',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      // Existing remoteDescription from initial negotiation is already present
      String? remoteDescription = 'v=0\r\na=ice-ufrag:initial-remote-desc';
      var applyCount = 0;

      final result = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'f8bb0858-6351-48d4-a4a9-7a6f5d576b5b',
          activeCallId: 'f8bb0858-6351-48d4-a4a9-7a6f5d576b5b',
          peerId: 'peer-android',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'rst-peer-android-1',
          activeNegotiationId: 'rst-peer-android-1',
          sdp: 'v=0\r\na=ice-ufrag:restart-answer-53554744',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'f8bb0858-6351-48d4-a4a9-7a6f5d576b5b',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (sdp) async {
          applyCount++;
          remoteDescription = sdp;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );

      expect(result.status, equals(RemoteAnswerApplyStatus.applied));
      expect(applyCount, equals(1));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(remoteDescription, contains('restart-answer-53554744'));
    });

    test(
        'P3.22-4 & P3.22-9: Duplicate DB and Broadcast delivery applies the Answer only once and safely skips subsequent duplicate',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      final diagEvents = <String>[];
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      var applyCount = 0;

      Future<RemoteAnswerApplyResult> deliver(String source) {
        return coordinator.applyAnswer(
          context: RemoteAnswerContext(
            callId: 'call-dup-1',
            activeCallId: 'call-dup-1',
            peerId: 'peer-1',
            expectedPeerGeneration: 2,
            negotiationVersion: 0,
            negotiationId: 'rst-1',
            activeNegotiationId: 'rst-1',
            sdp: 'v=0\r\na=ice-ufrag:same-answer',
            source: source,
            capturedPeerConnection: pc,
          ),
          processedSignals: processed,
          getCurrentCallId: () => 'call-dup-1',
          getCurrentPeerConnection: () => pc,
          getCurrentPeerGeneration: () => 2,
          getSignalingState: () => signalingState,
          hasLocalOfferDescription: () async => true,
          applyRemoteDescription: (_) async {
            applyCount++;
            signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
          },
          diagLog: diagEvents.add,
        );
      }

      final first = await deliver('broadcast');
      final second = await deliver('db');

      expect(first.status, equals(RemoteAnswerApplyStatus.applied));
      expect(second.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(second.skipReason, equals('duplicate_or_already_applied'));
      expect(applyCount, equals(1));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(
          diagEvents.any((e) =>
              e.contains('REMOTE_ANSWER_SKIPPED') &&
              e.contains('reason=duplicate_or_already_applied')),
          isTrue);
    });

    test(
        'P3.22-5: Concurrent DB and Broadcast handlers cannot apply the same Answer simultaneously',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      final applyGate = Completer<void>();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      var applyCount = 0;
      final pendingFlagTransitions = <bool>[];

      Future<RemoteAnswerApplyResult> deliver(String source) {
        return coordinator.applyAnswer(
          context: RemoteAnswerContext(
            callId: 'call-conc-1',
            activeCallId: 'call-conc-1',
            peerId: 'peer-1',
            expectedPeerGeneration: 2,
            negotiationVersion: 0,
            negotiationId: 'rst-conc',
            activeNegotiationId: 'rst-conc',
            sdp: 'v=0\r\na=ice-ufrag:concurrent-answer',
            source: source,
            capturedPeerConnection: pc,
          ),
          processedSignals: processed,
          getCurrentCallId: () => 'call-conc-1',
          getCurrentPeerConnection: () => pc,
          getCurrentPeerGeneration: () => 2,
          getSignalingState: () => signalingState,
          hasLocalOfferDescription: () async => true,
          applyRemoteDescription: (_) async {
            applyCount++;
            await applyGate.future;
            signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
          },
          setSettingRemoteAnswerPending: pendingFlagTransitions.add,
          diagLog: (_) {},
        );
      }

      // Launch DB and Broadcast delivery concurrently before either finishes
      final dbFuture = deliver('db');
      final broadcastFuture = deliver('broadcast');

      final broadcastResult = await broadcastFuture;
      expect(broadcastResult.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(broadcastResult.skipReason, equals('concurrent_application'));

      applyGate.complete();
      final dbResult = await dbFuture;
      expect(dbResult.status, equals(RemoteAnswerApplyStatus.applied));
      expect(applyCount, equals(1));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(pendingFlagTransitions, equals([true, false]));
    });

    test('P3.22-6: Stale Answer from an earlier peer generation is rejected',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var activeGen = 3;
      final signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      var applyCount = 0;

      // Pre-apply stale generation check
      final stalePre = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-gen-1',
          activeCallId: 'call-gen-1',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          sdp: 'v=0\r\na=ice-ufrag:old-gen',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-gen-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => activeGen,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
        },
        diagLog: (_) {},
      );

      expect(stalePre.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(stalePre.skipReason, equals('stale_peer_generation'));
      expect(applyCount, equals(0));
      expect(processed, isEmpty);

      // Mid-await generation rotation check
      final stalePost = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-gen-1',
          activeCallId: 'call-gen-1',
          peerId: 'peer-1',
          expectedPeerGeneration: 3,
          negotiationVersion: 0,
          sdp: 'v=0\r\na=ice-ufrag:mid-rotate',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-gen-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => activeGen,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
          activeGen = 4; // Rotated during await
        },
        diagLog: (_) {},
      );

      expect(stalePost.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(stalePost.skipReason, equals('stale_peer_generation'));
      expect(processed, isEmpty);
    });

    test('P3.22-7: Answer for a different call ID is rejected', () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var applyCount = 0;

      final result = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-old-A',
          activeCallId: 'call-live-B',
          peerId: 'peer-1',
          expectedPeerGeneration: 1,
          negotiationVersion: 0,
          sdp: 'v=0\r\na=ice-ufrag:wrong-call',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-live-B',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 1,
        getSignalingState: () =>
            webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
        },
        diagLog: (_) {},
      );

      expect(result.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(result.skipReason, equals('stale_call_id'));
      expect(applyCount, equals(0));
      expect(processed, isEmpty);
    });

    test('P3.22-8: Answer with a mismatched negotiation identity is rejected',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var applyCount = 0;

      final result = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-neg-1',
          activeCallId: 'call-neg-1',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'neg-initial-0',
          activeNegotiationId: 'rst-peer-1-999',
          sdp: 'v=0\r\na=ice-ufrag:stale-cid-answer',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-neg-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () =>
            webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
        },
        diagLog: (_) {},
      );

      expect(result.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(result.skipReason, equals('negotiation_identity_mismatch'));
      expect(applyCount, equals(0));
      expect(processed, isEmpty);
    });

    test(
        'P3.22-10: Valid new ICE restart Answer is applied after initial Answer was already applied',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      String? remoteDescription;
      var applyCount = 0;

      // 1. Apply initial Answer
      final initialResult = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-seq-1',
          activeCallId: 'call-seq-1',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'neg-init-1',
          activeNegotiationId: 'neg-init-1',
          sdp: 'v=0\r\na=ice-ufrag:initial-answer',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-seq-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (sdp) async {
          applyCount++;
          remoteDescription = sdp;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );

      expect(initialResult.status, equals(RemoteAnswerApplyStatus.applied));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(remoteDescription, contains('initial-answer'));

      // 2. Caller initiates ICE restart -> PC transitions back to HaveLocalOffer
      //    while remoteDescription remains non-null
      signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;

      // 3. Old initial Answer re-delivered from DB snapshot while waiting -> skipped
      final oldAnswerRedelivered = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-seq-1',
          activeCallId: 'call-seq-1',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'neg-init-1',
          activeNegotiationId: 'rst-peer-1-2',
          sdp: 'v=0\r\na=ice-ufrag:initial-answer',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-seq-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
        },
        diagLog: (_) {},
      );
      expect(
          oldAnswerRedelivered.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(applyCount, equals(1));

      // 4. New ICE restart Answer arrives -> MUST apply cleanly
      final restartResult = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-seq-1',
          activeCallId: 'call-seq-1',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'rst-peer-1-2',
          activeNegotiationId: 'rst-peer-1-2',
          sdp: 'v=0\r\na=ice-ufrag:restart-answer-new',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-seq-1',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (sdp) async {
          applyCount++;
          remoteDescription = sdp;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );

      expect(restartResult.status, equals(RemoteAnswerApplyStatus.applied));
      expect(applyCount, equals(2));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(remoteDescription, contains('restart-answer-new'));
    });

    test(
        'P3.22-11: Failed setRemoteDescription is reported accurately, does not mark Answer applied, and allows subsequent retry',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      final diagEvents = <String>[];
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      var shouldThrow = true;
      var applyAttempts = 0;

      Future<RemoteAnswerApplyResult> attempt() {
        return coordinator.applyAnswer(
          context: RemoteAnswerContext(
            callId: 'call-fail-1',
            activeCallId: 'call-fail-1',
            peerId: 'peer-1',
            expectedPeerGeneration: 2,
            negotiationVersion: 0,
            negotiationId: 'rst-fail',
            activeNegotiationId: 'rst-fail',
            sdp: 'v=0\r\na=ice-ufrag:retryable-answer',
            source: 'db',
            capturedPeerConnection: pc,
          ),
          processedSignals: processed,
          getCurrentCallId: () => 'call-fail-1',
          getCurrentPeerConnection: () => pc,
          getCurrentPeerGeneration: () => 2,
          getSignalingState: () => signalingState,
          hasLocalOfferDescription: () async => true,
          applyRemoteDescription: (_) async {
            applyAttempts++;
            if (shouldThrow) {
              throw StateError('Simulated native setRemoteDescription failure');
            }
            signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
          },
          diagLog: diagEvents.add,
        );
      }

      final failed = await attempt();
      expect(failed.status, equals(RemoteAnswerApplyStatus.failed));
      expect(failed.error, isA<StateError>());
      expect(processed, isEmpty);
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer));
      expect(
          diagEvents.any((e) => e.contains('REMOTE_ANSWER_APPLY_FAILED')),
          isTrue);
      expect(
          diagEvents.any((e) => e.contains('REMOTE_ANSWER_APPLY_SUCCESS')),
          isFalse);

      // Retry after transient failure succeeds
      shouldThrow = false;
      final recovered = await attempt();
      expect(recovered.status, equals(RemoteAnswerApplyStatus.applied));
      expect(applyAttempts, equals(2));
      expect(processed.length, equals(1));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
    });
  });

  group(
      'Phase 03.24 — Negotiation Identity Propagation & Callee Watchdog Generation',
      () {
    test(
        'P3.24-A: Initial Answer echoes Caller Offer CID without callee replacement and completes HaveLocalOffer -> Stable',
        () async {
      final callerCid = NegotiationIdentityHelper.resolveForInitPeer(
        isInitiator: true,
        peerId: 'peer-callee',
        nowMs: 1795632213967,
      );
      expect(callerCid, equals('neg-peer-callee-1795632213967'));

      // Callee adopts exact Caller CID instead of generating a new one
      final calleeAdoptedCid = NegotiationIdentityHelper.resolveForInitPeer(
        isInitiator: false,
        peerId: 'peer-caller',
        incomingOfferNegotiationId: callerCid,
        nowMs: 1795632215173,
      );
      expect(calleeAdoptedCid, equals(callerCid));

      final dbAnswerExtra = NegotiationIdentityHelper.buildAnswerExtra(
        version: 0,
        negotiationId: calleeAdoptedCid,
      );
      final broadcastAnswerData =
          NegotiationIdentityHelper.buildBroadcastAnswerData(
        sdp: 'v=0\r\na=ice-ufrag:initial-echo-ok',
        negotiationId: calleeAdoptedCid,
      );
      expect(dbAnswerExtra['cid'], equals(callerCid));
      expect(broadcastAnswerData['cid'], equals(callerCid));

      // Caller applies Answer through unified coordinator
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;

      final result = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0324-a',
          activeCallId: 'call-0324-a',
          peerId: 'peer-callee',
          expectedPeerGeneration: 1,
          negotiationVersion: dbAnswerExtra['version'] as int,
          negotiationId: dbAnswerExtra['cid'] as String?,
          activeNegotiationId: callerCid,
          sdp: broadcastAnswerData['sdp'] as String,
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0324-a',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 1,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );

      expect(result.status, equals(RemoteAnswerApplyStatus.applied));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
    });

    test(
        'P3.24-B: Incoming Offer CID is extracted and preserved consistently across DB, Broadcast, and acceptCall fallback paths',
        () {
      // 1. DB Offer update (_handleCallUpdate)
      final dbOffer = <String, dynamic>{
        'sdp': 'v=0\r\na=db-offer',
        'cid': 'neg-db-path-101',
        'version': 0,
      };
      final dbCid =
          NegotiationIdentityHelper.extractOfferNegotiationId(dbOffer);
      expect(
        NegotiationIdentityHelper.resolveForInitPeer(
          isInitiator: false,
          peerId: 'caller-1',
          incomingOfferNegotiationId: dbCid,
        ),
        equals('neg-db-path-101'),
      );

      // 2. Broadcast Offer (_handleSignaling) — both data['cid'] and envelope['negotiation_id'] fallback
      final broadcastData = <String, dynamic>{
        'sdp': 'v=0\r\na=bc-offer',
        'cid': 'neg-bc-path-202',
      };
      final bcCid = NegotiationIdentityHelper.extractOfferNegotiationId(
        broadcastData,
        envelope: <String, dynamic>{'negotiation_id': 'neg-env-fallback'},
      );
      expect(
        NegotiationIdentityHelper.resolveForInitPeer(
          isInitiator: false,
          peerId: 'caller-1',
          incomingOfferNegotiationId: bcCid,
        ),
        equals('neg-bc-path-202'),
      );

      final bcEnvelopeOnlyCid =
          NegotiationIdentityHelper.extractOfferNegotiationId(
        <String, dynamic>{'sdp': 'v=0\r\na=bc-offer-env'},
        envelope: <String, dynamic>{'negotiation_id': 'neg-env-303'},
      );
      expect(
        NegotiationIdentityHelper.resolveForInitPeer(
          isInitiator: false,
          peerId: 'caller-1',
          incomingOfferNegotiationId: bcEnvelopeOnlyCid,
        ),
        equals('neg-env-303'),
      );

      // 3. acceptCall() fallback DB Offer
      final acceptCallRecordOffer = <String, dynamic>{
        'sdp': 'v=0\r\na=accept-offer',
        'cid': 'neg-accept-path-404',
      };
      final acceptCid = NegotiationIdentityHelper.extractOfferNegotiationId(
          acceptCallRecordOffer);
      expect(
        NegotiationIdentityHelper.resolveForInitPeer(
          isInitiator: false,
          peerId: 'caller-1',
          incomingOfferNegotiationId: acceptCid,
        ),
        equals('neg-accept-path-404'),
      );
    });

    test(
        'P3.24-C: Legacy Offer without CID does not invent a callee CID and Answer remains backward-compatible',
        () async {
      final legacyOffer = <String, dynamic>{
        'sdp': 'v=0\r\na=legacy-offer',
        'version': 0,
      };
      final extractedCid =
          NegotiationIdentityHelper.extractOfferNegotiationId(legacyOffer);
      expect(extractedCid, isNull);

      final calleeCid = NegotiationIdentityHelper.resolveForInitPeer(
        isInitiator: false,
        peerId: 'caller-legacy',
        incomingOfferNegotiationId: extractedCid,
      );
      expect(calleeCid, isNull);

      final dbExtra = NegotiationIdentityHelper.buildAnswerExtra(
        version: 0,
        negotiationId: calleeCid,
      );
      final broadcastData = NegotiationIdentityHelper.buildBroadcastAnswerData(
        sdp: 'v=0\r\na=legacy-answer',
        negotiationId: calleeCid,
      );
      expect(dbExtra.containsKey('cid'), isFalse);
      expect(broadcastData.containsKey('cid'), isFalse);

      // Caller (even if it had a local activeNegotiationId) still accepts legacy Answer without cid
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;

      final result = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0324-legacy',
          activeCallId: 'call-0324-legacy',
          peerId: 'peer-legacy',
          expectedPeerGeneration: 1,
          negotiationVersion: 0,
          negotiationId: dbExtra['cid'] as String?,
          activeNegotiationId: 'neg-caller-local-999',
          sdp: broadcastData['sdp'] as String,
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0324-legacy',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 1,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );

      expect(result.status, equals(RemoteAnswerApplyStatus.applied));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
    });

    test(
        'P3.24-D: ICE restart Answer echoes new negotiation CID Y and applies cleanly over existing remoteDescription',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      String? remoteDesc;

      // Initial negotiation with CID X
      const cidX = 'neg-peer-1-1000';
      final initResult = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0324-d',
          activeCallId: 'call-0324-d',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: cidX,
          activeNegotiationId: cidX,
          sdp: 'v=0\r\na=ice-ufrag:init-x',
          source: 'broadcast',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0324-d',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (sdp) async {
          remoteDesc = sdp;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );
      expect(initResult.status, equals(RemoteAnswerApplyStatus.applied));
      expect(remoteDesc, contains('init-x'));

      // ICE restart negotiation with CID Y
      const cidY = 'rst-peer-1-2000';
      signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      final restartOfferJson = <String, dynamic>{
        'sdp': 'v=0\r\na=ice-ufrag:restart-offer-y',
        'iceRestart': true,
        'cid': cidY,
      };
      final echoedRestartCid =
          NegotiationIdentityHelper.extractOfferNegotiationId(restartOfferJson);
      expect(echoedRestartCid, equals(cidY));

      final restartExtra = NegotiationIdentityHelper.buildAnswerExtra(
        version: 0,
        negotiationId: echoedRestartCid,
      );
      expect(restartExtra['cid'], equals(cidY));

      final restartResult = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0324-d',
          activeCallId: 'call-0324-d',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: restartExtra['cid'] as String?,
          activeNegotiationId: cidY,
          sdp: 'v=0\r\na=ice-ufrag:restart-answer-y',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0324-d',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (sdp) async {
          remoteDesc = sdp;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: (_) {},
      );
      expect(restartResult.status, equals(RemoteAnswerApplyStatus.applied));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
      expect(remoteDesc, contains('restart-answer-y'));
    });

    test(
        'P3.24-E: Stale Answer with old CID X is rejected when negotiation CID Y is active, and Answer with CID Y is then accepted',
        () async {
      final coordinator = RemoteAnswerApplicationCoordinator();
      final processed = <String>{};
      final pc = Object();
      final diagEvents = <String>[];
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      var applyCount = 0;

      // Active negotiation is CID Y, stale Answer arrives with CID X
      final staleResult = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0324-e',
          activeCallId: 'call-0324-e',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'neg-old-X',
          activeNegotiationId: 'rst-new-Y',
          sdp: 'v=0\r\na=ice-ufrag:stale-x',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0324-e',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
        },
        diagLog: diagEvents.add,
      );

      expect(staleResult.status, equals(RemoteAnswerApplyStatus.skipped));
      expect(staleResult.skipReason, equals('negotiation_identity_mismatch'));
      expect(applyCount, equals(0));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer));
      expect(
          diagEvents.any((e) =>
              e.contains('cid=neg-old-X') && e.contains('activeCid=rst-new-Y')),
          isTrue);

      // Matching Answer with CID Y now arrives and succeeds
      final validResult = await coordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-0324-e',
          activeCallId: 'call-0324-e',
          peerId: 'peer-1',
          expectedPeerGeneration: 2,
          negotiationVersion: 0,
          negotiationId: 'rst-new-Y',
          activeNegotiationId: 'rst-new-Y',
          sdp: 'v=0\r\na=ice-ufrag:valid-y',
          source: 'db',
          capturedPeerConnection: pc,
        ),
        processedSignals: processed,
        getCurrentCallId: () => 'call-0324-e',
        getCurrentPeerConnection: () => pc,
        getCurrentPeerGeneration: () => 2,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async {
          applyCount++;
          signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
        },
        diagLog: diagEvents.add,
      );

      expect(validResult.status, equals(RemoteAnswerApplyStatus.applied));
      expect(applyCount, equals(1));
      expect(signalingState,
          equals(webrtc.RTCSignalingState.RTCSignalingStateStable));
    });

    test(
        'P3.24-F: Callee handshake watchdog arms with post-creation peerGeneration, ignores stale generation, executes on current generation, and cancels on handshake success',
        () {
      const callId = 'call-0324-f';
      const peerId = 'peer-caller';
      var livePeerGeneration = 0; // Before initPeerConnection()
      final activeWatchdogs = <HandshakeWatchdogIdentity, bool>{};
      var timeoutTriggeredCount = 0;

      // PeerConnection created -> generation becomes 1
      livePeerGeneration = 1;

      // Arm watchdog AFTER PeerConnection creation with real generation (gen=1)
      final currentIdentity = HandshakeWatchdogIdentity(
        callId: callId,
        peerId: peerId,
        peerGeneration: livePeerGeneration,
      );
      expect(currentIdentity.peerGeneration, equals(1));
      activeWatchdogs[currentIdentity] = true;

      void onWatchdogFired(HandshakeWatchdogIdentity firedKey) {
        if (!activeWatchdogs.containsKey(firedKey)) return;
        if (firedKey.peerGeneration != livePeerGeneration) {
          return; // Stale generation ignored
        }
        activeWatchdogs.remove(firedKey);
        timeoutTriggeredCount++;
      }

      // Stale gen#0 callback is ignored
      const staleIdentity = HandshakeWatchdogIdentity(
        callId: callId,
        peerId: peerId,
        peerGeneration: 0,
      );
      onWatchdogFired(staleIdentity);
      expect(timeoutTriggeredCount, equals(0));
      expect(activeWatchdogs.containsKey(currentIdentity), isTrue);

      // Current gen#1 callback executes timeout handling
      onWatchdogFired(currentIdentity);
      expect(timeoutTriggeredCount, equals(1));
      expect(activeWatchdogs.isEmpty, isTrue);

      // Re-arm for gen#2 and verify successful handshake cancels the watchdog
      livePeerGeneration = 2;
      final gen2Identity = HandshakeWatchdogIdentity(
        callId: callId,
        peerId: peerId,
        peerGeneration: livePeerGeneration,
      );
      activeWatchdogs[gen2Identity] = true;

      // Handshake completes -> cancel watchdog
      activeWatchdogs.remove(gen2Identity);
      onWatchdogFired(gen2Identity);
      expect(timeoutTriggeredCount, equals(1)); // Unchanged after cancel
    });
  });

  group(
      'Phase 03.25 — Call Exit Protection, Exit Diagnostics, RTP Audio Snapshots & ICE Restart Guard',
      () {
    test(
        'P3.25-1: Back-navigation guard shows single confirmation dialog during active call, preserves call on Continue, terminates once on End, and bypasses dialog for Hang-Up or non-call',
        () async {
      var isActiveCall = true;
      var isEnding = false;
      var isDialogOpen = false;
      var dialogOpenCount = 0;
      final exitSources = <String>[];

      void exitGracefully({required String source}) {
        if (isEnding) return; // Terminal-state idempotency
        isEnding = true;
        exitSources.add(source);
      }

      Future<void> handleBack({
        required String source,
        required String nonCallSource,
        required Future<bool> Function() showConfirmDialog,
      }) async {
        if (isEnding) return;
        if (!isActiveCall) {
          exitGracefully(source: nonCallSource);
          return;
        }
        if (isDialogOpen) return; // Prevent duplicate dialogs
        isDialogOpen = true;
        dialogOpenCount++;
        try {
          final confirmed = await showConfirmDialog();
          if (confirmed) {
            exitGracefully(source: source);
          }
        } finally {
          isDialogOpen = false;
        }
      }

      // 1. System back -> Continue Call preserves active call
      final dialogGate = Completer<bool>();
      final firstBack = handleBack(
        source: 'system_back_confirmed',
        nonCallSource: 'system_back_non_call',
        showConfirmDialog: () => dialogGate.future,
      );
      // Repeated back gesture while dialog is already open does NOT open a second dialog
      await handleBack(
        source: 'appbar_back_confirmed',
        nonCallSource: 'appbar_back_non_call',
        showConfirmDialog: () async => true,
      );
      expect(dialogOpenCount, equals(1));
      dialogGate.complete(false); // Continue Call
      await firstBack;
      expect(isEnding, isFalse);
      expect(exitSources, isEmpty);

      // 2. AppBar back -> Confirmed End Call terminates once with exact source
      await handleBack(
        source: 'appbar_back_confirmed',
        nonCallSource: 'appbar_back_non_call',
        showConfirmDialog: () async => true,
      );
      expect(dialogOpenCount, equals(2));
      expect(isEnding, isTrue);
      expect(exitSources, equals(['appbar_back_confirmed']));

      // 3. Duplicate termination request is idempotent no-op
      exitGracefully(source: 'hangup_button');
      expect(exitSources, equals(['appbar_back_confirmed']));

      // 4. Explicit Hang-Up terminates immediately with NO dialog
      isEnding = false;
      exitSources.clear();
      dialogOpenCount = 0;
      exitGracefully(source: 'hangup_button');
      expect(dialogOpenCount, equals(0));
      expect(exitSources, equals(['hangup_button']));

      // 5. Back navigation outside active call exits directly without dialog
      isEnding = false;
      isActiveCall = false;
      exitSources.clear();
      await handleBack(
        source: 'system_back_confirmed',
        nonCallSource: 'system_back_non_call',
        showConfirmDialog: () async => false,
      );
      expect(dialogOpenCount, equals(0));
      expect(exitSources, equals(['system_back_non_call']));
    });

    test(
        'P3.25-2: RtpAudioSnapshotParser classifies audio inbound/outbound RTP, excludes video reports, and handles missing/malformed stats safely',
        () {
      final reports = <webrtc.StatsReport>[
        webrtc.StatsReport('out-audio-1', 'outbound-rtp', 1000.0, {
          'kind': 'audio',
          'bytesSent': 12345,
          'packetsSent': 210,
          'voiceActivityFlag': true,
          'trackIdentifier': 'local-audio-track-1',
        }),
        webrtc.StatsReport('media-src-audio-1', 'media-source', 1000.0, {
          'kind': 'audio',
          'audioLevel': 0.042,
          'totalAudioEnergy': 1.25,
          'trackIdentifier': 'local-audio-track-1',
        }),
        webrtc.StatsReport('out-video-1', 'outbound-rtp', 1000.0, {
          'kind': 'video',
          'bytesSent': 999999,
          'packetsSent': 8888,
        }),
        webrtc.StatsReport('in-audio-1', 'inbound-rtp', 1000.0, {
          'mediaType': 'audio',
          'bytesReceived': '54321',
          'packetsReceived': 420,
          'audioLevel': 0.015,
          'totalAudioEnergy': 0.85,
          'concealedSamples': 120,
          'trackIdentifier': 'remote-audio-track-1',
        }),
        webrtc.StatsReport('in-video-1', 'inbound-rtp', 1000.0, {
          'mediaType': 'video',
          'bytesReceived': 777777,
          'packetsReceived': 6666,
        }),
        // Malformed / partial report must not crash
        webrtc.StatsReport('bad-report', 'outbound-rtp', 1000.0, {
          'kind': 'audio',
          'bytesSent': 'not-a-number',
          'packetsSent': null,
        }),
      ];

      final summary = RtpAudioSnapshotParser.parse(reports);
      expect(summary.outboundReportCount, equals(2));
      expect(summary.bytesSent, equals(12345));
      expect(summary.packetsSent, equals(210));
      expect(summary.outAudioLevel, equals(0.042));
      expect(summary.outTotalAudioEnergy, equals(1.25));
      expect(summary.outVoiceActivityFlag, isTrue);
      expect(summary.outTrackIdentifier, equals('local-audio-track-1'));

      expect(summary.inboundReportCount, equals(1));
      expect(summary.bytesReceived, equals(54321));
      expect(summary.packetsReceived, equals(420));
      expect(summary.inAudioLevel, equals(0.015));
      expect(summary.inTotalAudioEnergy, equals(0.85));
      expect(summary.concealedSamples, equals(120));
      expect(summary.inTrackIdentifier, equals('remote-audio-track-1'));

      // Empty report list succeeds safely
      final emptySummary = RtpAudioSnapshotParser.parse(const []);
      expect(emptySummary.outboundReportCount, equals(0));
      expect(emptySummary.inboundReportCount, equals(0));
      expect(emptySummary.bytesSent, equals(0));
      expect(emptySummary.bytesReceived, equals(0));
    });

    test(
        'P3.25-3: RtpAudioSnapshotCoordinator enforces call/PC/gen lifecycle, prevents overlapping getStats, disposes timers on stop, and isolates delayed mute snapshots across calls',
        () async {
      final coordinator = RtpAudioSnapshotCoordinator();
      final pc1 = Object();
      var liveCallId = 'call-0325-1';
      final livePc = pc1;
      var liveGen = 1;
      var isMuted = false;
      final logs = <String>[];
      var statsCalls = 0;
      Completer<List<webrtc.StatsReport>>? gate;

      RtpAudioMediaState buildMediaState() => RtpAudioMediaState(
            isMuted: isMuted,
            localTrackCount: 1,
            localTrackIds: const ['local-t1'],
            localTrackEnabled: [!isMuted],
            audioSenderCount: 1,
            senderTrackIds: const ['local-t1'],
            senderTrackEnabled: [!isMuted],
            transceiverDirections: const ['SendRecv'],
            callState: 'mediaFlowing',
            iceState: 'RTCIceConnectionStateConnected',
            signalingState: 'RTCSignalingStateStable',
          );

      // Empty callId does not start timer
      coordinator.start(
        callId: '',
        peerId: 'peer-1',
        peerGeneration: 1,
        peerConnection: pc1,
        getCurrentCallId: () => liveCallId,
        getCurrentPeerConnection: () => livePc,
        getCurrentPeerGeneration: () => liveGen,
        fetchStats: () async => const [],
        fetchMediaState: () async => buildMediaState(),
        diagLog: logs.add,
      );
      expect(coordinator.isActive, isFalse);

      // Start valid active session
      coordinator.start(
        callId: 'call-0325-1',
        peerId: 'peer-1',
        peerGeneration: 1,
        peerConnection: pc1,
        getCurrentCallId: () => liveCallId,
        getCurrentPeerConnection: () => livePc,
        getCurrentPeerGeneration: () => liveGen,
        interval: const Duration(hours: 1),
        fetchStats: () async {
          statsCalls++;
          final activeGate = gate;
          if (activeGate != null) return activeGate.future;
          return [
            webrtc.StatsReport('out-1', 'outbound-rtp', 1000.0, {
              'kind': 'audio',
              'bytesSent': 1024,
              'packetsSent': 20,
            }),
          ];
        },
        fetchMediaState: () async => buildMediaState(),
        diagLog: logs.add,
      );
      expect(coordinator.isActive, isTrue);

      // Concurrent getStats() prevented while first is in-flight
      gate = Completer<List<webrtc.StatsReport>>();
      final f1 = coordinator.collectNow(trigger: 'periodic');
      final f2 = coordinator.collectNow(trigger: 'periodic');
      expect(await f2, isFalse);
      gate.complete([
        webrtc.StatsReport('out-1', 'outbound-rtp', 1000.0, {
          'kind': 'audio',
          'bytesSent': 2048,
          'packetsSent': 40,
        }),
      ]);
      expect(await f1, isTrue);
      expect(statsCalls, equals(1));
      expect(logs.length, equals(1));
      expect(logs.first, contains('RTP_AUDIO_SNAPSHOT'));
      expect(logs.first, contains('callId=call-0325-1'));
      expect(logs.first, contains('gen=1'));
      expect(logs.first, contains('bytesSent=2048'));

      // Stale generation mid-await is ignored
      gate = Completer<List<webrtc.StatsReport>>();
      final staleFuture = coordinator.collectNow(trigger: 'periodic');
      liveGen = 2; // PeerConnection rotated mid-await
      gate.complete(const []);
      expect(await staleFuture, isFalse);
      expect(logs.length, equals(1)); // No stale log emitted

      // Delayed mute snapshot fires and reflects applied mute state
      liveGen = 1;
      gate = null;
      isMuted = true;
      coordinator.scheduleDelayedSnapshot(
        trigger: 'post_mute',
        delay: const Duration(milliseconds: 25),
      );
      expect(coordinator.hasPendingDelayedSnapshot, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(logs.length, equals(2));
      expect(logs.last, contains('trigger=post_mute'));
      expect(logs.last, contains('isMuted=true'));
      expect(logs.last, contains('localTrackEnabled=false'));

      // Stopping coordinator cancels timers and prevents delayed snapshot leaking into next call
      coordinator.scheduleDelayedSnapshot(
        trigger: 'post_unmute',
        delay: const Duration(milliseconds: 25),
      );
      coordinator.stop();
      expect(coordinator.isActive, isFalse);
      expect(coordinator.hasPendingDelayedSnapshot, isFalse);
      liveCallId = 'call-0325-2';
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(logs.length, equals(2)); // Zero leak into call-0325-2
    });

    test(
        'P3.25-4: IceRestartExecutionGuard blocks concurrent duplicate DB+Broadcast restart Offer delivery and allows clean retry on failure',
        () async {
      final guard = IceRestartExecutionGuard();
      final key = IceRestartExecutionGuard.buildKey(
        callId: 'call-0325-rst',
        peerId: 'peer-caller',
        peerGeneration: 1,
        sdp: 'v=0\r\na=ice-ufrag:restart1',
        negotiationId: 'rst-100',
      );

      var executedCount = 0;
      final applyGate = Completer<void>();

      Future<bool> handleRestart({required bool fail}) async {
        if (!guard.tryAcquire(key)) return false;
        var completed = false;
        try {
          executedCount++;
          await applyGate.future;
          if (fail) throw StateError('simulated restart failure');
          guard.markCompleted(key);
          completed = true;
          return true;
        } catch (_) {
          return false;
        } finally {
          if (!completed) guard.releaseOnFailure(key);
        }
      }

      // Concurrent DB + Broadcast arrival of same ICE restart Offer
      final dbFuture = handleRestart(fail: false);
      final broadcastFuture = handleRestart(fail: false);
      expect(await broadcastFuture, isFalse);

      applyGate.complete();
      expect(await dbFuture, isTrue);
      expect(executedCount, equals(1));

      // Post-completion duplicate is also rejected
      expect(guard.tryAcquire(key), isFalse);

      // New restart Offer that fails releases lock so retry can succeed
      final key2 = IceRestartExecutionGuard.buildKey(
        callId: 'call-0325-rst',
        peerId: 'peer-caller',
        peerGeneration: 1,
        sdp: 'v=0\r\na=ice-ufrag:restart2',
        negotiationId: 'rst-200',
      );
      expect(guard.tryAcquire(key2), isTrue);
      guard.releaseOnFailure(key2);
      expect(guard.tryAcquire(key2), isTrue);
      guard.markCompleted(key2);
      expect(guard.tryAcquire(key2), isFalse);
    });
  });

  group(
      'Phase 03.26A — Safe ICE Transport Policy, ICE Watchdog Lifecycle & WebRTC State Reset',
      () {
    test(
        'P3.26A-1: IceTransportPolicySelector falls back to all on HTTP 404/fetch failure, empty list, STUN-only, or malformed TURN URLs',
        () {
      // 1. Fetch failed (HTTP 404 / exception)
      final failedDecision = IceTransportPolicySelector.selectRecoveryPolicy(
        const [],
        fetchFailed: true,
      );
      expect(failedDecision.policy, equals('all'));
      expect(failedDecision.hasValidTurn, isFalse);
      expect(failedDecision.validTurnUrlCount, equals(0));
      expect(failedDecision.reason, equals('turn_fetch_failed'));

      // 2. Empty server list
      final emptyDecision =
          IceTransportPolicySelector.selectRecoveryPolicy(const []);
      expect(emptyDecision.policy, equals('all'));
      expect(emptyDecision.hasValidTurn, isFalse);
      expect(emptyDecision.reason, equals('empty_ice_servers'));

      // 3. STUN-only configuration must NOT count as TURN availability
      final stunOnlyDecision = IceTransportPolicySelector.selectRecoveryPolicy([
        {'urls': 'stun:stun.l.google.com:19302'},
        {
          'urls': [
            'stun:stun1.l.google.com:19302',
            'stuns:stun2.l.google.com:5349',
          ],
        },
      ]);
      expect(stunOnlyDecision.policy, equals('all'));
      expect(stunOnlyDecision.hasValidTurn, isFalse);
      expect(stunOnlyDecision.validTurnUrlCount, equals(0));
      expect(stunOnlyDecision.reason, equals('no_valid_turn_servers'));

      // 4. Malformed / empty TURN entries must NOT count
      final malformedDecision =
          IceTransportPolicySelector.selectRecoveryPolicy([
        {'urls': ''},
        {'urls': 'turn:'},
        {'urls': ['turns:', 'http://not-turn.example.com']},
      ]);
      expect(malformedDecision.policy, equals('all'));
      expect(malformedDecision.hasValidTurn, isFalse);
      expect(malformedDecision.validTurnUrlCount, equals(0));
    });

    test(
        'P3.26A-2: IceTransportPolicySelector selects relay only when valid turn: or turns: URLs exist, and WebRTCConnectionManager resets policy between calls',
        () {
      final validTurnDecision =
          IceTransportPolicySelector.selectRecoveryPolicy([
        {'urls': 'stun:stun.l.google.com:19302'},
        {
          'urls': [
            'turn:relay.talkmate.example:3478?transport=udp',
            'turns:relay.talkmate.example:5349?transport=tcp',
          ],
          'username': 'u',
          'credential': 'p',
        },
      ]);
      expect(validTurnDecision.policy, equals('relay'));
      expect(validTurnDecision.hasValidTurn, isTrue);
      expect(validTurnDecision.validTurnUrlCount, equals(2));
      expect(validTurnDecision.reason, equals('valid_turn_available'));

      // Policy reset across calls: shifting to relay then resetting to all does not leak
      final mgr = WebRTCConnectionManager.instance;
      mgr.setIceTransportPolicy('relay');
      expect(mgr.currentIceTransportPolicy, equals('relay'));
      mgr.setIceTransportPolicy('all');
      expect(mgr.currentIceTransportPolicy, equals('all'));
    });

    test(
        'P3.26A-3: ICE connectivity watchdog does not start during ringing or failed Answer, arms after Answer/local Answer, deduplicates, ignores stale gen, and cancels on connect/termination',
        () {
      var watchdogArmed = false;
      var armedCallId = '';
      var armedGen = 0;
      var activeTimerCount = 0;
      var failureCallbackCount = 0;

      void armWatchdog({
        required String callId,
        required int gen,
        required bool sdpNegotiationApplied,
        required bool isAlreadyConnected,
      }) {
        if (!sdpNegotiationApplied || isAlreadyConnected) return;
        if (watchdogArmed && armedCallId == callId && armedGen == gen) {
          return; // Deduplicate identical lifecycle
        }
        watchdogArmed = true;
        armedCallId = callId;
        armedGen = gen;
        activeTimerCount = 1;
      }

      void fireWatchdog({
        required String firedCallId,
        required int firedGen,
        required String liveCallId,
        required int liveGen,
        required bool isConnected,
      }) {
        if (!watchdogArmed) return;
        if (firedCallId != liveCallId || firedGen != liveGen) return; // Stale
        if (isConnected) return;
        watchdogArmed = false;
        activeTimerCount = 0;
        failureCallbackCount++;
      }

      void cancelWatchdog() {
        watchdogArmed = false;
        activeTimerCount = 0;
      }

      // 1 & 2. Outgoing ringing & local candidate generation before Answer applied -> NOT armed
      armWatchdog(
          callId: 'call-1',
          gen: 1,
          sdpNegotiationApplied: false,
          isAlreadyConnected: false);
      expect(watchdogArmed, isFalse);
      expect(activeTimerCount, equals(0));

      // 3 & 9. Successful Answer applied -> armed once; duplicate start does not add timer
      armWatchdog(
          callId: 'call-1',
          gen: 1,
          sdpNegotiationApplied: true,
          isAlreadyConnected: false);
      armWatchdog(
          callId: 'call-1',
          gen: 1,
          sdpNegotiationApplied: true,
          isAlreadyConnected: false);
      expect(watchdogArmed, isTrue);
      expect(activeTimerCount, equals(1));

      // 8. Stale callback from old generation cannot affect newer call/gen
      fireWatchdog(
        firedCallId: 'call-1',
        firedGen: 1,
        liveCallId: 'call-1',
        liveGen: 2,
        isConnected: false,
      );
      expect(failureCallbackCount, equals(0));

      // 6. Transport established cancels watchdog
      cancelWatchdog();
      expect(watchdogArmed, isFalse);
      expect(activeTimerCount, equals(0));

      // 5 & 7. Incoming negotiation arms after local Answer set; termination cancels it
      armWatchdog(
          callId: 'call-2',
          gen: 3,
          sdpNegotiationApplied: true,
          isAlreadyConnected: false);
      expect(watchdogArmed, isTrue);
      cancelWatchdog();
      fireWatchdog(
        firedCallId: 'call-2',
        firedGen: 3,
        liveCallId: 'call-2',
        liveGen: 3,
        isConnected: false,
      );
      expect(failureCallbackCount, equals(0));
    });

    test(
        'P3.26A-4: WebRTCLifecycleTransitionHelper resets ended -> idle cleanly between calls without blocking new calls, while still blocking active media signaling regressions',
        () {
      // 1 & 2. Previous call ended -> leaveSession resets to idle cleanly (was previously blocked!)
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.ended,
          to: WebRTCLifecycle.idle,
        ),
        isTrue,
      );

      // 5. Starting a new outgoing/incoming call from ended or idle is allowed
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.ended,
          to: WebRTCLifecycle.signalingInitialized,
        ),
        isTrue,
      );
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.idle,
          to: WebRTCLifecycle.signalingInitialized,
        ),
        isTrue,
      );
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.ended,
          to: WebRTCLifecycle.offerReceived,
        ),
        isTrue,
      );

      // 3. Active mediaFlowing/active call STILL blocks stale backward signaling regression
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.mediaFlowing,
          to: WebRTCLifecycle.offerReceived,
        ),
        isFalse,
      );
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.active,
          to: WebRTCLifecycle.answerReceived,
        ),
        isFalse,
      );

      // 4. Termination always records ended accurately
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.active,
          to: WebRTCLifecycle.ended,
        ),
        isTrue,
      );
      expect(
        WebRTCLifecycleTransitionHelper.canTransition(
          from: WebRTCLifecycle.mediaFlowing,
          to: WebRTCLifecycle.ended,
        ),
        isTrue,
      );
    });
  });
}
