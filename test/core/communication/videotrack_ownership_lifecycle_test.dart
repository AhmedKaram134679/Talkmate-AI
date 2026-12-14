import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('J-B-R41 WebRTC VideoTrack Ownership & Lifecycle Regression', () {
    test(
      'periodic _startRtpAudioSnapshots fetchMediaState does not call getTransceivers() or getSenders()',
      () {
        final content = File(
          'lib/core/communication/communication_controller.dart',
        ).readAsStringSync();
        final startIdx = content.indexOf('void _startRtpAudioSnapshots(');
        expect(startIdx, greaterThan(-1));
        final endIdx = content.indexOf('return RtpAudioMediaState(', startIdx);
        expect(endIdx, greaterThan(startIdx));
        final block = content.substring(startIdx, endIdx);
        final codeOnly = block
            .split('\n')
            .where((line) => !line.trimLeft().startsWith('//'))
            .join('\n');

        expect(codeOnly.contains('capturedPc.getTransceivers()'), isFalse);
        expect(codeOnly.contains('capturedPc.getSenders()'), isFalse);
        expect(codeOnly.contains('capturedPc.getReceivers()'), isFalse);
        expect(codeOnly.contains('omitted_safe_ownership'), isTrue);
      },
    );

    test(
      'PeerConnectionObserver.onAddTrack retains receiver.track() in remoteTracks',
      () {
        final content = File(
          'third_party/flutter_webrtc/android/src/main/java/com/cloudwebrtc/webrtc/PeerConnectionObserver.java',
        ).readAsStringSync();
        final startIdx = content.indexOf(
          'public void onAddTrack(RtpReceiver receiver, MediaStream[] mediaStreams)',
        );
        expect(startIdx, greaterThan(-1));
        final block = content.substring(startIdx, startIdx + 700);

        expect(block.contains('remoteTracks.put(receivedTrack.id(), receivedTrack)'), isTrue);
      },
    );

    test(
      'FlutterRTCVideoRenderer.Dispose guards videoTrack.id() against IllegalStateException',
      () {
        final content = File(
          'third_party/flutter_webrtc/android/src/main/java/com/cloudwebrtc/webrtc/FlutterRTCVideoRenderer.java',
        ).readAsStringSync();
        final startIdx = content.indexOf('public void Dispose()');
        expect(startIdx, greaterThan(-1));
        final block = content.substring(startIdx, startIdx + 600);

        expect(block.contains('catch (IllegalStateException'), isTrue);
      },
    );
  });
}
