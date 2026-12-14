import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

/// Minimal testable harness mirroring `WebRTCConnectionManager.ensureCalleeAudioReadyForAnswer`
/// and `CommunicationController` answer-gate ordering.
class _FakeAudioReadinessHarness {
  bool hasPeer = true;
  bool peerDisposed = false;
  bool hasAudioTrack = false;
  bool hasVideoTrack = false;
  int initCallCount = 0;
  int bindCallCount = 0;
  int createAnswerCallCount = 0;
  bool setSendRecvCalled = false;

  Future<void>? _pendingInit;

  Future<void> Function()? onInitAudio;
  Future<bool> Function()? onBindAudio;

  Future<bool> ensureCalleeAudioReadyForAnswer() async {
    if (!hasPeer || peerDisposed) return false;

    final hadTrackBefore = hasAudioTrack;
    if (!hadTrackBefore) {
      try {
        final inFlight = _pendingInit;
        if (inFlight != null) {
          await inFlight;
        } else {
          initCallCount++;
          final future = (onInitAudio ?? () async {
            hasAudioTrack = true;
          })();
          _pendingInit = future;
          try {
            await future;
          } finally {
            if (identical(_pendingInit, future)) {
              _pendingInit = null;
            }
          }
        }
      } catch (_) {
        return false;
      }
    }

    if (!hasAudioTrack) {
      return false;
    }

    bindCallCount++;
    final bound = await (onBindAudio ?? () async {
      setSendRecvCalled = true;
      return true;
    })();
    return bound;
  }

  Future<bool> finalizeAnswer() async {
    final ready = await ensureCalleeAudioReadyForAnswer();
    if (!ready) {
      return false;
    }
    createAnswerCallCount++;
    return true;
  }
}

void main() {
  group('Callee audio readiness before createAnswer (Phase 03.38-BD-F)', () {
    test('reuses existing audio track without reinitializing', () async {
      final h = _FakeAudioReadinessHarness()..hasAudioTrack = true;

      final ok = await h.finalizeAnswer();

      expect(ok, isTrue);
      expect(h.initCallCount, 0);
      expect(h.bindCallCount, 1);
      expect(h.setSendRecvCalled, isTrue);
      expect(h.createAnswerCallCount, 1);
    });

    test('initializes missing audio track before binding and createAnswer',
        () async {
      final order = <String>[];
      final h = _FakeAudioReadinessHarness();
      h.onInitAudio = () async {
        order.add('init');
        h.hasAudioTrack = true;
      };
      h.onBindAudio = () async {
        order.add('bind');
        h.setSendRecvCalled = true;
        return true;
      };

      final ok = await h.finalizeAnswer();

      expect(ok, isTrue);
      expect(order, ['init', 'bind']);
      expect(h.initCallCount, 1);
      expect(h.bindCallCount, 1);
      expect(h.createAnswerCallCount, 1);
    });

    test('preserves existing video track during audio initialization', () async {
      final h = _FakeAudioReadinessHarness()..hasVideoTrack = true;

      final ok = await h.finalizeAnswer();

      expect(ok, isTrue);
      expect(h.hasAudioTrack, isTrue);
      expect(h.hasVideoTrack, isTrue);
    });

    test('fails safely when initialization returns no audio track', () async {
      final h = _FakeAudioReadinessHarness();
      h.onInitAudio = () async {
        h.hasAudioTrack = false;
      };

      final ok = await h.finalizeAnswer();

      expect(ok, isFalse);
      expect(h.bindCallCount, 0);
      expect(h.setSendRecvCalled, isFalse);
      expect(h.createAnswerCallCount, 0);
    });

    test('permission or init failure does not force SendRecv or createAnswer',
        () async {
      final h = _FakeAudioReadinessHarness();
      h.onInitAudio = () async {
        throw Exception('Permission denied');
      };

      final ok = await h.finalizeAnswer();

      expect(ok, isFalse);
      expect(h.bindCallCount, 0);
      expect(h.setSendRecvCalled, isFalse);
      expect(h.createAnswerCallCount, 0);

      // Verify lock was released and subsequent retry can succeed
      h.onInitAudio = () async {
        h.hasAudioTrack = true;
      };
      final retryOk = await h.finalizeAnswer();
      expect(retryOk, isTrue);
    });

    test('binding failure prevents createAnswer', () async {
      final h = _FakeAudioReadinessHarness()..hasAudioTrack = true;
      h.onBindAudio = () async => false;

      final ok = await h.finalizeAnswer();

      expect(ok, isFalse);
      expect(h.createAnswerCallCount, 0);
    });

    test('concurrent readiness requests deduplicate audio initialization',
        () async {
      final initCompleter = Completer<void>();
      final h = _FakeAudioReadinessHarness();
      h.onInitAudio = () async {
        await initCompleter.future;
        h.hasAudioTrack = true;
      };

      final f1 = h.ensureCalleeAudioReadyForAnswer();
      final f2 = h.ensureCalleeAudioReadyForAnswer();
      initCompleter.complete();

      final results = await Future.wait([f1, f2]);
      expect(results, [true, true]);
      expect(h.initCallCount, 1);
      expect(h.bindCallCount, 2);
    });
  });
}
