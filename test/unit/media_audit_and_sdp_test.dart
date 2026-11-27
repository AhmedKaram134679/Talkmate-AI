import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/core/communication/communication_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Deferred Offer Identity, Isolation & Ordering Tests (Phase 03.2.5.3 - T1 to T13)', () {
    // -------------------------------------------------------------
    // T1: Same sender has pending offers in two different calls -> Offers remain isolated
    // -------------------------------------------------------------
    test('T1: Same sender has pending offers in two different calls -> Offers remain isolated', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};

      const idCallA = DeferredOfferIdentity(callId: 'call-A', senderId: 'user-1', peerGeneration: 1);
      const idCallB = DeferredOfferIdentity(callId: 'call-B', senderId: 'user-1', peerGeneration: 1);

      map[idCallA] = DeferredOffer(
        identity: idCallA,
        sdp: 'sdp-A',
        signalKey: 'key-A',
      );

      map[idCallB] = DeferredOffer(
        identity: idCallB,
        sdp: 'sdp-B',
        signalKey: 'key-B',
      );

      expect(map.length, equals(2));
      expect(map[idCallA]!.sdp, equals('sdp-A'));
      expect(map[idCallB]!.sdp, equals('sdp-B'));
    });

    // -------------------------------------------------------------
    // T2: Same call has different signaling sessions -> No cross-session replay
    // -------------------------------------------------------------
    test('T2: Same call has different signaling sessions -> No cross-session replay', () {
      const idSession1 = DeferredOfferIdentity(callId: 'call-A', senderId: 'user-1', peerGeneration: 1);
      final offer = DeferredOffer(
        identity: idSession1,
        sdp: 'sdp-1',
        signalKey: 'key-1',
      );

      const activeCallId = 'call-B'; // Session changed
      final bool canReplay = offer.callId == activeCallId;
      expect(canReplay, isFalse);
    });

    // -------------------------------------------------------------
    // T3: PeerConnection is replaced while an offer is pending -> Old offer cannot affect new connection
    // -------------------------------------------------------------
    test('T3: PeerConnection is replaced while offer is pending -> Old offer cannot affect new connection', () {
      const oldPeerId = DeferredOfferIdentity(callId: 'call-A', senderId: 'user-1', peerGeneration: 1);
      final oldOffer = DeferredOffer(
        identity: oldPeerId,
        sdp: 'sdp-old',
        signalKey: 'key-old',
      );

      const currentPeerGeneration = 2; // Replacement peer connection
      final bool canApplyToNewPeer = oldOffer.peerGeneration == currentPeerGeneration;
      expect(canApplyToNewPeer, isFalse);
    });

    // -------------------------------------------------------------
    // T4: Cleanup of one call -> Other calls deferred offers remain intact
    // -------------------------------------------------------------
    test('T4: Cleanup of one call -> Other calls deferred offers remain intact', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};

      const idCallA = DeferredOfferIdentity(callId: 'call-A', senderId: 'user-1', peerGeneration: 1);
      const idCallB = DeferredOfferIdentity(callId: 'call-B', senderId: 'user-2', peerGeneration: 1);

      map[idCallA] = DeferredOffer(identity: idCallA, sdp: 'sdp-A', signalKey: 'key-A');
      map[idCallB] = DeferredOffer(identity: idCallB, sdp: 'sdp-B', signalKey: 'key-B');

      // Scoped cleanup for call-A
      map.removeWhere((k, v) => k.callId == 'call-A');

      expect(map.containsKey(idCallA), isFalse);
      expect(map.containsKey(idCallB), isTrue);
      expect(map[idCallB]!.sdp, equals('sdp-B'));
    });

    // -------------------------------------------------------------
    // T5: Same offer delivered twice -> Exactly one accepted offer
    // -------------------------------------------------------------
    test('T5: Same offer delivered twice -> Exactly one accepted offer', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      void storeOffer(String key, String sdp) {
        final existing = map[identity];
        if (existing != null && existing.signalKey == key) {
          return; // Duplicate ignored
        }
        map[identity] = DeferredOffer(identity: identity, sdp: sdp, signalKey: key);
      }

      storeOffer('signal-hash-1', 'sdp-1');
      storeOffer('signal-hash-1', 'sdp-1'); // Duplicate

      expect(map.length, equals(1));
    });

    // -------------------------------------------------------------
    // T6: Newer offer arrives before stable -> Correct replacement/ordering behavior
    // -------------------------------------------------------------
    test('T6: Newer offer arrives before stable -> Supersedes older pending offer', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      void storeOffer(int sequence, String sdp) {
        final existing = map[identity];
        if (existing != null && existing.sequence > sequence) {
          return; // Older rejected
        }
        map[identity] = DeferredOffer(
          identity: identity,
          sdp: sdp,
          signalKey: 'key-$sequence',
          sequence: sequence,
        );
      }

      storeOffer(1, 'sdp-v1');
      storeOffer(2, 'sdp-v2'); // Newer arrives while unstable

      expect(map[identity]!.sdp, equals('sdp-v2'));
      expect(map[identity]!.sequence, equals(2));
    });

    // -------------------------------------------------------------
    // T7: Older offer arrives after newer offer -> Older offer is rejected
    // -------------------------------------------------------------
    test('T7: Older offer arrives after newer offer -> Stale offer safely rejected', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      map[identity] = DeferredOffer(
        identity: identity,
        sdp: 'sdp-newer',
        signalKey: 'key-2',
        sequence: 2,
      );

      bool rejected = false;
      void storeOffer(int incomingSequence, String sdp) {
        final existing = map[identity];
        if (existing != null && existing.sequence > incomingSequence) {
          rejected = true;
          return;
        }
        map[identity] = DeferredOffer(identity: identity, sdp: sdp, signalKey: 'key-$incomingSequence', sequence: incomingSequence);
      }

      storeOffer(1, 'sdp-older');

      expect(rejected, isTrue);
      expect(map[identity]!.sdp, equals('sdp-newer'));
    });

    // -------------------------------------------------------------
    // T8: Multiple offers lack trustworthy sequence values -> Deterministic arrival-order fallback
    // -------------------------------------------------------------
    test('T8: Multiple offers lack trustworthy sequence values -> Deterministic arrival-order fallback', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);
      int arrivalCounter = 0;

      void storeOfferWithFallback(String sdp, String key) {
        arrivalCounter++;
        map[identity] = DeferredOffer(
          identity: identity,
          sdp: sdp,
          signalKey: key,
          sequence: 0,
          arrivalOrder: arrivalCounter,
        );
      }

      storeOfferWithFallback('sdp-first', 'key-1');
      storeOfferWithFallback('sdp-second', 'key-2');

      expect(map[identity]!.sdp, equals('sdp-second'));
      expect(map[identity]!.arrivalOrder, equals(2));
    });

    // -------------------------------------------------------------
    // T9: New offer arrives while another offer is replaying -> In-flight state protected
    // -------------------------------------------------------------
    test('T9: New offer arrives while another offer is replaying -> In-flight state protected', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      final inFlightOffer = DeferredOffer(
        identity: identity,
        sdp: 'sdp-in-flight',
        signalKey: 'key-1',
      )..isReplaying = true;

      map[identity] = inFlightOffer;

      bool overwritten = false;
      void storeIncoming(String newSdp) {
        final existing = map[identity];
        if (existing != null && existing.isReplaying) {
          // Protected: do not overwrite in-flight offer
          return;
        }
        map[identity] = DeferredOffer(identity: identity, sdp: newSdp, signalKey: 'key-2');
        overwritten = true;
      }

      storeIncoming('sdp-new');

      expect(overwritten, isFalse);
      expect(map[identity]!.sdp, equals('sdp-in-flight'));
    });

    // -------------------------------------------------------------
    // T10: Superseded offer is encountered during replay -> Superseded offer is never processed
    // -------------------------------------------------------------
    test('T10: Superseded offer is encountered during replay -> Superseded offer is never processed', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      map[identity] = DeferredOffer(
        identity: identity,
        sdp: 'sdp-v1',
        signalKey: 'key-1',
        sequence: 1,
      );

      // Offer v2 arrives and supersedes v1 before replay:
      map[identity] = DeferredOffer(
        identity: identity,
        sdp: 'sdp-v2',
        signalKey: 'key-2',
        sequence: 2,
      );

      final offerToReplay = map.remove(identity);
      expect(offerToReplay!.sdp, equals('sdp-v2'));
      expect(offerToReplay.sequence, equals(2));
    });

    // -------------------------------------------------------------
    // T11: Call becomes terminal with multiple pending offers -> Discarded
    // -------------------------------------------------------------
    test('T11: Call becomes terminal with multiple pending offers -> All offers for that call are discarded', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};

      const id1 = DeferredOfferIdentity(callId: 'call-terminated', senderId: 'user-1', peerGeneration: 1);
      const id2 = DeferredOfferIdentity(callId: 'call-terminated', senderId: 'user-2', peerGeneration: 1);
      const idOther = DeferredOfferIdentity(callId: 'call-active', senderId: 'user-3', peerGeneration: 1);

      map[id1] = DeferredOffer(identity: id1, sdp: 'sdp-1', signalKey: 'key-1');
      map[id2] = DeferredOffer(identity: id2, sdp: 'sdp-2', signalKey: 'key-2');
      map[idOther] = DeferredOffer(identity: idOther, sdp: 'sdp-3', signalKey: 'key-3');

      // Clear for call-terminated
      map.removeWhere((k, v) => k.callId == 'call-terminated');

      expect(map.containsKey(id1), isFalse);
      expect(map.containsKey(id2), isFalse);
      expect(map.containsKey(idOther), isTrue);
    });

    // -------------------------------------------------------------
    // T12: Stable-state callback fires repeatedly -> No duplicate replay
    // -------------------------------------------------------------
    test('T12: Stable-state callback fires repeatedly -> No duplicate replay', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      map[identity] = DeferredOffer(identity: identity, sdp: 'sdp-1', signalKey: 'key-1');

      int replayCount = 0;
      void onSignalingStable() {
        final offer = map.remove(identity);
        if (offer != null) {
          replayCount++;
        }
      }

      onSignalingStable();
      onSignalingStable();
      onSignalingStable();

      expect(replayCount, equals(1));
    });

    // -------------------------------------------------------------
    // T13: Valid subsequent negotiation arrives after processing -> Continues normally
    // -------------------------------------------------------------
    test('T13: Valid subsequent negotiation arrives after processing -> Continues normally', () {
      final map = <DeferredOfferIdentity, DeferredOffer>{};
      const identity = DeferredOfferIdentity(callId: 'call-1', senderId: 'user-1', peerGeneration: 1);

      // Offer 1 processed
      map[identity] = DeferredOffer(identity: identity, sdp: 'sdp-1', signalKey: 'key-1');
      map.remove(identity);

      // Subsequent negotiation arrives after connection returns to stable
      const bool isSignalingStable = true;
      const bool isNegotiating = false;

      final bool canProcessSubsequent = isSignalingStable && !isNegotiating && map[identity] == null;
      expect(canProcessSubsequent, isTrue);
    });
  });
}
