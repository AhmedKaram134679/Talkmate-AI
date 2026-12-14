import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/core/media/webrtc_connection_manager.dart';

void main() {
  group('WebRTCConnectionManager.formatVideoRtpReport', () {
    test('1. ignores audio reports', () {
      final line = WebRTCConnectionManager.formatVideoRtpReport(
        callId: 'c1',
        peerId: 'p1',
        pcId: 'pc1',
        type: 'inbound-rtp',
        values: {'kind': 'audio', 'bytesReceived': 100},
      );
      expect(line, isNull);
    });

    test('2. ignores non-rtp reports', () {
      final line = WebRTCConnectionManager.formatVideoRtpReport(
        callId: 'c1',
        peerId: 'p1',
        pcId: 'pc1',
        type: 'candidate-pair',
        values: {'kind': 'video'},
      );
      expect(line, isNull);
    });

    test('3. formats inbound video report with missing fields as na', () {
      final line = WebRTCConnectionManager.formatVideoRtpReport(
        callId: 'c1',
        peerId: 'p1',
        pcId: 'pc1',
        type: 'inbound-rtp',
        values: {'kind': 'video', 'bytesReceived': 2048, 'framesDecoded': 30},
      );
      expect(line, isNotNull);
      expect(line, contains('VIDEO_RTP_SNAPSHOT: callId=c1, peer=p1, pcId=pc1, type=inbound-rtp'));
      expect(line, contains('bytesReceived=2048'));
      expect(line, contains('framesDecoded=30'));
      expect(line, contains('framesDropped=na'));
      expect(line, contains('width=na, height=na'));
    });

    test('4. formats outbound video report with dimensions', () {
      final line = WebRTCConnectionManager.formatVideoRtpReport(
        callId: 'c1',
        peerId: 'p1',
        pcId: 'pc1',
        type: 'outbound-rtp',
        values: {
          'kind': 'video',
          'bytesSent': 4096,
          'framesSent': 60,
          'frameWidth': 1280,
          'frameHeight': 720,
        },
      );
      expect(line, isNotNull);
      expect(line, contains('bytesSent=4096'));
      expect(line, contains('framesSent=60'));
      expect(line, contains('width=1280, height=720'));
    });
  });
}
