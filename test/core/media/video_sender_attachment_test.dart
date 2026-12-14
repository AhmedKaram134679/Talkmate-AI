import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/media/webrtc_connection_manager.dart';

class _FakeTrack extends Fake implements webrtc.MediaStreamTrack {
  _FakeTrack(this._id, {String kind = 'video'}) : _kind = kind;
  final String _id;
  final String _kind;

  @override
  String? get id => _id;

  @override
  String? get kind => _kind;
}

class _FakeMediaStream extends Fake implements webrtc.MediaStream {
  _FakeMediaStream(this._videoTracks);
  final List<webrtc.MediaStreamTrack> _videoTracks;

  @override
  List<webrtc.MediaStreamTrack> getVideoTracks() => _videoTracks;
}

class _FakeSender extends Fake implements webrtc.RTCRtpSender {
  _FakeSender(this._track, {this.throwOnReplace = false});
  webrtc.MediaStreamTrack? _track;
  final bool throwOnReplace;
  int replaceTrackCalls = 0;

  @override
  webrtc.MediaStreamTrack? get track => _track;

  @override
  Future<void> replaceTrack(webrtc.MediaStreamTrack? track) async {
    replaceTrackCalls++;
    if (throwOnReplace) {
      throw StateError('replaceTrack failed');
    }
    _track = track;
  }
}

class _FakeReceiver extends Fake implements webrtc.RTCRtpReceiver {
  _FakeReceiver(this._track);
  final webrtc.MediaStreamTrack? _track;

  @override
  webrtc.MediaStreamTrack? get track => _track;
}

class _FakeTransceiver extends Fake implements webrtc.RTCRtpTransceiver {
  _FakeTransceiver({
    required _FakeSender sender,
    required _FakeReceiver receiver,
    webrtc.TransceiverDirection direction = webrtc.TransceiverDirection.SendRecv,
  })  : _sender = sender,
        _receiver = receiver,
        _direction = direction;

  final _FakeSender _sender;
  final _FakeReceiver _receiver;
  webrtc.TransceiverDirection _direction;
  int setDirectionCalls = 0;

  @override
  webrtc.RTCRtpSender get sender => _sender;

  @override
  webrtc.RTCRtpReceiver get receiver => _receiver;

  @override
  Future<webrtc.TransceiverDirection?> getCurrentDirection() async => _direction;

  @override
  Future<void> setDirection(webrtc.TransceiverDirection direction) async {
    setDirectionCalls++;
    _direction = direction;
  }
}

class _FakePeerConnection extends Fake implements webrtc.RTCPeerConnection {
  _FakePeerConnection({
    List<_FakeTransceiver>? transceivers,
    List<_FakeSender>? senders,
    this.throwOnAddTransceiver = false,
  })  : _transceivers = transceivers ?? [],
        _senders = senders ?? [];

  final List<_FakeTransceiver> _transceivers;
  final List<_FakeSender> _senders;
  final bool throwOnAddTransceiver;
  int addTransceiverCalls = 0;

  @override
  Future<List<webrtc.RTCRtpTransceiver>> getTransceivers() async =>
      _transceivers;

  @override
  Future<List<webrtc.RTCRtpSender>> getSenders() async => _senders;

  @override
  Future<webrtc.RTCRtpTransceiver> addTransceiver({
    webrtc.MediaStreamTrack? track,
    webrtc.RTCRtpMediaType? kind,
    webrtc.RTCRtpTransceiverInit? init,
  }) async {
    addTransceiverCalls++;
    if (throwOnAddTransceiver) {
      throw StateError('addTransceiver failed');
    }
    final t = _FakeTransceiver(
      sender: _FakeSender(track),
      receiver: _FakeReceiver(_FakeTrack('rx-${track?.id ?? 'v'}')),
      direction: init?.direction ?? webrtc.TransceiverDirection.SendRecv,
    );
    _transceivers.add(t);
    return t;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WebRTCConnectionManager.upgradeVideoForPeers (Phase J-B-R9)', () {
    test('returns empty set when localStream is null or has no video tracks',
        () async {
      final manager = WebRTCConnectionManager.instance;
      expect(await manager.upgradeVideoForPeerConnections({}, null), isEmpty);
      expect(
        await manager.upgradeVideoForPeerConnections({}, _FakeMediaStream([])),
        isEmpty,
      );
    });

    test('reuses existing video sender with matching track without renegotiation',
        () async {
      final manager = WebRTCConnectionManager.instance;
      final track = _FakeTrack('v-1');
      final sender = _FakeSender(track);
      final audioSender = _FakeSender(_FakeTrack('a-1', kind: 'audio'));
      final pc = _FakePeerConnection(
        transceivers: [
          _FakeTransceiver(
              sender: audioSender,
              receiver: _FakeReceiver(_FakeTrack('rx-a', kind: 'audio'))),
          _FakeTransceiver(
              sender: sender, receiver: _FakeReceiver(_FakeTrack('rx-v'))),
        ],
      );

      final needsReneg = await manager.upgradeVideoForPeerConnections(
        {'peer-1': pc},
        _FakeMediaStream([track]),
      );

      expect(needsReneg, isEmpty);
      expect(sender.replaceTrackCalls, 0);
      expect(pc.addTransceiverCalls, 0);
      expect(audioSender.replaceTrackCalls, 0);
    });

    test('replaces track on existing video sender with different track without renegotiation',
        () async {
      final manager = WebRTCConnectionManager.instance;
      final oldTrack = _FakeTrack('v-old');
      final newTrack = _FakeTrack('v-new');
      final sender = _FakeSender(oldTrack);
      final pc = _FakePeerConnection(
        transceivers: [
          _FakeTransceiver(
              sender: sender, receiver: _FakeReceiver(_FakeTrack('rx-v'))),
        ],
      );

      final needsReneg = await manager.upgradeVideoForPeerConnections(
        {'peer-1': pc},
        _FakeMediaStream([newTrack]),
      );

      expect(needsReneg, isEmpty);
      expect(sender.replaceTrackCalls, 1);
      expect(sender.track?.id, 'v-new');
      expect(pc.addTransceiverCalls, 0);
    });

    test('reuses existing video transceiver with null sender.track via replaceTrack',
        () async {
      final manager = WebRTCConnectionManager.instance;
      final track = _FakeTrack('v-1');
      final sender = _FakeSender(null);
      final pc = _FakePeerConnection(
        transceivers: [
          _FakeTransceiver(
            sender: sender,
            receiver: _FakeReceiver(_FakeTrack('rx-v', kind: 'video')),
            direction: webrtc.TransceiverDirection.SendRecv,
          ),
        ],
      );

      final needsReneg = await manager.upgradeVideoForPeerConnections(
        {'peer-1': pc},
        _FakeMediaStream([track]),
      );

      expect(needsReneg, isEmpty);
      expect(sender.replaceTrackCalls, 1);
      expect(sender.track?.id, 'v-1');
      expect(pc.addTransceiverCalls, 0);
    });

    test('updates RecvOnly video transceiver to SendRecv and marks peer for renegotiation',
        () async {
      final manager = WebRTCConnectionManager.instance;
      final track = _FakeTrack('v-1');
      final sender = _FakeSender(null);
      final transceiver = _FakeTransceiver(
        sender: sender,
        receiver: _FakeReceiver(_FakeTrack('rx-v', kind: 'video')),
        direction: webrtc.TransceiverDirection.RecvOnly,
      );
      final pc = _FakePeerConnection(transceivers: [transceiver]);

      final needsReneg = await manager.upgradeVideoForPeerConnections(
        {'peer-1': pc},
        _FakeMediaStream([track]),
      );

      expect(needsReneg, {'peer-1'});
      expect(sender.replaceTrackCalls, 1);
      expect(transceiver.setDirectionCalls, 1);
      expect(await transceiver.getCurrentDirection(),
          webrtc.TransceiverDirection.SendRecv);
      expect(pc.addTransceiverCalls, 0);
    });

    test('adds SendRecv transceiver when missing and is idempotent on repeat',
        () async {
      final manager = WebRTCConnectionManager.instance;
      final track = _FakeTrack('v-1');
      final pc = _FakePeerConnection();
      final stream = _FakeMediaStream([track]);

      final first =
          await manager.upgradeVideoForPeerConnections({'peer-1': pc}, stream);
      expect(first, {'peer-1'});
      expect(pc.addTransceiverCalls, 1);

      final second =
          await manager.upgradeVideoForPeerConnections({'peer-1': pc}, stream);
      expect(second, isEmpty);
      expect(pc.addTransceiverCalls, 1);
    });

    test('isolates per-peer errors so remaining peers still succeed', () async {
      final manager = WebRTCConnectionManager.instance;
      final track = _FakeTrack('v-1');
      final failingPc = _FakePeerConnection(throwOnAddTransceiver: true);
      final failingReplaceSender =
          _FakeSender(_FakeTrack('v-old'), throwOnReplace: true);
      final failingReplacePc = _FakePeerConnection(
        transceivers: [
          _FakeTransceiver(
            sender: failingReplaceSender,
            receiver: _FakeReceiver(_FakeTrack('rx-v')),
          ),
        ],
      );
      final healthyPc = _FakePeerConnection();

      final needsReneg = await manager.upgradeVideoForPeerConnections(
        {
          'peer-fail-add': failingPc,
          'peer-fail-replace': failingReplacePc,
          'peer-ok': healthyPc,
        },
        _FakeMediaStream([track]),
      );

      expect(needsReneg, {'peer-ok'});
      expect(failingReplaceSender.replaceTrackCalls, 1);
      expect(healthyPc.addTransceiverCalls, 1);
    });
  });
}
