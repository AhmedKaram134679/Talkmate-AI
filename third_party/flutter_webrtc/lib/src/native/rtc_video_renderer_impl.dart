import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:webrtc_interface/webrtc_interface.dart';

import '../helper.dart';
import '../video_renderer_extension.dart' show AudioControl;
import 'utils.dart';

class RTCVideoRenderer extends ValueNotifier<RTCVideoValue>
    implements VideoRenderer, AudioControl {
  static int _jbr39RendererSeq = 0;
  static int _jbr39OpSeq = 0;
  static void Function(String eventName, Map<String, Object?> payload)?
      jbr39DiagSink;

  RTCVideoRenderer()
      : _jbr39RendererId = 'r-${++_jbr39RendererSeq}',
        super(RTCVideoValue.empty);

  final String _jbr39RendererId;
  Completer? _initializing;
  int? _textureId;
  bool _disposed = false;
  MediaStream? _srcObject;
  StreamSubscription<dynamic>? _eventSubscription;

  String get diagRendererId => _jbr39RendererId;

  void _emitJbr39(String eventName, Map<String, Object?> payload) {
    try {
      final enriched = <String, Object?>{
        'ts_utc': DateTime.now().toUtc().toIso8601String(),
        'renderer_id': _jbr39RendererId,
        'obj_id': identityHashCode(this).toRadixString(16),
        ...payload,
      };
      jbr39DiagSink?.call(eventName, enriched);
      final kv = enriched.entries.map((e) => '${e.key}=${e.value}').join(' ');
      debugPrint('[CALL_DIAG] $eventName: $kv');
    } catch (_) {
      // Diagnostic logging must never interrupt call execution.
    }
  }

  @override
  Future<void> initialize() async {
    final opId = 'jbr39-dart-${++_jbr39OpSeq}';
    final sw = Stopwatch()..start();
    _emitJbr39('JBR39_DART_RENDERER_INIT_START', {
      'op_id': opId,
      'already_initializing': _initializing != null,
      'texture_id': _textureId,
      'disposed': _disposed,
    });
    if (_initializing != null) {
      await _initializing!.future;
      _emitJbr39('JBR39_DART_RENDERER_INIT_DONE', {
        'op_id': opId,
        'texture_id': _textureId,
        'reused_inflight': true,
        'duration_ms': sw.elapsedMilliseconds,
      });
      return;
    }
    _initializing = Completer();
    try {
      _emitJbr39('JBR39_DART_RENDERER_INIT_MC_START', {'op_id': opId});
      final response = await WebRTC.invokeMethod('createVideoRenderer', {});
      _textureId = response['textureId'];
      _eventSubscription = EventChannel('FlutterWebRTC/Texture$textureId')
          .receiveBroadcastStream()
          .listen(eventListener, onError: errorListener);
      _initializing!.complete(null);
      _emitJbr39('JBR39_DART_RENDERER_INIT_DONE', {
        'op_id': opId,
        'texture_id': _textureId,
        'reused_inflight': false,
        'duration_ms': sw.elapsedMilliseconds,
      });
    } catch (e) {
      _emitJbr39('JBR39_DART_RENDERER_INIT_ERROR', {
        'op_id': opId,
        'texture_id': _textureId,
        'error_type': e.runtimeType.toString(),
        'error_msg': e.toString(),
        'duration_ms': sw.elapsedMilliseconds,
      });
      rethrow;
    }
  }

  @override
  int get videoWidth => value.width.toInt();

  @override
  int get videoHeight => value.height.toInt();

  @override
  int? get textureId => _textureId;

  @override
  MediaStream? get srcObject => _srcObject;

  @override
  Function? onResize;

  @override
  Function? onFirstFrameRendered;

  @override
  set srcObject(MediaStream? stream) {
    final opId = 'jbr39-dart-${++_jbr39OpSeq}';
    final prevStream = _srcObject;
    final currentTexId = textureId;
    _emitJbr39('JBR39_DART_SRC_OBJECT_SET_ENTER', {
      'op_id': opId,
      'texture_id': currentTexId,
      'prev_stream_id': prevStream?.id ?? 'null',
      'new_stream_id': stream?.id ?? 'null',
      'prev_owner_tag': prevStream?.ownerTag ?? 'null',
      'new_owner_tag': stream?.ownerTag ?? 'null',
      'initialized': currentTexId != null,
      'disposed': _disposed,
      'stream_null': stream == null,
    });
    if (_disposed) {
      _emitJbr39('JBR39_DART_SRC_OBJECT_SET_REJECTED', {
        'op_id': opId,
        'reason': 'disposed',
        'texture_id': currentTexId,
      });
      throw 'Can\'t set srcObject: The RTCVideoRenderer is disposed';
    }
    if (textureId == null) {
      _emitJbr39('JBR39_DART_SRC_OBJECT_SET_REJECTED', {
        'op_id': opId,
        'reason': 'texture_id_null',
      });
      throw 'Call initialize before setting the stream';
    }
    _srcObject = stream;
    final sw = Stopwatch()..start();
    _emitJbr39('JBR39_DART_SRC_OBJECT_MC_START', {
      'op_id': opId,
      'texture_id': currentTexId,
      'stream_id': stream?.id ?? '',
      'owner_tag': stream?.ownerTag ?? '',
    });
    WebRTC.invokeMethod('videoRendererSetSrcObject', <String, dynamic>{
      'textureId': textureId,
      'streamId': stream?.id ?? '',
      'ownerTag': stream?.ownerTag ?? ''
    }).then((_) {
      _emitJbr39('JBR39_DART_SRC_OBJECT_MC_DONE', {
        'op_id': opId,
        'texture_id': currentTexId,
        'stream_id': stream?.id ?? '',
        'duration_ms': sw.elapsedMilliseconds,
        'success': true,
      });
      value = (stream == null)
          ? RTCVideoValue.empty
          : value.copyWith(renderVideo: renderVideo);
    }).catchError((e) {
      _emitJbr39('JBR39_DART_SRC_OBJECT_MC_ERROR', {
        'op_id': opId,
        'texture_id': currentTexId,
        'stream_id': stream?.id ?? '',
        'duration_ms': sw.elapsedMilliseconds,
        'error_type': e.runtimeType.toString(),
        'error_msg': e is PlatformException ? (e.message ?? e.toString()) : e.toString(),
      });
      print('Got exception for RTCVideoRenderer::setSrcObject: ${e.message}');
    }, test: (e) => e is PlatformException);
  }

  Future<void> setSrcObject({MediaStream? stream, String? trackId}) async {
    if (_disposed) {
      throw 'Can\'t set srcObject: The RTCVideoRenderer is disposed';
    }
    if (_textureId == null) throw 'Call initialize before setting the stream';
    _srcObject = stream;
    var oldTextureId = _textureId;
    try {
      await WebRTC.invokeMethod('videoRendererSetSrcObject', <String, dynamic>{
        'textureId': _textureId,
        'streamId': stream?.id ?? '',
        'ownerTag': stream?.ownerTag ?? '',
        'trackId': trackId ?? '0'
      });
      value = (stream == null)
          ? RTCVideoValue.empty
          : value.copyWith(renderVideo: renderVideo);
    } on PlatformException catch (e) {
      throw 'Got exception for RTCVideoRenderer::setSrcObject: textureId $oldTextureId [disposed: $_disposed] with stream ${stream?.id}, error: ${e.message}';
    }
  }

  @override
  Future<void> dispose() async {
    final opId = 'jbr39-dart-${++_jbr39OpSeq}';
    final sw = Stopwatch()..start();
    final texId = _textureId;
    _emitJbr39('JBR39_DART_RENDERER_DISPOSE_ENTER', {
      'op_id': opId,
      'texture_id': texId,
      'stream_id': _srcObject?.id ?? 'null',
      'owner_tag': _srcObject?.ownerTag ?? 'null',
      'already_disposed': _disposed,
    });
    if (_disposed) return;
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    _emitJbr39('JBR39_DART_RENDERER_DISPOSE_SUB_CANCEL_DONE', {
      'op_id': opId,
      'texture_id': texId,
    });
    if (_textureId != null) {
      try {
        _emitJbr39('JBR39_DART_RENDERER_DISPOSE_MC_START', {
          'op_id': opId,
          'texture_id': _textureId,
        });
        await WebRTC.invokeMethod('videoRendererDispose', <String, dynamic>{
          'textureId': _textureId,
        });
        _textureId = null;
        _disposed = true;
        _emitJbr39('JBR39_DART_RENDERER_DISPOSE_MC_DONE', {
          'op_id': opId,
          'texture_id': texId,
          'duration_ms': sw.elapsedMilliseconds,
          'success': true,
        });
      } on PlatformException catch (e) {
        _emitJbr39('JBR39_DART_RENDERER_DISPOSE_MC_ERROR', {
          'op_id': opId,
          'texture_id': texId,
          'duration_ms': sw.elapsedMilliseconds,
          'error_type': e.runtimeType.toString(),
          'error_msg': e.message ?? e.toString(),
        });
        throw 'Failed to RTCVideoRenderer::dispose: ${e.message}';
      }
    }

    return super.dispose();
  }

  void eventListener(dynamic event) {
    if (_disposed) return;
    final Map<dynamic, dynamic> map = event;
    switch (map['event']) {
      case 'didTextureChangeRotation':
        value =
            value.copyWith(rotation: map['rotation'], renderVideo: renderVideo);
        onResize?.call();
        break;
      case 'didTextureChangeVideoSize':
        value = value.copyWith(
            width: 0.0 + map['width'],
            height: 0.0 + map['height'],
            renderVideo: renderVideo);
        onResize?.call();
        break;
      case 'didFirstFrameRendered':
        value = value.copyWith(renderVideo: renderVideo);
        onFirstFrameRendered?.call();
        break;
    }
  }

  void errorListener(Object obj) {
    if (obj is Exception) {
      throw obj;
    }
  }

  @override
  bool get renderVideo => _textureId != null && _srcObject != null;

  @override
  bool get muted => _srcObject?.getAudioTracks()[0].muted ?? true;

  @override
  set muted(bool mute) {
    if (_disposed) {
      throw Exception('Can\'t be muted: The RTCVideoRenderer is disposed');
    }
    if (_srcObject == null) {
      throw Exception('Can\'t be muted: The MediaStream is null');
    }
    if (_srcObject!.ownerTag != 'local') {
      throw Exception(
          'You\'re trying to mute a remote track, this is not supported');
    }
    if (_srcObject!.getAudioTracks().isEmpty) {
      throw Exception('Can\'t be muted: The MediaStreamTrack(audio) is empty');
    }

    Helper.setMicrophoneMute(mute, _srcObject!.getAudioTracks()[0]);
  }

  @override
  Future<bool> audioOutput(String deviceId) async {
    try {
      await Helper.selectAudioOutput(deviceId);
    } catch (e) {
      print('Helper.selectAudioOutput ${e.toString()}');
      return false;
    }
    return true;
  }

  @override
  Future<void> setVolume(double value) async {
    try {
      if (_srcObject == null) {
        throw Exception('Can\'t set volume: The MediaStream is null');
      }
      for (MediaStreamTrack track in _srcObject!.getAudioTracks()) {
        await Helper.setVolume(value, track);
      }
    } catch (e) {
      print('Helper.setVolume ${e.toString()}');
    }
  }
}
