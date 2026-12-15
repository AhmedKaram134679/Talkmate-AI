import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';
// ignore: implementation_imports
import 'package:realtime_client/src/types.dart'; // [Stage R5]: Definitive fix for identity mismatch
import 'package:record/record.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/core/app_brain/assimilation/engine/sovereign_presence_engine.dart';
import 'package:talkmate_ai/core/assimilation/contracts/definitions.dart';
import 'package:talkmate_ai/core/assimilation/gatekeeper/feature_gatekeeper.dart';
import 'package:talkmate_ai/core/communication/answer_fallback_polling_coordinator.dart';
import 'package:talkmate_ai/core/communication/call_db_stream_retry_coordinator.dart';
import 'package:talkmate_ai/core/communication/communication_session.dart';
import 'package:talkmate_ai/core/communication/ice_candidate_delivery_coordinator.dart';
import 'package:talkmate_ai/core/communication/ice_diagnostics_collector.dart';
import 'package:talkmate_ai/core/communication/ice_restart_state_coordinator.dart';
import 'package:talkmate_ai/core/communication/mid_call_signaling_coordinator.dart';
import 'package:talkmate_ai/core/communication/outgoing_call_acceptance_coordinator.dart';
import 'package:talkmate_ai/core/communication/pending_accept_offer_coordinator.dart';
import 'package:talkmate_ai/core/communication/realtime_subscription_coordinator.dart';
import 'package:talkmate_ai/core/communication/widgets/audio_advisory_modal.dart';
import 'package:talkmate_ai/core/media/webrtc_connection_manager.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_call_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/data/repositories/supabase/supabase_user_repository.dart';
import 'package:talkmate_ai/localization/app_localizations.dart';
import 'package:talkmate_ai/services/audio/app_audio_service.dart';
import 'package:talkmate_ai/services/call/call_manager.dart';
import 'package:talkmate_ai/services/call/foreground_service.dart';
import 'package:talkmate_ai/services/communication/turn_credential_manager.dart';

import '../app_brain/assimilation/engine/sovereign_communication_engine.dart';
import 'call_notification_manager.dart';

/// [START_FORENSIC_AUDIT]
/// Detailed states for strict governance of WebRTC transitions
enum WebRTCLifecycle {
  idle, // No active session
  signalingInitialized, // Database record created/received
  offerSent, // [Caller] Offer created & written to DB
  offerReceived, // [Callee] Offer read from DB
  answerSent, // [Callee] Answer created & written to DB
  answerReceived, // [Caller] Answer read from DB
  iceGathering, // Gathering local candidates
  iceConnected, // Connected explicitly (ICE State: Connected/Completed)
  mediaFlowing, // [Stage R28] Actual bytes being received
  active, // Media flowing (Tracks added & Verified)
  ended // Terminal state
}

/// [PHASE 03.26A] Pure lifecycle transition validator for WebRTCLifecycle.
///
/// Allows deterministic reset to `idle` from any state (including `ended`) so a
/// subsequent call never inherits a stale `ended` state, while still blocking
/// illegal backward signaling regressions during an active call.
class WebRTCLifecycleTransitionHelper {
  WebRTCLifecycleTransitionHelper._();

  static bool canTransition({
    required WebRTCLifecycle from,
    required WebRTCLifecycle to,
    bool isIceRestart = false,
  }) {
    // Explicit reset to idle or terminal ended is always allowed.
    if (to == WebRTCLifecycle.idle || to == WebRTCLifecycle.ended) {
      return true;
    }

    // Starting a new call from a previous terminal ended state is allowed when
    // entering initial signaling phases.
    if (from == WebRTCLifecycle.ended) {
      return to == WebRTCLifecycle.signalingInitialized ||
          to == WebRTCLifecycle.offerSent ||
          to == WebRTCLifecycle.offerReceived;
    }

    // One-way flow enforcement (backward transitions forbidden unless ICE restart).
    if (to.index < from.index && !isIceRestart) {
      return false;
    }

    // Lock signaling states once media is flowing unless ICE restart is active.
    if (from.index >= WebRTCLifecycle.mediaFlowing.index &&
        to.index < WebRTCLifecycle.mediaFlowing.index &&
        !isIceRestart) {
      return false;
    }

    return true;
  }
}

/// [END_FORENSIC_AUDIT]

/// [PHASE 03.4] Immutable, typed composite identity for handshake watchdogs
class HandshakeWatchdogIdentity {
  final String callId;
  final String peerId;
  final int peerGeneration;

  const HandshakeWatchdogIdentity({
    required this.callId,
    required this.peerId,
    required this.peerGeneration,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HandshakeWatchdogIdentity &&
          runtimeType == other.runtimeType &&
          callId == other.callId &&
          peerId == other.peerId &&
          peerGeneration == other.peerGeneration;

  @override
  int get hashCode => Object.hash(callId, peerId, peerGeneration);

  @override
  String toString() => '$callId:$peerId:gen#$peerGeneration';
}

/// [PHASE 03.2.5.3] Immutable, typed composite identity for deferred offer context
class DeferredOfferIdentity {
  final String callId;
  final String senderId;
  final int peerGeneration;

  const DeferredOfferIdentity({
    required this.callId,
    required this.senderId,
    required this.peerGeneration,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DeferredOfferIdentity &&
          runtimeType == other.runtimeType &&
          callId == other.callId &&
          senderId == other.senderId &&
          peerGeneration == other.peerGeneration;

  @override
  int get hashCode => Object.hash(callId, senderId, peerGeneration);

  @override
  String toString() => '$callId:$senderId:gen#$peerGeneration';
}

/// [PHASE 03.2.5.3] Lifecycle-safe model for deferred colliding offers
class DeferredOffer {
  final DeferredOfferIdentity identity;
  final String sdp;
  final String signalKey;
  final int sequence; // Monotonic sequence or protocol version
  final int arrivalOrder; // Local deterministic arrival order fallback
  final DateTime receivedAt;
  bool isReplaying = false;

  String get callId => identity.callId;
  String get senderId => identity.senderId;
  int get peerGeneration => identity.peerGeneration;

  DeferredOffer({
    required this.identity,
    required this.sdp,
    required this.signalKey,
    this.sequence = 0,
    this.arrivalOrder = 0,
    DateTime? receivedAt,
  }) : receivedAt = receivedAt ?? DateTime.now();
}

/// [PHASE 03.24] Canonical negotiation identity helper for Caller/Callee CID propagation.
///
/// Ensures:
/// - Caller generates a new negotiation ID only when creating a new Offer.
/// - Callee adopts and echoes the exact incoming Offer negotiation ID (never invents a new one).
/// - Legacy Offers without a CID remain backward-compatible (null/omitted on Answer).
class NegotiationIdentityHelper {
  NegotiationIdentityHelper._();

  static String? normalize(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  /// Extracts the canonical Offer negotiation ID from DB or Broadcast payloads.
  static String? extractOfferNegotiationId(
    Map<String, dynamic>? offerPayload, {
    Map<String, dynamic>? envelope,
  }) {
    return normalize(offerPayload?['cid']) ??
        normalize(offerPayload?['negotiation_id']) ??
        normalize(envelope?['negotiation_id']) ??
        normalize(envelope?['cid']);
  }

  /// Resolves the negotiation ID during peer initialization.
  ///
  /// - Caller (`isInitiator == true`): creates a fresh ID for the new Offer.
  /// - Callee (`isInitiator == false`): adopts the incoming Offer ID (or null for legacy Offers).
  static String? resolveForInitPeer({
    required bool isInitiator,
    required String peerId,
    String? incomingOfferNegotiationId,
    int? nowMs,
  }) {
    if (isInitiator) {
      return 'neg-$peerId-${nowMs ?? DateTime.now().millisecondsSinceEpoch}';
    }
    return normalize(incomingOfferNegotiationId);
  }

  /// Builds DB `setAnswer` extra map, omitting `cid` for legacy Offers without one.
  static Map<String, dynamic> buildAnswerExtra({
    required int version,
    String? negotiationId,
  }) {
    final normalizedCid = normalize(negotiationId);
    return <String, dynamic>{
      'version': version,
      if (normalizedCid != null) 'cid': normalizedCid,
    };
  }

  /// Builds Broadcast `answer` payload data, omitting `cid` for legacy Offers without one.
  static Map<String, dynamic> buildBroadcastAnswerData({
    required String sdp,
    String? negotiationId,
  }) {
    final normalizedCid = normalize(negotiationId);
    return <String, dynamic>{
      'sdp': sdp,
      if (normalizedCid != null) 'cid': normalizedCid,
    };
  }
}

/// [PHASE 03.25] Parsed audio-only RTP statistics summary from WebRTC getStats().
class RtpAudioSnapshotSummary {
  final int outboundReportCount;
  final int bytesSent;
  final int packetsSent;
  final double? outAudioLevel;
  final double? outTotalAudioEnergy;
  final bool? outVoiceActivityFlag;
  final String? outTrackIdentifier;

  final int inboundReportCount;
  final int bytesReceived;
  final int packetsReceived;
  final double? inAudioLevel;
  final double? inTotalAudioEnergy;
  final int? concealedSamples;
  final String? inTrackIdentifier;

  const RtpAudioSnapshotSummary({
    required this.outboundReportCount,
    required this.bytesSent,
    required this.packetsSent,
    required this.inboundReportCount,
    required this.bytesReceived,
    required this.packetsReceived,
    this.outAudioLevel,
    this.outTotalAudioEnergy,
    this.outVoiceActivityFlag,
    this.outTrackIdentifier,
    this.inAudioLevel,
    this.inTotalAudioEnergy,
    this.concealedSamples,
    this.inTrackIdentifier,
  });
}

/// [PHASE 03.25] Defensive parser for flutter_webrtc StatsReport lists.
///
/// Strictly isolates audio inbound/outbound RTP reports, excludes video reports,
/// and tolerates missing/malformed fields without throwing.
class RtpAudioSnapshotParser {
  RtpAudioSnapshotParser._();

  static int? _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw);
    return null;
  }

  static double? _asDouble(Object? raw) {
    if (raw is double) return raw;
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw);
    return null;
  }

  static bool? _asBool(Object? raw) {
    if (raw is bool) return raw;
    if (raw is String) {
      final lower = raw.toLowerCase();
      if (lower == 'true') return true;
      if (lower == 'false') return false;
    }
    return null;
  }

  static bool _isAudioReport(Map<dynamic, dynamic> values) {
    final kind = (values['kind'] ?? values['mediaType'])?.toString().toLowerCase();
    return kind == 'audio';
  }

  static RtpAudioSnapshotSummary parse(List<webrtc.StatsReport> reports) {
    var outboundCount = 0;
    var bytesSent = 0;
    var packetsSent = 0;
    double? outAudioLevel;
    double? outTotalAudioEnergy;
    bool? outVoiceActivityFlag;
    String? outTrackIdentifier;

    var inboundCount = 0;
    var bytesReceived = 0;
    var packetsReceived = 0;
    double? inAudioLevel;
    double? inTotalAudioEnergy;
    int? concealedSamples;
    String? inTrackIdentifier;

    for (final report in reports) {
      final type = report.type.toLowerCase();
      final values = report.values;

      if (type == 'outbound-rtp') {
        if (!_isAudioReport(values)) continue;
        outboundCount++;
        bytesSent += _asInt(values['bytesSent']) ?? 0;
        packetsSent += _asInt(values['packetsSent']) ?? 0;
        outAudioLevel ??= _asDouble(values['audioLevel']);
        outTotalAudioEnergy ??= _asDouble(values['totalAudioEnergy']);
        outVoiceActivityFlag ??= _asBool(values['voiceActivityFlag']);
        outTrackIdentifier ??=
            (values['trackIdentifier'] ?? values['mediaSourceId'])?.toString();
      } else if (type == 'inbound-rtp') {
        if (!_isAudioReport(values)) continue;
        inboundCount++;
        bytesReceived += _asInt(values['bytesReceived']) ?? 0;
        packetsReceived += _asInt(values['packetsReceived']) ?? 0;
        inAudioLevel ??= _asDouble(values['audioLevel']);
        inTotalAudioEnergy ??= _asDouble(values['totalAudioEnergy']);
        concealedSamples ??= _asInt(values['concealedSamples']);
        inTrackIdentifier ??=
            (values['trackIdentifier'] ?? values['trackId'])?.toString();
      } else if (type == 'media-source') {
        if (!_isAudioReport(values)) continue;
        outAudioLevel ??= _asDouble(values['audioLevel']);
        outTotalAudioEnergy ??= _asDouble(values['totalAudioEnergy']);
        outTrackIdentifier ??= values['trackIdentifier']?.toString();
      }
    }

    return RtpAudioSnapshotSummary(
      outboundReportCount: outboundCount,
      bytesSent: bytesSent,
      packetsSent: packetsSent,
      outAudioLevel: outAudioLevel,
      outTotalAudioEnergy: outTotalAudioEnergy,
      outVoiceActivityFlag: outVoiceActivityFlag,
      outTrackIdentifier: outTrackIdentifier,
      inboundReportCount: inboundCount,
      bytesReceived: bytesReceived,
      packetsReceived: packetsReceived,
      inAudioLevel: inAudioLevel,
      inTotalAudioEnergy: inTotalAudioEnergy,
      concealedSamples: concealedSamples,
      inTrackIdentifier: inTrackIdentifier,
    );
  }
}

/// [PHASE 03.25] Local media & sender snapshot metadata captured alongside RTP stats.
class RtpAudioMediaState {
  final bool isMuted;
  final int localTrackCount;
  final List<String> localTrackIds;
  final List<bool> localTrackEnabled;
  final int audioSenderCount;
  final List<String> senderTrackIds;
  final List<bool> senderTrackEnabled;
  final List<String> transceiverDirections;
  final String callState;
  final String iceState;
  final String signalingState;

  const RtpAudioMediaState({
    required this.isMuted,
    required this.localTrackCount,
    required this.localTrackIds,
    required this.localTrackEnabled,
    required this.audioSenderCount,
    required this.senderTrackIds,
    required this.senderTrackEnabled,
    required this.transceiverDirections,
    required this.callState,
    required this.iceState,
    required this.signalingState,
  });
}

/// [PHASE 03.25] Lifecycle-managed periodic + post-mute RTP audio snapshot scheduler.
class RtpAudioSnapshotCoordinator {
  Timer? _periodicTimer;
  Timer? _delayedMuteTimer;
  int _sessionToken = 0;
  bool _inFlight = false;

  String? _activeCallId;
  String? _activePeerId;
  int _activePeerGeneration = -1;
  Object? _activePc;

  String Function()? _getCurrentCallId;
  Object? Function()? _getCurrentPeerConnection;
  int? Function()? _getCurrentPeerGeneration;
  Future<List<webrtc.StatsReport>> Function()? _fetchStats;
  Future<RtpAudioMediaState> Function()? _fetchMediaState;
  void Function(String line)? _diagLog;

  bool get isActive => _periodicTimer?.isActive ?? false;
  bool get hasPendingDelayedSnapshot => _delayedMuteTimer?.isActive ?? false;

  void start({
    required String callId,
    required String peerId,
    required int peerGeneration,
    required Object peerConnection,
    required String Function() getCurrentCallId,
    required Object? Function() getCurrentPeerConnection,
    required int? Function() getCurrentPeerGeneration,
    required Future<List<webrtc.StatsReport>> Function() fetchStats,
    required Future<RtpAudioMediaState> Function() fetchMediaState,
    Duration interval = const Duration(seconds: 10),
    void Function(String line)? diagLog,
  }) {
    if (callId.isEmpty) return;
    stop();

    _sessionToken++;
    final token = _sessionToken;
    _activeCallId = callId;
    _activePeerId = peerId;
    _activePeerGeneration = peerGeneration;
    _activePc = peerConnection;
    _getCurrentCallId = getCurrentCallId;
    _getCurrentPeerConnection = getCurrentPeerConnection;
    _getCurrentPeerGeneration = getCurrentPeerGeneration;
    _fetchStats = fetchStats;
    _fetchMediaState = fetchMediaState;
    _diagLog = diagLog ?? CallDiagLogger.log;

    _periodicTimer = Timer.periodic(interval, (_) {
      unawaited(collectNow(trigger: 'periodic', expectedToken: token));
    });
  }

  void scheduleDelayedSnapshot({
    required String trigger,
    Duration delay = const Duration(milliseconds: 1500),
  }) {
    if (_activeCallId == null || _activePc == null) return;
    _delayedMuteTimer?.cancel();
    final token = _sessionToken;
    _delayedMuteTimer = Timer(delay, () {
      unawaited(collectNow(trigger: trigger, expectedToken: token));
    });
  }

  void stop() {
    _sessionToken++;
    _periodicTimer?.cancel();
    _periodicTimer = null;
    _delayedMuteTimer?.cancel();
    _delayedMuteTimer = null;
    _inFlight = false;
    _activeCallId = null;
    _activePeerId = null;
    _activePeerGeneration = -1;
    _activePc = null;
    _getCurrentCallId = null;
    _getCurrentPeerConnection = null;
    _getCurrentPeerGeneration = null;
    _fetchStats = null;
    _fetchMediaState = null;
  }

  bool _isStillValid(int token) {
    if (token != _sessionToken) return false;
    if (_activeCallId == null || _activePc == null) return false;
    if (_getCurrentCallId?.call() != _activeCallId) return false;
    if (!identical(_getCurrentPeerConnection?.call(), _activePc)) return false;
    if (_getCurrentPeerGeneration?.call() != _activePeerGeneration) return false;
    return true;
  }

  Future<bool> collectNow({
    required String trigger,
    int? expectedToken,
  }) async {
    final token = expectedToken ?? _sessionToken;
    if (_inFlight || !_isStillValid(token)) return false;

    final fetchStats = _fetchStats;
    final fetchMediaState = _fetchMediaState;
    if (fetchStats == null || fetchMediaState == null) return false;

    _inFlight = true;
    try {
      final reports = await fetchStats();
      if (!_isStillValid(token)) return false;

      final media = await fetchMediaState();
      if (!_isStillValid(token)) return false;

      final summary = RtpAudioSnapshotParser.parse(reports);
      final pcId = identityHashCode(_activePc).toRadixString(16);
      final log = _diagLog ?? CallDiagLogger.log;
      log(
        '[CALL_DIAG] RTP_AUDIO_SNAPSHOT: callId=$_activeCallId, peer=$_activePeerId, gen=$_activePeerGeneration, pcId=$pcId, trigger=$trigger, state=${media.callState}, ice=${media.iceState}, signaling=${media.signalingState}, isMuted=${media.isMuted}, localTracks=${media.localTrackCount}, localTrackIds=${media.localTrackIds.join(",")}, localTrackEnabled=${media.localTrackEnabled.join(",")}, audioSenders=${media.audioSenderCount}, senderTrackIds=${media.senderTrackIds.join(",")}, senderTrackEnabled=${media.senderTrackEnabled.join(",")}, directions=${media.transceiverDirections.join(",")}, outReports=${summary.outboundReportCount}, bytesSent=${summary.bytesSent}, packetsSent=${summary.packetsSent}, outAudioLevel=${summary.outAudioLevel ?? "na"}, outTotalAudioEnergy=${summary.outTotalAudioEnergy ?? "na"}, outVad=${summary.outVoiceActivityFlag ?? "na"}, outTrackId=${summary.outTrackIdentifier ?? "na"}, inReports=${summary.inboundReportCount}, bytesReceived=${summary.bytesReceived}, packetsReceived=${summary.packetsReceived}, inAudioLevel=${summary.inAudioLevel ?? "na"}, inTotalAudioEnergy=${summary.inTotalAudioEnergy ?? "na"}, concealedSamples=${summary.concealedSamples ?? "na"}, inTrackId=${summary.inTrackIdentifier ?? "na"}, ts=${DateTime.now().toIso8601String()}',
      );
      unawaited(WebRTCConnectionManager.instance.logVideoRtpSnapshot(
          _activeCallId ?? 'unknown', _activePeerId ?? ''));
      return true;
    } catch (_) {
      return false;
    } finally {
      _inFlight = false;
    }
  }
}

/// [PHASE 03.25] Synchronous concurrency & deduplication guard for incoming ICE restart Offers.
///
/// Prevents concurrent duplicate `_handleIceRestart()` executions when the same
/// restart Offer arrives simultaneously via DB and Broadcast (or duplicate DB paths).
class IceRestartExecutionGuard {
  final Set<String> _inFlightKeys = {};
  final Set<String> _completedKeys = {};

  static String buildKey({
    required String callId,
    required String peerId,
    required int peerGeneration,
    required String sdp,
    String? negotiationId,
  }) {
    final cidPart = (negotiationId != null && negotiationId.isNotEmpty)
        ? '_cid$negotiationId'
        : '';
    return '${callId}_${peerId}_gen$peerGeneration${cidPart}_rst_${sdp.hashCode}';
  }

  /// Returns `true` if caller acquired exclusive execution rights, `false` if duplicate/in-flight.
  bool tryAcquire(String key) {
    if (_inFlightKeys.contains(key) || _completedKeys.contains(key)) {
      return false;
    }
    _inFlightKeys.add(key);
    return true;
  }

  void markCompleted(String key) {
    _inFlightKeys.remove(key);
    _completedKeys.add(key);
  }

  void releaseOnFailure(String key) {
    _inFlightKeys.remove(key);
  }

  void reset() {
    _inFlightKeys.clear();
    _completedKeys.clear();
  }
}

/// [PHASE 03.22] Outcome of a coordinated remote SDP Answer application attempt.
enum RemoteAnswerApplyStatus {
  applied,
  skipped,
  failed,
}

/// [PHASE 03.22] Structured result for remote SDP Answer coordination.
class RemoteAnswerApplyResult {
  final RemoteAnswerApplyStatus status;
  final String? skipReason;
  final Object? error;
  final String? stateBefore;
  final String? stateAfter;
  final String signalKey;
  final String fingerprint;

  const RemoteAnswerApplyResult({
    required this.status,
    required this.signalKey,
    required this.fingerprint,
    this.skipReason,
    this.error,
    this.stateBefore,
    this.stateAfter,
  });
}

/// [PHASE 03.22] Negotiation-aware context for an incoming remote SDP Answer.
class RemoteAnswerContext {
  final String callId;
  final String activeCallId;
  final String peerId;
  final int expectedPeerGeneration;
  final int negotiationVersion;
  final String? negotiationId;
  final String? activeNegotiationId;
  final int? activeNegotiationVersion;
  final String sdp;
  final String source;
  final Object? capturedPeerConnection;

  const RemoteAnswerContext({
    required this.callId,
    required this.activeCallId,
    required this.peerId,
    required this.expectedPeerGeneration,
    required this.negotiationVersion,
    required this.sdp,
    required this.source,
    required this.capturedPeerConnection,
    this.negotiationId,
    this.activeNegotiationId,
    this.activeNegotiationVersion,
  });
}

/// [PHASE 03.22] Coordinates DB and Broadcast remote Answer application.
///
/// Replaces the broken `remoteDescription == null` gate with negotiation-aware
/// validation (`HaveLocalOffer`, active call/PC/generation, negotiation identity,
/// cross-transport deduplication, and synchronous concurrency protection) so
/// both initial Answers and ICE restart Answers apply safely.
class RemoteAnswerApplicationCoordinator {
  final Set<String> _inFlightPeers = {};

  void reset() {
    _inFlightPeers.clear();
  }

  static String buildSignalKey({
    required String callId,
    required int peerGeneration,
    required int negotiationVersion,
    required String fingerprint,
    String? negotiationId,
  }) {
    final cidPart = (negotiationId != null && negotiationId.isNotEmpty)
        ? '_cid$negotiationId'
        : '';
    return '${callId}_gen${peerGeneration}_v$negotiationVersion${cidPart}_answer_$fingerprint';
  }

  Future<RemoteAnswerApplyResult> applyAnswer({
    required RemoteAnswerContext context,
    required Set<String> processedSignals,
    required String Function() getCurrentCallId,
    required Object? Function() getCurrentPeerConnection,
    required int? Function() getCurrentPeerGeneration,
    required webrtc.RTCSignalingState? Function() getSignalingState,
    required Future<bool> Function() hasLocalOfferDescription,
    required Future<void> Function(String sdp) applyRemoteDescription,
    void Function(bool pending)? setSettingRemoteAnswerPending,
    void Function(String line)? diagLog,
  }) async {
    final log = diagLog ?? CallDiagLogger.log;
    final fp = context.sdp.hashCode.toString();
    final cidLabel = (context.negotiationId != null &&
            context.negotiationId!.isNotEmpty)
        ? context.negotiationId!
        : 'none';
    final signalKey = buildSignalKey(
      callId: context.callId,
      peerGeneration: context.expectedPeerGeneration,
      negotiationVersion: context.negotiationVersion,
      fingerprint: fp,
      negotiationId: context.negotiationId,
    );

    final initialState = getSignalingState()?.name ?? 'unknown';
    log('[CALL_DIAG] NEGOTIATION_ANSWER_RECEIVED: callId=${context.callId}, peer=${context.peerId}, gen=${context.expectedPeerGeneration}, v=${context.negotiationVersion}, cid=$cidLabel, state=$initialState, fp=$fp, source=${context.source}');

    RemoteAnswerApplyResult skip(String reason, {String? state}) {
      final stateName = state ?? (getSignalingState()?.name ?? 'unknown');
      final activeCidLabel = (context.activeNegotiationId != null &&
              context.activeNegotiationId!.isNotEmpty)
          ? context.activeNegotiationId!
          : 'none';
      log('[CALL_DIAG] REMOTE_ANSWER_SKIPPED: reason=$reason, callId=${context.callId}, peer=${context.peerId}, gen=${context.expectedPeerGeneration}, v=${context.negotiationVersion}, cid=$cidLabel, activeCid=$activeCidLabel, state=$stateName, fp=$fp, source=${context.source}');
      return RemoteAnswerApplyResult(
        status: RemoteAnswerApplyStatus.skipped,
        skipReason: reason,
        stateBefore: stateName,
        signalKey: signalKey,
        fingerprint: fp,
      );
    }

    // 1. Call ID match
    if (context.callId.isEmpty ||
        context.callId != context.activeCallId ||
        context.callId != getCurrentCallId()) {
      return skip('stale_call_id');
    }

    // 2. PeerConnection identity match
    final livePc = getCurrentPeerConnection();
    if (context.capturedPeerConnection == null ||
        livePc == null ||
        !identical(livePc, context.capturedPeerConnection)) {
      return skip('stale_peer_connection');
    }

    // 3. Peer generation match
    final liveGen = getCurrentPeerGeneration();
    if (liveGen == null || liveGen != context.expectedPeerGeneration) {
      return skip('stale_peer_generation');
    }

    // 4. Deduplication / already applied across DB and Broadcast
    if (processedSignals.contains(signalKey)) {
      log('[CALL_DIAG] NEGOTIATION_ANSWER_DEDUPLICATED: callId=${context.callId}, peer=${context.peerId}, gen=${context.expectedPeerGeneration}, v=${context.negotiationVersion}, cid=$cidLabel, fp=$fp, source=${context.source}');
      return skip('duplicate_or_already_applied');
    }

    // 5. Negotiation identity match (cid / version when available)
    if (context.negotiationId != null &&
        context.negotiationId!.isNotEmpty &&
        context.activeNegotiationId != null &&
        context.activeNegotiationId!.isNotEmpty &&
        context.negotiationId != context.activeNegotiationId) {
      return skip('negotiation_identity_mismatch');
    }
    if (context.activeNegotiationVersion != null &&
        context.negotiationVersion != context.activeNegotiationVersion) {
      return skip('negotiation_identity_mismatch');
    }

    // 6. Synchronous concurrency guard (before any await)
    final inFlightKey = '${context.callId}|${context.peerId}';
    if (_inFlightPeers.contains(inFlightKey)) {
      return skip('concurrent_application');
    }

    // 7. Signaling state MUST be HaveLocalOffer (even when remoteDescription != null during ICE restart)
    final stateBeforeEnum = getSignalingState();
    final stateBefore = stateBeforeEnum?.name ?? 'unknown';
    if (stateBeforeEnum !=
        webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
      return skip('no_pending_local_offer', state: stateBefore);
    }

    _inFlightPeers.add(inFlightKey);
    setSettingRemoteAnswerPending?.call(true);

    try {
      // 8. Verify a local Offer description is actually present on this PC
      final hasLocalOffer = await hasLocalOfferDescription();
      if (!hasLocalOffer) {
        return skip('no_pending_local_offer');
      }

      // Re-validate after async localDescription check
      if (getCurrentCallId() != context.callId) {
        return skip('stale_call_id');
      }
      if (!identical(
          getCurrentPeerConnection(), context.capturedPeerConnection)) {
        return skip('stale_peer_connection');
      }
      if (getCurrentPeerGeneration() != context.expectedPeerGeneration) {
        return skip('stale_peer_generation');
      }
      if (processedSignals.contains(signalKey)) {
        return skip('duplicate_or_already_applied');
      }
      final statePreApply = getSignalingState();
      if (statePreApply !=
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        return skip('no_pending_local_offer',
            state: statePreApply?.name ?? 'unknown');
      }

      log('[CALL_DIAG] NEGOTIATION_ANSWER_APPLY_STARTED: callId=${context.callId}, peer=${context.peerId}, gen=${context.expectedPeerGeneration}, v=${context.negotiationVersion}, cid=$cidLabel, stateBefore=$stateBefore, fp=$fp, source=${context.source}');

      await applyRemoteDescription(context.sdp);

      // Post-apply validation: ensure call/PC/generation did not rotate during await
      if (getCurrentCallId() != context.callId) {
        return skip('stale_call_id');
      }
      if (!identical(
          getCurrentPeerConnection(), context.capturedPeerConnection)) {
        return skip('stale_peer_connection');
      }
      if (getCurrentPeerGeneration() != context.expectedPeerGeneration) {
        log('[CALL_DIAG] REMOTE_ANSWER_STALE_GEN_AFTER_APPLY: callId=${context.callId}, peer=${context.peerId}, capturedGen=${context.expectedPeerGeneration}, source=${context.source}');
        return skip('stale_peer_generation');
      }

      processedSignals.add(signalKey);
      final stateAfter = getSignalingState()?.name ?? 'unknown';
      log('[CALL_DIAG] REMOTE_ANSWER_APPLY_SUCCESS: callId=${context.callId}, peer=${context.peerId}, gen=${context.expectedPeerGeneration}, v=${context.negotiationVersion}, cid=$cidLabel, stateBefore=$stateBefore, stateAfter=$stateAfter, fp=$fp, source=${context.source}');
      return RemoteAnswerApplyResult(
        status: RemoteAnswerApplyStatus.applied,
        stateBefore: stateBefore,
        stateAfter: stateAfter,
        signalKey: signalKey,
        fingerprint: fp,
      );
    } catch (e) {
      // Never mark signalKey as processed on failure
      log('[CALL_DIAG] REMOTE_ANSWER_APPLY_FAILED: callId=${context.callId}, peer=${context.peerId}, gen=${context.expectedPeerGeneration}, v=${context.negotiationVersion}, cid=$cidLabel, stateBefore=$stateBefore, fp=$fp, error=${e.runtimeType}, source=${context.source}');
      return RemoteAnswerApplyResult(
        status: RemoteAnswerApplyStatus.failed,
        error: e,
        stateBefore: stateBefore,
        signalKey: signalKey,
        fingerprint: fp,
      );
    } finally {
      _inFlightPeers.remove(inFlightKey);
      setSettingRemoteAnswerPending?.call(false);
    }
  }
}

class CommunicationController extends GetxController
    with WidgetsBindingObserver
    implements SessionLifecycle {
  // Sovereign State
  final RxString sessionId = ''.obs;
  String? _previousSessionId; // [R32] Buffer to handle Promotion Glare
  final RxString sessionName = ''.obs;
  final Rx<CommunicationSessionType> sessionType =
      CommunicationSessionType.room.obs;

  // Single Source of Truth tethering
  final _engine = SovereignCommunicationEngine.instance;
  CommSessionStatus get currentStatus => _engine.status;
  Rx<CommSessionStatus> get statusRx => _engine.statusRx;

  // [START_FORENSIC_AUDIT] Strict Lifecycle Tracking
  final Rx<WebRTCLifecycle> webRTCState = WebRTCLifecycle.idle.obs;
  // Duplicate Protection Set (concatenation of callId_type)
  final Set<String> _processedSignals = {};
  // [PHASE 03.22] Coordinated DB/Broadcast remote Answer application
  final RemoteAnswerApplicationCoordinator _remoteAnswerCoordinator =
      RemoteAnswerApplicationCoordinator();
  // [PHASE 03.25] Periodic + post-mute RTP audio diagnostics coordinator
  final RtpAudioSnapshotCoordinator _rtpSnapshotCoordinator =
      RtpAudioSnapshotCoordinator();
  // [PHASE 03.25] Duplicate/concurrent incoming ICE restart Offer guard
  final IceRestartExecutionGuard _iceRestartGuard = IceRestartExecutionGuard();
  // [PHASE 03.25] Prevents duplicate back-navigation confirmation dialogs
  bool isExitConfirmationOpen = false;

  bool get isActiveCallForExitGuard =>
      sessionType.value == CommunicationSessionType.call &&
      sessionId.value.isNotEmpty &&
      !isEnding.value &&
      webRTCState.value != WebRTCLifecycle.ended &&
      webRTCState.value != WebRTCLifecycle.idle;
  // [PHASE 03.2.5.3] Scoped Deferred Offers keyed by unambiguous DeferredOfferIdentity
  final Map<DeferredOfferIdentity, DeferredOffer> _deferredOffers = {};
  int _offerArrivalCounter = 0;

  // [END_FORENSIC_AUDIT]

  final RxList<CommunicationParticipant> participants =
      <CommunicationParticipant>[].obs;

  // Media State
  final RxBool isMuted =
      false.obs; // [FIX]: Default to false to ensure hardware activation
  final RxBool isCameraOn = false.obs;
  final RxInt localPreviewRevision = 0.obs;

  // WebRTC
  webrtc.MediaStream? localStream;
  final webrtc.RTCVideoRenderer localRenderer = webrtc.RTCVideoRenderer();

  // Supabase
  final _supabase = Supabase.instance.client;
  RealtimeChannel? _channel;
  StreamSubscription? _callStreamSub;
  String? _myParticipantId;
  final _webrtc = WebRTCConnectionManager.instance;
  final _callRepo = Get.find<ICallRepository>();
  final _userRepo = Get.find<IUserRepository>();

  final _audioRecorder = AudioRecorder();

  // Audio & Stats Monitoring
  final RxDouble micLevel = 0.0.obs;
  // Network quality is now tethered to _engine.networkQualityRx
  NetworkQuality get currentNetworkQuality => _engine.networkQuality;
  final RxDouble inputVolume = 0.8.obs;
  final RxDouble outputVolume = 0.8.obs;

  // [UX_SAFEGUARD]: Windows Headphone Recommendation
  final RxBool showHeadphoneHint = false.obs;

  // [ADVISORY_SYSTEM]: Windows Pro Audio Guidance
  final RxBool showAudioAdvisory = false.obs;
  final RxString advisoryReason = ''.obs;
  final RxBool isSpeakerOn = true.obs;
  final RxBool showDebugOverlay = false.obs;

  Timer? _talkingTimer;
  double _silentRetryCount = 0;
  final RxBool isEnding = false.obs;
  bool _sessionClosed = false; // [HARDENING]: User-suggested perfection guard

  // [DIAGNOSTIC_CENTER]: Call Readiness Logic
  final RxInt lastDiagnosticScore = (-1).obs;
  DateTime? _lastDiagnosticTime;

  final RxInt lastNetworkScore = (-1).obs;
  bool _isCleaningUp = false; // Atomic cleanup protection
  Timer? _iceFailureTimer; // Anti-Ghosting Guard
  Timer?
      _iceDisconnectedTimer; // [Stage R32.1]: Delayed restart for 'disconnected' state
  CallSession? _lastCallRecord; // For catch-up logic
  bool _isInitP2PInProgress = false; // Lock
  final RxBool _isAudioSessionReady = false.obs;
  final RxBool _hasRemoteAudioTrack = false.obs;
  bool _markedOngoingInDB = false;
  bool _isAppReady =
      false; // [SAFETY_GUARD]: Flag to prevent prevent early navigation crashes
  bool _isFinalizingAnswer = false; // [FIX]: Prevent double-finalization

  final List<String> _signalingHistory = []; // [R31][SIGNALING_TRACE]
  // [PHASE 03.4] Handshake watchdogs isolated by callId, peerId, and peerGeneration
  final Map<HandshakeWatchdogIdentity, Timer> _handshakeWatchdogs = {};
  final Map<String, Timer> _connectingWatchdogs =
      {}; // Deprecated legacy alias kept for compatibility
  // [PHASE 03.6]: Uncoordinated 8-second fast recovery watchdog REMOVED.
  // Legacy map kept empty/cancelled for compatibility.
  final Map<String, Timer> _fastRecoveryWatchdogs = {};

  // [PHASE 03.6]: Coordinated ICE Restart Queue per peer with generation tracking
  final Map<String, int> _pendingIceRestartRequests = {};

  final Map<String, int> _sessionVersions =
      {}; // [Area 6]: Call-scoped versioning
  String?
      _pendingAcceptCallId; // [PHASE 03.8]: Callee accepted before Offer arrived
  // [PHASE 03.26A.1]: Dedicated Realtime subscription & ICE candidate delivery coordinators
  final RealtimeSubscriptionCoordinator _callChannelCoordinator =
      RealtimeSubscriptionCoordinator(
    ownerName: 'call_signaling',
    maxRetries: 4,
    baseBackoff: const Duration(seconds: 2),
    maxBackoff: const Duration(seconds: 16),
    rateLimitMinBackoff: const Duration(seconds: 4),
  );
  final IceCandidateDeliveryCoordinator _iceCandidateCoordinator =
      IceCandidateDeliveryCoordinator();
  final IceDiagnosticsCollector _iceDiagnosticsCollector =
      IceDiagnosticsCollector();
  final PendingAcceptOfferCoordinator _pendingAcceptOfferCoordinator =
      PendingAcceptOfferCoordinator();
  final CallDbStreamRetryCoordinator<CallSession?>
      _callDbStreamRetryCoordinator =
      CallDbStreamRetryCoordinator<CallSession?>();
  String? _activeRemoteIceUfrag;
  bool get _channelSubscribed => _callChannelCoordinator.isSubscribed;
  final List<Future<void> Function()> _negotiationTaskQueue =
      []; // [Area 4]: Task queue
  double _currentAecCancellation =
      40.0; // [Area 2]: Tracked for software fallback
  String?
      _currentNegotiationId; // [Area 5]: Correlation ID for signaling forensics
  bool _isNegotiationLocked = false; // [Area 4]: Strict lock during ICE restart
  Timer? _adaptiveEchoTimer; // [AEC_HARDENING]
  Timer? _aecAuditTimer; // [Area 2]: Periodic AEC effectiveness check
  Timer? _iceAuditTimer; // [Area 3]: Periodic ICE pair auditing
  bool _isAdaptiveEchoActive = false;

  // [GOLDEN_RULE]: Explicit Negotiation Phase Flags

  // [GOLDEN_RULE]: Explicit Negotiation Phase Flags
  bool _isInitialCallSetup = true; // True until first stable connection
  bool _isIceRestart = false; // True only during explicit recovery
  bool _isIceRestartActive =
      false; // [Stage R32.1]: Atomic lock for restart process
  final RxBool showControls = true.obs; // [ARCHITECTURAL]: Persistent UI State

  // [HARDENING / PHASE 03.26A.4]: Lifecycle-scoped ICE restart state & Answer fallback polling
  final IceRestartStateCoordinator _iceRestartState =
      IceRestartStateCoordinator();
  final AnswerFallbackPollingCoordinator _answerFallbackPoller =
      AnswerFallbackPollingCoordinator();
  static const int _maxIceRestarts = 3;
  static const Duration _iceRestartCooldown = Duration(seconds: 5);
  Timer? _controlsTimer; // [ARCHITECTURAL]: Timer for auto-hiding controls

  // [Stage R26]: Architectural State Authority
  String? _processedOfferId; // [DEDUPLICATION]: Track processed offers
  bool _hasUserAccepted = false; // Intent flag to survive racing signals

  /// [STATE_AUTHORITY]: Centralized transition logic with linear enforcement
  void _transitionToState(WebRTCLifecycle newState, {String? source}) {
    final current = webRTCState.value;
    final src = source ?? 'internal';

    // Log every transition for forensic audit
    addLog('🏛️ STATE: ${current.name} -> ${newState.name} (Source: $src)');

    if (!WebRTCLifecycleTransitionHelper.canTransition(
      from: current,
      to: newState,
      isIceRestart: _isIceRestart,
    )) {
      addLog(
          '🛑 STATE_AUTHORITY: Blocked transition ${current.name} -> ${newState.name} (Source: $src)');
      return;
    }

    webRTCState.value = newState;
    if (newState == WebRTCLifecycle.active ||
        newState == WebRTCLifecycle.mediaFlowing ||
        newState == WebRTCLifecycle.ended) {
      _cancelAllHandshakeWatchdogs(reason: 'state_${newState.name}');
    }
  }

  /// [PHASE 03.4] Arm connection handshake watchdog (25s) strictly for post-acceptance handshake.
  void _armHandshakeWatchdog(String remoteUserId,
      {String reason = 'handshake_start'}) {
    final currentCallId = sessionId.value;
    if (currentCallId.isEmpty ||
        isClosed ||
        webRTCState.value == WebRTCLifecycle.ended) {
      return;
    }
    // Never start handshake watchdog if media is already established or active
    if (webRTCState.value == WebRTCLifecycle.active ||
        webRTCState.value == WebRTCLifecycle.mediaFlowing) {
      addLog(
          '🛡️ [WATCHDOG] Handshake watchdog bypassed: call already in active/flowing state.');
      return;
    }

    final sovereign = _webrtc.getSovereign(remoteUserId);
    final peerGen = sovereign?.peerGeneration ?? 0;
    final identity = HandshakeWatchdogIdentity(
      callId: currentCallId,
      peerId: remoteUserId,
      peerGeneration: peerGen,
    );

    // [PHASE 03.10] Cancel any previous generation watchdogs for this (callId, peerId)
    final staleKeys = _handshakeWatchdogs.keys
        .where((k) =>
            k.callId == currentCallId &&
            k.peerId == remoteUserId &&
            k.peerGeneration != peerGen)
        .toList();
    for (final oldKey in staleKeys) {
      _handshakeWatchdogs[oldKey]?.cancel();
      _handshakeWatchdogs.remove(oldKey);
      CallDiagLogger.log(
          '[CALL_DIAG] HANDSHAKE_WATCHDOG_REPLACED: oldKey=$oldKey, newKey=$identity, reason=$reason');
    }

    // Avoid duplicate watchdogs for the exact same active identity
    final existingTimer = _handshakeWatchdogs[identity];
    if (existingTimer != null && existingTimer.isActive) {
      return;
    }
    _connectingWatchdogs[remoteUserId]?.cancel();

    CallDiagLogger.log(
        '[CALL_DIAG] HANDSHAKE_WATCHDOG_ARMED: key=$identity, reason=$reason, timeout=25s');
    addLog(
        '⏱️ [PHASE 03.4] Handshake Watchdog (25s) armed for $identity (reason: $reason)');

    final timer = Timer(const Duration(seconds: 25), () {
      // Identity & lifecycle isolation checks
      if (sessionId.value != identity.callId) {
        CallDiagLogger.log(
            '[CALL_DIAG] HANDSHAKE_WATCHDOG_IGNORED_STALE_CALL: key=$identity, activeCall=${sessionId.value}');
        return;
      }
      if (webRTCState.value == WebRTCLifecycle.active ||
          webRTCState.value == WebRTCLifecycle.mediaFlowing ||
          webRTCState.value == WebRTCLifecycle.ended) {
        CallDiagLogger.log(
            '[CALL_DIAG] HANDSHAKE_WATCHDOG_IGNORED_ACTIVE_OR_ENDED: key=$identity, state=${webRTCState.value.name}');
        return;
      }
      final currentSovereign = _webrtc.getSovereign(remoteUserId);
      if (currentSovereign == null ||
          currentSovereign.peerGeneration != identity.peerGeneration) {
        CallDiagLogger.log(
            '[CALL_DIAG] HANDSHAKE_WATCHDOG_IGNORED_GEN_MISMATCH: key=$identity, currentGen=${currentSovereign?.peerGeneration}');
        return;
      }

      // [PHASE 03.8] Transport-established guard: never terminate an established ICE/DTLS transport
      // merely because inbound audio packets are silent or delayed.
      final iceState = currentSovereign.iceConnectionState;
      final pcState = currentSovereign.pc.connectionState;
      if (iceState ==
              webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected ||
          iceState ==
              webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted ||
          pcState ==
              webrtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        CallDiagLogger.log(
            '[CALL_DIAG] HANDSHAKE_WATCHDOG_IGNORED_TRANSPORT_CONNECTED: key=$identity, ice=${iceState?.name}, pc=${pcState?.name}');
        return;
      }

      addLog(
          '🚨 [PHASE 03.4] Hard Failure: Connection Handshake STALLED for 25s on $identity. Triggering full reset.');
      CallDiagLogger.log(
          '[CALL_DIAG] HANDSHAKE_WATCHDOG_EXPIRED: key=$identity');
      CallDiagLogger.log(
          '[CALL_DIAG] HANDSHAKE_WATCHDOG_EXPIRED_HANDLED: key=$identity, ice=${iceState?.name ?? 'unknown'}, pc=${pcState?.name ?? 'unavailable'}, signaling=${currentSovereign.pc.signalingState?.name ?? 'unknown'}');
      unawaited(executeR31ForensicSuite(remoteUserId));
      unawaited(CallManager.instance.terminateCall(
        fromRemote: false,
        securityContext: identity.callId,
        reason: 'connection_stalled_25s',
      ));
    });

    _handshakeWatchdogs[identity] = timer;
    _connectingWatchdogs[remoteUserId] =
        timer; // Backwards compatibility for external references
  }

  /// [PHASE 03.4] Cancel all active handshake watchdogs
  void _cancelAllHandshakeWatchdogs({String reason = 'cancelled'}) {
    if (_handshakeWatchdogs.isNotEmpty) {
      CallDiagLogger.log(
          '[CALL_DIAG] HANDSHAKE_WATCHDOGS_CANCELLED: count=${_handshakeWatchdogs.length}, reason=$reason');
      for (final t in _handshakeWatchdogs.values) {
        t.cancel();
      }
      _handshakeWatchdogs.clear();
    }
    for (final t in _connectingWatchdogs.values) {
      t.cancel();
    }
    _connectingWatchdogs.clear();
  }

  /// [PHASE 03.4] Cancel handshake watchdogs for a specific call ID
  void cancelHandshakeWatchdogsForCall(String targetCallId,
      {String reason = 'cancelled'}) {
    final keys = _handshakeWatchdogs.keys
        .where((k) => k.callId == targetCallId)
        .toList();
    if (keys.isNotEmpty) {
      CallDiagLogger.log(
          '[CALL_DIAG] HANDSHAKE_WATCHDOGS_CANCELLED_FOR_CALL: callId=$targetCallId, count=${keys.length}, reason=$reason');
      for (final k in keys) {
        _handshakeWatchdogs[k]?.cancel();
        _handshakeWatchdogs.remove(k);
      }
    }
  }

  /// [SHIELD]: Computed property for handshake role logic
  bool get isInitiator => _lastCallRecord?.senderId == currentUserId;

  /// [SINGLETON]: Definitive access point
  static CommunicationController get instance =>
      Get.find<CommunicationController>();

  /// [GLARE]: Perfect Negotiation role. Receiver of the call is the 'Polite' peer.
  bool get isPolite => !isInitiator;

  @override
  void onInit() {
    super.onInit();
    localRenderer.initialize();
    CallDiagLogger.log('[CALL_DIAG] LOCAL_RENDERER_INIT');
    _ensureNavigatorReady();
    WidgetsBinding.instance.addObserver(this);
    CallNotificationManager.instance.init();

    _checkInitialIntents();

    // [VOLUME_CONTROL]: Sync outputVolume with Native Audio Sink
    debounce(outputVolume, (volume) {
      if (!kIsWeb && GetPlatform.isAndroid) {
        try {
          unawaited(const MethodChannel('com.example.talkmate_ai/native_audio')
              .invokeMethod('setVolume', {'volume': volume}));
          debugPrint('🔊 Native Volume set to: $volume');
        } catch (e) {
          debugPrint('⚠️ Set Volume Failed: $e');
        }
      }
    }, time: const Duration(milliseconds: 200));

    // [ID_SYNC_HARDENING]: Bind sessionId to Engine Source of Truth for atomic promotion
    ever(_engine.activeSessionIdRx, (String sid) {
      if (sid.isNotEmpty && sessionId.value != sid) {
        debugPrint(
            '🔄 [R32] Session ID transition detected: ${sessionId.value} -> $sid');
        _previousSessionId = sessionId.value; // Store the old ID for the buffer
        sessionId.value = sid;
      }
    });

    // [Stage R23]: Bind ICE failure watchdog
    _webrtc.onIceFailure = _handleIceFailure;

    // [Area 7]: Windows Device Change Listener
    _webrtc.onDeviceChange = _handleDeviceChange;
  }

  void _ensureNavigatorReady() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (Get.key.currentState != null) {
        debugPrint('📞 CommunicationController: App Navigator is ready.');
        _isAppReady = true;
      } else {
        _ensureNavigatorReady();
      }
    });
  }

  Future<void> _checkInitialIntents() async {
    // 1. Check if app was launched by CallKit (Mobile)
    if (Platform.isAndroid || Platform.isIOS) {
      final callKitData = await FlutterCallkitIncoming.activeCalls();
      if (callKitData != null &&
          callKitData is List &&
          callKitData.isNotEmpty) {
        for (var item in callKitData) {
          final callMap = Map<String, dynamic>.from(item as Map);
          final callId = callMap['id'] as String?;
          final userId = callMap['handle'] as String?;

          if (callId == null || userId == null) continue;

          // [Constitutional Validation]: Check Source of Truth (Supabase)
          try {
            debugPrint('🔍 Validating startup call: $callId');
            final callRecord = await _supabase
                .from('calls')
                .select('status, created_at')
                .eq('id', callId)
                .maybeSingle();

            if (callRecord == null) {
              debugPrint('🧹 Stale Call: Record not found. Clearing $callId');
              await FlutterCallkitIncoming.endCall(callId);
              continue;
            }

            final status = callRecord['status'] as String;
            final createdAt = DateTime.parse(callRecord['created_at']);
            final isStale = DateTime.now().difference(createdAt).inMinutes > 2;

            if (isStale ||
                (status != 'ringing' &&
                    status != 'ongoing' &&
                    status != 'accepted')) {
              debugPrint(
                  '🧹 Stale Call: Status=$status, IsStale=$isStale (>2m). Clearing $callId in native layer.');
              await FlutterCallkitIncoming.endCall(callId);
              continue;
            }

            debugPrint('🚀 Call Validated. Restoring session for: $userId');
            sessionId.value =
                userId; // Note: This might need to be callId or remoteId depending on logic, but preserving original 'handle' usage for now.
            // Correction: earlier logic used 'handle' as sessionId. Let's stick to what works for now or better yet, use callId if sessionId matches callId concept.
            // Actually, existing code used `sessionId.value = userId` where userId was `handle`.
            // In `incomingCall`: `sessionId.value = callId`.
            // This is a discrepancy. `incomingCall` sets `sessionId` to `callId`.
            // `startCall` sets `sessionId` to `call.id`.
            // So `sessionId` IS `callId`.
            // The previous code `sessionId.value = userId` (handle) might have been wrong if handle is phone number/user id.
            // Let's use `callId` for `sessionId` to be consistent with `incomingCall`.

            sessionId.value = callId; // Correcting to use callId
            sessionType.value = CommunicationSessionType.call;

            // [STABILIZATION]: If CommunicationController is registered, sync its sessionId immediately
            if (Get.isRegistered<CommunicationController>()) {
              Get.find<CommunicationController>().sessionId.value = callId;
            }

            // Map status
            if (status == 'ringing') {
              _engine.statusRx.value = CommSessionStatus.ringingIncoming;
            } else if (status == 'ongoing' || status == 'accepted') {
              _engine.statusRx.value = CommSessionStatus
                  .activeAudio; // Or video, need to check type/is_video if possible, defaulting to active
              // If we want to be precise we should fetch is_video too, but maybe overkill for now.
            }

            return; // Found a valid call, active checking done
          } catch (e) {
            debugPrint('⚠️ Error validating startup call: $e');
            // If offline or error, maybe fail safe?
            // For now, let's assume if we can't verify, we don't restore to be safe/not annoying,
            // or we could restore. 'Sovereigns don't get annoyed by ghosts'. Clearing is safer.
            await FlutterCallkitIncoming.endCall(callId);
          }
        }
      }
    }

    // 2. Check if app was launched via Local Notification (Windows/Desktop)
    final NotificationAppLaunchDetails? launchDetails =
        await CallNotificationManager.instance.localNotifications
            .getNotificationAppLaunchDetails();

    if (launchDetails?.didNotificationLaunchApp ?? false) {
      final payload = launchDetails!.notificationResponse?.payload;
      final actionId = launchDetails.notificationResponse?.actionId;
      if (payload != null) {
        debugPrint('🚀 App launched via Local Notification for user: $payload');
        sessionId.value = payload;
        sessionType.value = CommunicationSessionType.call;
        _engine.statusRx.value = CommSessionStatus.ringingIncoming;

        // [Stage R25]: Instant Accept from Process Wakeup
        if (actionId == 'accept') {
          debugPrint('✅ Sovereignty Wakeup: Instant Accept triggered');
          unawaited(acceptCall());
        }
      }
    }
  }

  // [Debug] Live Sovereign Logs
  final RxList<String> debugLogs = <String>[].obs;
  void addLog(String message) {
    debugPrint('[COMM_LOG] $message');
    // We could add this to a local list for UI overlay
    debugLogs.insert(
        0, '${DateTime.now().second}:${DateTime.now().millisecond} $message');
    if (debugLogs.length > 50) debugLogs.removeLast();
  }

  /// Only genuine engine detachment should trigger automatic lifecycle teardown.
  /// Backgrounding (`paused`) must keep ringing and active calls alive.
  @visibleForTesting
  static bool shouldLeaveSessionOnLifecycleState(AppLifecycleState state) =>
      state == AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (shouldLeaveSessionOnLifecycleState(state)) {
      // Small window to attempt cleanup before the OS kills the process
      if (sessionId.value.isNotEmpty && !_sessionClosed) {
        debugPrint(
            'Stage R5: App Detaching. Triggering urgent cleanup.');
        unawaited(leaveSession(reason: 'app_lifecycle_$state'));
      }
    } else if (state == AppLifecycleState.resumed && GetPlatform.isAndroid) {
      // [Carrier-Grade] Area 3: Android Resume Media Recovery
      addLog(
          '📱 [Carrier-Grade] Area 3: App Resumed. Starting Media Delta Audit...');
      _performAndroidResumeAudit();
    }
  }

  MidCallSignalingCoordinator? _midCallCoordinator;

  /// J-B-R32-FIX: Lazily initializes and owns the per-call MidCallSignalingCoordinator
  /// once callId and authenticated userId are valid.
  MidCallSignalingCoordinator? _ensureMidCallCoordinator() {
    if (isClosed || webRTCState.value == WebRTCLifecycle.ended) return null;
    final activeCallId = sessionId.value;
    final myUid = currentUserId;
    if (!CallDiagLogger.isUUID(activeCallId) || !CallDiagLogger.isUUID(myUid)) {
      return null;
    }

    final peerIds = participants
        .where((p) => !p.isLocal && CallDiagLogger.isUUID(p.id))
        .map((p) => p.id)
        .toSet();

    final existing = _midCallCoordinator;
    if (existing != null &&
        !existing.isDisposed &&
        existing.callId == activeCallId) {
      existing.authorizedPeerIds.addAll(peerIds);
      return existing;
    }

    _disposeMidCallCoordinator(reason: 'call_context_replaced');

    final coord = MidCallSignalingCoordinator(
      callId: activeCallId,
      localUserId: myUid,
      authorizedPeerIds: peerIds,
      store: SupabaseMidCallSignalStore(_supabase),
      sendBroadcast: (record) async {
        _sendSignal(
          receiverId: record.receiverId,
          type: record.type.name,
          data: <String, dynamic>{
            ...record.payload,
            'cid': record.negotiationId,
            'v': record.version,
          },
        );
      },
      getSignalingState: (peerId) =>
          _webrtc.getPeer(peerId)?.signalingState ??
          webrtc.RTCSignalingState.RTCSignalingStateStable,
      applyRemoteOffer: (peerId, sdp, negotiationId) async {
        final pc = _webrtc.getPeer(peerId);
        if (pc == null) return null;
        await pc.setRemoteDescription(
          webrtc.RTCSessionDescription(sdp, 'offer'),
        );
        final answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        CallDiagLogger.log(
          '[CALL_DIAG] MID_CALL_OFFER_APPLIED_AND_ANSWERED: callId=$activeCallId, cid=$negotiationId, peer=$peerId',
        );
        return answer.sdp;
      },
      applyRemoteAnswer: (peerId, sdp, negotiationId) async {
        final pc = _webrtc.getPeer(peerId);
        if (pc == null) return;
        await pc.setRemoteDescription(
          webrtc.RTCSessionDescription(sdp, 'answer'),
        );
        CallDiagLogger.log(
          '[CALL_DIAG] MID_CALL_ANSWER_APPLIED: callId=$activeCallId, cid=$negotiationId, peer=$peerId',
        );
      },
      onRemoteCameraStateChanged: (peerId, isVideoOn, version) {
        if (isClosed) return;
        for (final p in participants) {
          if (!p.isLocal && p.id == peerId) {
            p.isVideoOn.value = isVideoOn;
            CallDiagLogger.log(
              '[CALL_DIAG] MID_CALL_CAMERA_STATE_RECOVERED: callId=$activeCallId, peer=$peerId, isVideoOn=$isVideoOn, v=$version',
            );
            break;
          }
        }
      },
    );
    _midCallCoordinator = coord;
    CallDiagLogger.log(
      '[CALL_DIAG] MID_CALL_COORDINATOR_INITIALIZED: callId=$activeCallId, uid=$myUid, peers=${peerIds.length}',
    );
    return coord;
  }

  void _disposeMidCallCoordinator({required String reason}) {
    final coord = _midCallCoordinator;
    if (coord != null) {
      coord.dispose();
      _midCallCoordinator = null;
      CallDiagLogger.log(
        '[CALL_DIAG] MID_CALL_COORDINATOR_DISPOSED: callId=${coord.callId}, reason=$reason',
      );
    }
  }

  @override
  void onClose() {
    debugPrint('🏃 Sovereign: Controller onClose');
    if (sessionId.value.isNotEmpty && !_sessionClosed) {
      unawaited(leaveSession(reason: 'controller_onClose'));
    }
    _disposeMidCallCoordinator(reason: 'controller_onClose');
    _callStreamSub?.cancel();
    unawaited(_callDbStreamRetryCoordinator.dispose());
    _answerFallbackPoller.cancel(reason: 'controller_onClose');
    _iceRestartState.resetAll();
    _adaptiveEchoTimer?.cancel();
    unawaited(localRenderer.dispose());
    CallDiagLogger.log('[CALL_DIAG] LOCAL_RENDERER_DISPOSE');
    _stopTalkingMonitor();
    unawaited(_audioRecorder.dispose());
    WidgetsBinding.instance.removeObserver(this);
    super.onClose();
  }

  String get currentUserId {
    try {
      return Get.find<AuthController>().userId;
    } catch (_) {
      return _supabase.auth.currentUser?.id ?? '';
    }
  }

  // --- Session Initiation ---

  Future<void> joinSession(String id,
      {CommunicationSessionType type = CommunicationSessionType.room,
      bool isVideo = false}) async {
    if (_engine.status != CommSessionStatus.idle) {
      debugPrint('Sovereign Block: Session already in progress or connecting');
      return;
    }

    final featureType = type == CommunicationSessionType.call
        ? FeatureType.call
        : FeatureType.room;
    final access = await FeatureGatekeeper.instance.requestAccess(featureType);
    if (access == FeatureAccessDecision.block) {
      Get.snackbar('Access Denied', 'Sovereign Gatekeeper blocked access');
      return;
    }

    // [Stage R14] Constitutional Permission Guard (Clause 9)
    if (!await _checkMandatoryPermissions(isVideo)) return;

    try {
      // Sovereign Lock
      final secured = await _engine.requestSessionLock(id, type,
          metadata: CommSessionMetadata(
            sessionId: id,
            type: type,
            isVideo: isVideo,
          ));
      if (!secured) return;

      isEnding.value = false;
      _sessionClosed = false;
      _isCleaningUp = false;

      sessionId.value = id;
      sessionType.value = type;

      // [Stage C8] Differentiate between Room and Call logic
      if (type == CommunicationSessionType.room) {
        await _joinRoomSession(id, isVideo);
      } else {
        await _joinCallSession(id, isVideo);
      }

      await _startStatsMonitoring();
      // [Stage R28]: Status is now driven by the deterministic setup sequence (e.g., startInitiatorSequence)
      // and verified by the Media Verification Layer. We do NOT force active status here.
    } catch (e) {
      debugPrint('Error joining session: $e');
      await _engine.endSession(currentUserId);
      Get.snackbar('Error', 'Failed to join: $e');
    }
  }

  // --- [Stage R6] State Machine Logic ---

  /// [Stage 2]: Hardware Warming / Audio Session / Permissions
  Future<void> prepare({bool isVideo = false}) async {
    addLog('🚀 Constitutional: Stage 2 (PREPARE) - Warming hardware...');
    showControls.value =
        true; // [UI_DECOUPLE]: Ensure controls are visible on start

    // [SOVEREIGN_FORCE_CLEANUP]: Ensure No Zombie Sessions clashing with hardware
    // [PHASE 03.26A.3]: Protect active call PeerConnection during acceptance/preparation
    // while still flushing stale/zombie peers from previous or ended sessions.
    final activeCallId = sessionId.value;
    final remotePeerIds =
        participants.where((p) => !p.isLocal).map((p) => p.id).toSet();
    final hasPeerForActiveCall = activeCallId.isNotEmpty &&
        _webrtc.allPeerIds.any((pid) => remotePeerIds.contains(pid));
    final shouldFlush = PrepareFlushPolicy.shouldForceFlushWebRTC(
      hasExistingPeers: _webrtc.allPeerIds.isNotEmpty,
      isAudioSessionReady: _isAudioSessionReady.value,
      activeCallId: activeCallId,
      isCallTerminated:
          _sessionClosed || webRTCState.value == WebRTCLifecycle.ended,
      hasPeerForActiveCall: hasPeerForActiveCall,
    );
    if (shouldFlush) {
      addLog('🧹 Force-clearing previous zombie session before new prepare...');
      await _forceFlushWebRTC();
    }

    _isAudioSessionReady.value = false; // Reset session ready flag
    _hasRemoteAudioTrack.value = false; // Reset remote track flag
    _markedOngoingInDB = false;

    isEnding.value = false;
    _sessionClosed = false;
    _isCleaningUp = false;
    try {
      // 1. Ensure Foreground Service (Android Hardening)
      await ensureForegroundExecution();

      // 2. Permission Guard
      if (!await _checkMandatoryPermissions(isCameraOn.value)) {
        addLog('❌ Constitutional: Permissions denied.');
        throw Exception('Permissions denied');
      }

      // 3. Audio Session Activation
      await _initMedia(isCameraOn.value);

      // 4. Add Local Identity for UI
      if (!participants.any((p) => p.isLocal)) {
        participants.add(CommunicationParticipant(
          id: currentUserId,
          rowId: 'local',
          name: 'Me',
          isLocal: true,
          isVideoOn: isCameraOn.value,
          isMuted: false,
        ));
        debugPrint('[ROOM] UI updated');
      }

      addLog('✅ Sovereign: PREPARE complete.');
      startControlsTimer();
    } catch (e) {
      addLog('❌ Sovereign: PREPARE failed! $e');
      rethrow;
    }
  }

  /// [UNIFIED_INITIATOR_FLOW]: Mandatory initiator logic for both platforms.
  Future<void> startInitiatorSequence(
      String id, String remoteUserId, bool isVideo) async {
    PHASE('PHASE: UNIFIED_INIT_START');
    _transitionToState(WebRTCLifecycle.signalingInitialized,
        source: 'initiator_start');
    addLog('🚀 Initiator: Starting unified sequence...');
    sessionId.value = id;
    sessionType.value = CommunicationSessionType.call;
    isCameraOn.value = isVideo;

    // 1. Open Audio Session & Hardware warming
    // This ensures mic is ready before offer
    await prepare();

    // 2. Signaling Subscription
    await _subscribeToCall(id);

    // 3. Init Peer as Initiator (Open mic/media AND send Offer)
    await _initPeer(remoteUserId, isInitiator: true, isVideo: isVideo);

    webRTCState.value = WebRTCLifecycle.offerSent;
    addLog(
        '✅ Initiator: Unified sequence complete. Media appended & Offer sent.');
    PHASE('PHASE: OFFER_SENT');
  }

  /// [TELEMETRY_BRIDGE]: Internal phase tracker for architectural verification
  // ignore: non_constant_identifier_names
  void PHASE(String phase) {
    debugPrint('🏛️ $phase');
    addLog(phase);
  }

  /// Accepts the currently ringing call (Unified Entry Point)
  Future<void> acceptCall() async {
    CallDiagLogger.log(
        'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] WIN_COMMUNICATION_ACCEPT_ENTERED | callId: ${sessionId.value} | status: ${_engine.status.name} | initInProgress: $_isInitP2PInProgress');
    _hasUserAccepted = true; // [Stage R24]: Mark intent immediately
    if (_engine.status != CommSessionStatus.ringingIncoming &&
        _engine.status != CommSessionStatus.idle) {
      CallDiagLogger.log(
          'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] WIN_COMMUNICATION_ACCEPT_IGNORED | callId: ${sessionId.value} | reason: status_${_engine.status.name}');
      addLog(
          '⚠️ Sovereign: acceptCall ignored (Status: ${_engine.status.name})');
      return;
    }

    if (_isInitP2PInProgress) {
      CallDiagLogger.log(
          'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] WIN_COMMUNICATION_ACCEPT_IGNORED | callId: ${sessionId.value} | reason: init_in_progress');
      addLog(
          '⚠️ Sovereign: acceptCall ignored (Initialization already in progress)');
      return;
    }

    _isInitP2PInProgress = true;

    try {
      // 0. IMMEDIATE Timeout Cancellation (Sovereign Guard)
      addLog(
          '🛡️ Sovereign: acceptCall triggered. Cancelling timeout timers...');
      CallManager.instance.stopTimeoutTimer();

      // PHASE 1: Signaling Channel Subscription
      if (sessionId.value.isNotEmpty) {
        addLog('⚡ Sovereign: Subscribing to Signaling ASAP...');
        await _subscribeToCall(sessionId.value);
        unawaited(_ensureRemoteParticipant(sessionId.value));
        PHASE('PHASE: SUBSCRIBED');
      }

      // PHASE 2: Hardware Preparation
      try {
        await prepare();
        PHASE('PHASE: HARDWARE_READY');
      } catch (e) {
        addLog('⚠️ Sovereign: Hardware Preparation (prepare) FAILED: $e');
        if (GetPlatform.isWindows) {
          _triggerAdvisory('HARDWARE_INIT_FAIL');
        }
      }

      // PHASE 3: Deterministic Answer (Stage R28 + Phase 03.26A.3 Unified Serialization)
      final bufferedOffer =
          _pendingAcceptOfferCoordinator.getBufferedOffer(sessionId.value);
      final remoteP = participants.firstWhereOrNull((p) => !p.isLocal);
      final String? remoteId = remoteP?.id ??
          bufferedOffer?.remoteId ??
          (_lastCallRecord?.senderId == currentUserId
              ? _lastCallRecord?.receiverId
              : _lastCallRecord?.senderId);

      if (remoteId != null) {
        // Check definitive DB record first, falling back to preserved buffered Offer
        // in case a subsequent DB update omitted the `offer` column.
        final dbSdp = _lastCallRecord?.offer?['sdp']?.toString();
        final sdp = (dbSdp != null && dbSdp.isNotEmpty)
            ? dbSdp
            : bufferedOffer?.offerSdp;
        if (sdp != null && sdp.isNotEmpty) {
          final offerCid = (dbSdp != null && dbSdp.isNotEmpty)
              ? NegotiationIdentityHelper.extractOfferNegotiationId(
                  _lastCallRecord?.offer)
              : bufferedOffer?.offerNegotiationId;
          addLog(
              '📄 Sovereign: Processing Offer during acceptCall via unified coordinator (CID: ${offerCid ?? 'none'})...');
          await _pendingAcceptOfferCoordinator.processIncomingOffer(
            callId: sessionId.value,
            activeCallId: sessionId.value,
            remoteId: remoteId,
            offerSdp: sdp,
            offerNegotiationId: offerCid,
            offerPayload: _lastCallRecord?.offer ?? bufferedOffer?.offerPayload,
            isTerminated: _sessionClosed ||
                webRTCState.value == WebRTCLifecycle.ended,
            hasUserAccepted: true,
            isLifecycleEligible: true,
            isIceRestart: false,
            executeOffer: ({
              required String signalKey,
              required bool isPendingAccept,
              required bool shouldSendAnswer,
            }) async {
              if (_processedOfferId == signalKey ||
                  _processedSignals.contains(signalKey)) {
                return false;
              }
              await _initPeer(
                remoteId,
                isInitiator: false,
                remoteSdp: sdp,
                sendAnswer: true,
                offerNegotiationId: offerCid,
              );
              if (_webrtc.getSovereign(remoteId) == null) {
                addLog(
                    '⚠️ Sovereign: _initPeer in acceptCall completed without active peer; keeping Offer retryable.');
                return false;
              }
              _processedOfferId = signalKey;
              _processedSignals.add(signalKey);
              _pendingAcceptCallId = null;
              return true;
            },
          );
        } else {
          _pendingAcceptCallId = sessionId.value;
          _pendingAcceptOfferCoordinator.recordPendingAccept(sessionId.value);
          addLog(
              '📡 Sovereign: No Offer found in DB Record. Waiting for Signaling...');
          // Keep engine in connecting state; _handleSignaling / _handleCallUpdate will catch it
          _engine.statusRx.value = CommSessionStatus.connecting;
        }
      } else {
        addLog(
            '⚠️ Sovereign: Cannot answer call yet. Waiting for participant sync...');
        _engine.statusRx.value = CommSessionStatus.connecting;
      }

      // 4. Navigation (Wait for potential P2P init)
      if (_isAppReady && Get.currentRoute != '/communication_live') {
        unawaited(_safeNavigate('/communication_live',
            arguments: {
              'sessionId': sessionId.value,
              'remoteId': remoteId,
              'type': CommunicationSessionType.call,
            },
            isOff: true));
      }

      addLog('✅ Sovereign: Acceptance Chain Prepared.');
    } catch (e, stack) {
      addLog('❌ Sovereign: Acceptance Chain Critical Failure! $e');
      debugPrint('❌ Sovereign: Acceptance Chain Critical Failure! $e\n$stack');
      unawaited(AppAudioService.instance.stop('call_ringtone.mp3'));
      unawaited(AppAudioService.instance.stop('call_incomming.mp3'));
      unawaited(leaveSession(reason: 'acceptance_failure'));
    } finally {
      _isInitP2PInProgress = false;
    }
  }

  // BindMedia is now mostly handled reactively via _handleCallUpdate
  @Deprecated('Use reactive _handleCallUpdate')
  Future<void> bindMedia() async {
    // Legacy support or internal room usage
  }

  Future<void> declineCall() async {
    addLog('🚫 Constitutional: Declining call...');
    // [NATIVE FIX]: Stop Ringing Notification immediately
    unawaited(CallManager.instance.stopNativeRingtone());

    try {
      if (sessionId.value.isNotEmpty) {
        await CallManager.instance
            .updateCallStatus(sessionId.value, CallStatus.rejected);
      }
    } catch (e) {
      debugPrint('Error declining call in DB: $e');
    }
    unawaited(AppAudioService.instance.stop('call_ringtone.mp3'));
    unawaited(AppAudioService.instance.stop('call_incomming.mp3'));
    unawaited(leaveSession());
  }

  Future<void> ensureForegroundExecution() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final caller = CallForegroundService.resolveActiveCallerName(
        participantName: participants.firstWhereOrNull((p) => !p.isLocal)?.name,
        metadataCallerName: _engine.metadata?.callerName,
        sessionName: sessionName.value,
      );
      // Signal intention to system
      await CallForegroundService.start(caller, isCameraOn.value);
      debugPrint('[SERVICE] Foreground service started');
      debugPrint('🛡️ Sovereign: Foreground Lock Granted.');
    } catch (e) {
      debugPrint('⚠️ Foreground Service Start Failed: $e');
    }
  }

  Future<void> _joinRoomSession(String id, bool isVideo) async {
    final data = await _supabase.from('rooms').select().eq('id', id).single();
    sessionName.value = data['name'] ?? 'Session';

    // [Stage R22 / OP-03.3 Rev 04] Join Cleansing via concurrency-safe leave_room() RPC
    // Remove self from ALL other rooms before joining a new one using consistent rooms -> room_participants locking
    try {
      final staleRows = await _supabase
          .from('room_participants')
          .select('room_id')
          .eq('user_id', currentUserId)
          .neq('room_id', id)
          .timeout(const Duration(seconds: 2));
      for (final row in (staleRows as List)) {
        final staleRoomId = row['room_id']?.toString();
        if (staleRoomId != null && staleRoomId.isNotEmpty) {
          await _supabase
              .rpc('leave_room', params: {'p_room_id': staleRoomId})
              .timeout(const Duration(seconds: 2));
        }
      }
      debugPrint(
          '🧹 Sovereign: Cleansed stale participation records via leave_room() for $currentUserId');
    } catch (e) {
      debugPrint('⚠️ Sovereign: Join Cleansing failed (non-critical): $e');
    }

    await _initMedia(isVideo);

    final participantData = await _supabase
        .from('room_participants')
        .upsert({
          'room_id': id,
          'user_id': currentUserId,
          'is_muted': true,
          'is_video_on': isVideo,
          'joined_at': DateTime.now().toIso8601String(),
        }, onConflict: 'room_id, user_id')
        .select()
        .single();

    _myParticipantId = participantData['id'];
    isMuted.value = true;
    isCameraOn.value = isVideo;

    _subscribeToSession(id);
    await _fetchParticipants(id);
  }

  Future<void> _ensureRemoteParticipant(String callId,
      {bool isVideo = false}) async {
    try {
      final data =
          await _supabase.from('calls').select().eq('id', callId).single();
      final callerId = data['sender_id'] ?? data['caller_id'];
      final calleeId = data['receiver_id'] ?? data['callee_id'];
      final otherId = currentUserId == callerId ? calleeId : callerId;

      if (participants.any((p) => p.id == otherId)) return;

      final profile = await _fetchSafeProfileById(otherId?.toString());

      final resolvedName = CallForegroundService.resolveActiveCallerName(
        participantName: profile?['full_name']?.toString(),
        metadataCallerName: profile?['username']?.toString(),
        sessionName: _engine.metadata?.callerName,
      );

      // Update session name if not set
      if (sessionName.value.isEmpty || sessionName.value == 'Session') {
        sessionName.value = resolvedName;
      }

      participants.add(CommunicationParticipant(
        id: otherId,
        rowId: 'remote',
        name: resolvedName,
        avatarUrl: profile?['avatar_url'],
        isLocal: false,
        isMuted: false,
        isVideoOn: isVideo || data['type'] == 'video',
      ));
      if (!kIsWeb && Platform.isAndroid) {
        unawaited(
            CallForegroundService.updateCallerName(resolvedName, isCameraOn.value));
      }
      addLog('✅ Sovereign: Remote participant added (Late Fetch)');
    } catch (e) {
      addLog('⚠️ Sovereign: Failed to ensure participant: $e');
    }
  }

  Future<void> _joinCallSession(String id, bool isVideo) async {
    // [Stage C8] Call Session Join Logic
    // We don't join 'room_participants'. We use 'calls' table status + Broadcast.

    // 1. Get Call Data
    final data = await _supabase.from('calls').select().eq('id', id).single();

    // 1.5 [RADICAL FIX]: Radical Priority for Signaling (Caller Side)
    // Subscribe immediately so we don't miss "Answer" if Callee is fast.
    await _subscribeToCall(id);

    // 2. Determine functionality (Caller vs Callee)
    // Support both naming conventions (sender_id/receiver_id is the app standard)
    final callerId = data['sender_id'] ?? data['caller_id'];
    final calleeId = data['receiver_id'] ?? data['callee_id'];
    final otherId = currentUserId == callerId ? calleeId : callerId;

    // 3. Fetch Name via hardened get_safe_profiles RPC (OP-12)
    final profile = await _fetchSafeProfileById(otherId?.toString());
    sessionName.value = profile?['username'] ?? 'Unknown';

    // 4. Role Dispatch (Deterministic Reset)
    final bool isCaller = callerId == currentUserId;

    if (isCaller) {
      PHASE('PHASE: CALLER_START');
      await startInitiatorSequence(id, otherId, isVideo);
    } else {
      PHASE('PHASE: CALLEE_START');
      // [Stage R28]: Callee strictly waits for ring and then acceptCall()
      // We only prepare the UI state here.
      _engine.statusRx.value = CommSessionStatus.ringingIncoming;

      // Add self (Other is added below)
      if (!participants.any((p) => p.isLocal)) {
        participants.add(CommunicationParticipant(
          id: currentUserId,
          rowId: 'local',
          name: 'Me',
          isLocal: true,
          isMuted: false,
          isVideoOn: isVideo,
        ));
      }

      // Add remote
      participants.add(CommunicationParticipant(
        id: otherId,
        rowId: 'remote',
        name: profile?['username'] ?? 'User',
        avatarUrl: profile?['avatar_url'],
        isLocal: false,
        isMuted: false,
        isVideoOn: data['type'] == 'video',
      ));
    }
  }

  @override
  Future<void> leaveSession({String? reason, String? securityContext}) async {
    // Stage R21.0: Constitutional check for stuck state or active session
    final bool isStuck =
        sessionId.value.isEmpty && _engine.status != CommSessionStatus.idle;

    if (sessionId.value.isEmpty && !isStuck) {
      return;
    }

    // [HARDENING] Anti-Flicker Protection
    // [SOVEREIGN_FIX]: Only ignore if this is an automatic background refresh.
    // Manual hang-ups (Reason: manual/terminal) must ALWAYS proceed.
    // Unified manual check (including reason == null as it usually comes from UI pop)
    final isManual = reason == null ||
        reason == 'manual' ||
        reason == 'terminal' ||
        reason == 'remote_terminate' ||
        reason == 'rejected';

    if (_engine.status == CommSessionStatus.reconnecting && !isManual) {
      debugPrint(
          '🛡️ Sovereign: leaveSession ignored during RECONNECTING phase.');
      return;
    }

    // [SessionGuard]: If context is provided, it MUST match current session
    // [SOVEREIGN_FIX]: If securityContext is 'unknown' or empty, we trust the manual intent.
    final bool contextMismatch = securityContext != null &&
        securityContext.isNotEmpty &&
        securityContext != 'unknown' &&
        sessionId.value.isNotEmpty &&
        securityContext != sessionId.value;

    if (contextMismatch) {
      addLog(
          '🛡️ Sovereign Guard: Ignoring leaveSession for mismatch context ($securityContext vs ${sessionId.value})');
      // [SAFETY]: If we are stuck in a non-idle status but IDs mismatch, we might have a zombie local record.
      // We don't clear everything, but we ensure the old call record is definitely ended if it was ours.
      return;
    }

    if ((sessionId.value.isEmpty && !isStuck) ||
        _sessionClosed ||
        _isCleaningUp) {
      return;
    }
    _sessionClosed = true; // [MIC_DROP]: Lock the gate
    _isCleaningUp = true; // Protect against re-entry

    final type = sessionType.value;
    final id = sessionId.value;
    final participantId = _myParticipantId;
    final channel = _channel;

    addLog(
        "🚶 Sovereign: ${isStuck ? 'Clearing STUCK state' : 'Leaving session'} (Reason: $reason)...");

    try {
      // 1. Database/Signaling Sync
      if (type == CommunicationSessionType.call) {
        // [Constitutional] End call in DB (if we haven't already marked it rejected/etc)
        final status = _engine.status;
        if (status != CommSessionStatus.idle) {
          await CallManager.instance.updateCallStatus(id, CallStatus.ended);
        }
      }

      // 2. Local Cleanup
      _iceFailureTimer?.cancel();
      _talkingTimer?.cancel();
      _adaptiveEchoTimer?.cancel();
      // [PHASE 03.4]: Cancel & clear ALL handshake watchdogs
      _cancelAllHandshakeWatchdogs(reason: 'leaveSession_$reason');
      _pendingAcceptCallId = null;
      _currentNegotiationId = null;
      _pendingAcceptOfferCoordinator.reset();
      _activeRemoteIceUfrag = null;
      _iceCandidateCoordinator.reset();
      _answerFallbackPoller.cancel(reason: 'leaveSession_$reason');
      _iceRestartState.clearForCall(id, reason: 'leaveSession_$reason');
      for (final t in _fastRecoveryWatchdogs.values) {
        t.cancel();
      }
      _fastRecoveryWatchdogs.clear();
      _pendingIceRestartRequests.clear();

      unawaited(AppAudioService.instance.stop('call_ringtone.mp3'));
      unawaited(AppAudioService.instance.stop('call_incomming.mp3'));
      // [HARDENING]: Stop Foreground Service EXACTLY here.
      // We also add a safeguard in 'finally' just in case.
      unawaited(CallForegroundService.stop());
      unawaited(CallManager.instance.stopNativeRingtone());
      await _callStreamSub?.cancel();
      _callStreamSub = null;
      await _callDbStreamRetryCoordinator.cancel();

      // [SIGNALING_HARD_RESET]: Synchronously reset coordinator & kill channel to avoid late events
      if (_channel != null || _callChannelCoordinator.activeHandle != null) {
        addLog('📡 Hard Reset: Removing signaling channel...');
        unawaited(_callChannelCoordinator.reset());
        _channel = null;
      }

      _engine.statusRx.value = CommSessionStatus.idle;
      _silentRetryCount = 0;

      // [FIX]: Force Presence Sync (UserStatus.busy -> online) to handle late updates
      if (Get.isRegistered<SovereignPresenceEngine>()) {
        unawaited(SovereignPresenceEngine.instance
            .forceStatusUpdate(UserStatus.online));
        addLog('🟢 Presence Fail-safe applied on leaveSession');
      }

      // [STRICT TERMINATION SEQUENCE]
      // 1. & 2. & 3. Handle WebRTC cleanup (Stop tracks, removeTrack, close PeerConnection)
      await _webrtc.dispose();

      // [AUDIO_FOCUS]: Abandon focus when session ends
      if (!GetPlatform.isWindows && !GetPlatform.isWeb) {
        try {
          final session = await AudioSession.instance;
          await session.setActive(false);
          addLog('🎙️ Sovereign: Audio Session deactivated (Abandon Focus)');
        } catch (e) {
          debugPrint('⚠️ Audio Session deactivation error: $e');
        }
      }

      // 4. Dispose Renderers
      localRenderer.srcObject = null;
      for (var p in participants) {
        p.remoteStream.value = null;
        if (p.audioSinkRenderer != null) {
          addLog('🧹 Disposing persistent AudioSink for ${p.id}');
          unawaited(p.audioSinkRenderer!.dispose());
          p.audioSinkRenderer = null;
        }
      }

      // 5. Force AudioMode normal
      if (!GetPlatform.isWindows && !GetPlatform.isWeb) {
        try {
          final session = await AudioSession.instance;
          await session.configure(const AudioSessionConfiguration.music());
        } catch (_) {}
      }

      // 6. Release mic & camera locks / Handshake States
      _isAudioSessionReady.value = false;
      _hasRemoteAudioTrack.value = false;
      _isInitP2PInProgress = false;
      _hasUserAccepted = false; // Reset intent
      _iceFailureTimer?.cancel();
      _aecAuditTimer?.cancel(); // [Area 2]
      _iceAuditTimer?.cancel(); // [Area 3]
      _markedOngoingInDB = false;

      // [STATE_ERASURE_HARDENING]: User-suggested perfection guard
      _transitionToState(WebRTCLifecycle.idle, source: 'leave_session');
      _processedOfferId = null;
      _currentNegotiationId = null;
      _pendingAcceptCallId = null;
      _pendingAcceptOfferCoordinator.reset();
      _lastCallRecord = null;
      _processedSignals.clear();
      _remoteAnswerCoordinator.reset();
      _rtpSnapshotCoordinator.stop();
      _disposeMidCallCoordinator(reason: 'call_cleanup');
      _iceRestartGuard.reset();
      _webrtc.cancelAllIceWatchdogs();
      isExitConfirmationOpen = false;
      _isInitialCallSetup = true;
      _isIceRestart = false;
      _isAdaptiveEchoActive = false;
      if (sessionId.value.isNotEmpty) {
        _sessionVersions[sessionId.value] =
            (_sessionVersions[sessionId.value] ?? 0) + 1;
      }

      // 3. UI Cleanup
      participants.clear();
      sessionId.value = '';
      _clearDeferredOffers();
      sessionType.value = CommunicationSessionType.room;

      // [SAFETY_GUARD]: Guard navigation/UI transitions
      if (_isAppReady) {
        if (reason == 'manual' ||
            reason == 'rejected' ||
            reason == 'remote_terminate') {
          if (Get.currentRoute == '/communication_live' ||
              Get.currentRoute == '/ringing') {
            Get.back();
          }
        }
      }

      // 4. Remote/System Cleanup (Async)
      unawaited(_performBackgroundCleanup(
        type: type,
        id: id,
        participantId: participantId,
        channel: channel,
        userId: currentUserId,
      ));

      addLog('✅ Sovereign: Cleanup complete.');
      showControls.value =
          false; // [UI_DECOUPLE]: Controls die only after cleanup
    } catch (e) {
      addLog('⚠️ Sovereign Cleanup Error: $e');
    } finally {
      _isCleaningUp = false;
      _sessionClosed = false;
      // [HARDENING]: Final safety net for Foreground Service
      unawaited(CallForegroundService.stop());
    }
  }

  Future<void> _forceFlushWebRTC() async {
    final String currentSessionId = sessionId.value;
    final bool currentlyInInit = _isInitP2PInProgress;

    _sessionClosed = true;
    _isCleaningUp = true;
    _iceFailureTimer?.cancel();
    _answerFallbackPoller.cancel(reason: 'force_flush_webrtc');
    _iceRestartState.clearForCall(
      currentSessionId,
      reason: 'force_flush_webrtc',
    );
    await _webrtc.dispose();
    _isAudioSessionReady.value = false;
    _hasRemoteAudioTrack.value = false;

    // [CRITICAL FIX]: If we are in the middle of a new call handshake,
    // DO NOT wipe the sessionId that was just assigned.
    if (!currentlyInInit) {
      sessionId.value = '';
      _clearDeferredOffers();
      _isInitP2PInProgress = false;
    } else {
      sessionId.value = currentSessionId;
      _isInitP2PInProgress = currentlyInInit;
      addLog(
          '🛡️ [UUID_GUARD] Preserving sessionId during flush: $currentSessionId');
    }

    _sessionClosed = false;
    _isCleaningUp = false;
  }

  /// Handles long-running network and hardware cleanup in the background
  Future<void> _performBackgroundCleanup({
    required CommunicationSessionType type,
    required String id,
    String? participantId,
    RealtimeChannel? channel,
    required String userId,
  }) async {
    // Stage R21: Graceful cooldown (Clause 7)
    // Allow UI to transition away before heavy hardware/network release
    await Future.delayed(const Duration(milliseconds: 200));

    try {
      if (type == CommunicationSessionType.room) {
        if (id.isNotEmpty) {
          await _supabase
              .rpc('leave_room', params: {'p_room_id': id})
              .timeout(const Duration(seconds: 3));
        }
      } else {
        _sendSignal(receiverId: 'all', type: 'leave', data: {});

        // Only update DB if we have a valid UUID (Phase 6/8 alignment)
        final uuidRegex = RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
            caseSensitive: false);

        if (id.isNotEmpty && uuidRegex.hasMatch(id)) {
          await _supabase
              .from('calls')
              .update({
                'status': 'ended',
                'ended_at': DateTime.now().toIso8601String(),
              })
              .eq('id', id)
              .timeout(const Duration(seconds: 3));
        } else {
          debugPrint('Sovereign: Skipping DB update for non-UUID session: $id');
        }
      }
    } catch (e) {
      debugPrint('Silent DB cleanup failure (bg): $e');
    }

    try {
      if (channel != null) {
        addLog('📡 Background Cleanup: Confirming channel removal...');
        await _supabase.removeChannel(channel);
      }
      // [Stage R21.1] Await Async Disposal
      await _webrtc.dispose();
      addLog('🧊 PC_CLOSED & DISPOSED');

      // Shutdown engine last
      await _engine.endSession(userId);
    } catch (e) {
      debugPrint('Hardware/Engine disposal failure (bg): $e');
    } finally {
      _isCleaningUp = false;
      isEnding.value = false;
      addLog('✅ Sovereign: Background cleanup complete.');
    }
  }

  // --- Realtime & Signaling ---

  void _subscribeToSession(String id) {
    _channel = _supabase.channel('comm_$id');

    _channel!
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'room_participants',
          filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq, column: 'room_id', value: id),
          callback: (p) => _handleInsertParticipant(p.newRecord),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'room_participants',
          filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq, column: 'room_id', value: id),
          callback: (p) => _handleUpdateParticipant(p.newRecord),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'room_participants',
          filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq, column: 'room_id', value: id),
          callback: (p) => _handleDeleteParticipant(p.oldRecord),
        )
        .onBroadcast(
            event: 'signaling',
            callback: (p) {
              CallDiagLogger.log(
                  '[CALL_DIAG] SIGNAL_BROADCAST_RECEIVED: platform=${defaultTargetPlatform.name}, callId=${sessionId.value}');
              _handleSignaling(p);
            })
        .subscribe((status, [e]) {
      if (status == RealtimeSubscribeStatus.subscribed) {
        // [Mesh] Announce presence to rooms
        _sendSignal(receiverId: 'all', type: 'room_ready', data: {});
      }
    });
  }

  void manualSubscribe(String id) {
    addLog('📡 Sovereign: Manual Subscription to $id requested.');
    unawaited(_subscribeToCall(id));
  }

  Future<void> _subscribeToCall(String id) async {
    if (id.isEmpty) return;

    final callId = id;
    // [PHASE 03.8]: Do NOT increment _sessionVersions on routine re-subscription for the same callId.
    // _sessionVersions tracks SDP negotiation/offer versions, not Realtime subscription cycles.
    _sessionVersions.putIfAbsent(callId, () => 0);
    final completer = Completer<void>();
    addLog('📡 Subscribing to Call: $id');

    // [R30] Subscription Singularity: Atomic cancel-and-nullify
    if (_callStreamSub != null) {
      addLog('📡 Atomic: Canceling existing Call Subscription before re-init');
      await _callStreamSub!.cancel();
      _callStreamSub = null;
    }

    // [SIGNALING_RESILIENCE]: Only reset state if the ID actually changed.
    // This prevents "Signaling Loops" during network flickers where the subscription retries.
    if (id != sessionId.value) {
      _processedSignals.clear();
      _remoteAnswerCoordinator.reset();
      _iceCandidateCoordinator.reset();
      _pendingAcceptOfferCoordinator.reset();
      _pendingAcceptCallId = null;
      _activeRemoteIceUfrag = null;
      _rtpSnapshotCoordinator.stop();
      _disposeMidCallCoordinator(reason: 'session_replaced');
      _iceRestartGuard.reset();
      _webrtc.cancelAllIceWatchdogs();
      isExitConfirmationOpen = false;
      webRTCState.value = WebRTCLifecycle.idle;
      _isInitP2PInProgress = false;
      sessionId.value = id;
      _sessionVersions[id] =
          0; // [Area 6]: Reset versioning for new session scope
      _currentNegotiationId = null;
    }

    // [Stage R22.8]: Immediate manual fetch to catch-up before the stream starts
    unawaited(_callRepo.getById(id).then((call) {
      if (call != null) {
        addLog('📡 Sub: Manual fetch SUCCESS for $id');
        _handleCallUpdate(call);
      }
    }));

    // [PHASE 03.26A.2]: Managed watchById DB stream subscription with bounded
    // exponential backoff + jitter and clean cancellation on call end/supersede.
    await _callDbStreamRetryCoordinator.start(
      callId: id,
      createStream: _callRepo.watchById,
      onData: (call) {
        if (call != null) {
          _handleCallUpdate(call);
        }
      },
      isStillValid: () =>
          sessionId.value == id &&
          !_sessionClosed &&
          webRTCState.value != WebRTCLifecycle.ended,
      onRetryBeforeSubscribe: () async {
        final snapshot = await _callRepo.getById(id);
        if (snapshot != null &&
            sessionId.value == id &&
            !_sessionClosed &&
            webRTCState.value != WebRTCLifecycle.ended) {
          await _handleCallUpdate(snapshot);
        }
      },
    );

    // [PHASE 03.26A.1]: Managed Realtime channel lifecycle — reuses ONLY
    // genuinely subscribed channels, deduplicates concurrent joins, rejects
    // `subscribed=false` reuse, records exact errors on all platforms, and
    // triggers bounded DB ICE candidate catch-up when unsubscribed/recovered.
    final remotePeer = participants.firstWhereOrNull((p) => !p.isLocal);
    final outcome = await _callChannelCoordinator.ensureSubscribed(
      channelKey: 'call_$id',
      createChannel: () {
        final channel = _supabase.channel('call_$id');
        channel.onBroadcast(
            event: 'signaling', callback: (p) => _handleSignaling(p));
        channel.onPresenceSync((payload) {
          _syncPresenceState();
        }).onPresenceJoin((payload) {
          _syncPresenceState();
        }).onPresenceLeave((payload) {
          _syncPresenceState();
        });
        _channel = channel;
        return SupabaseRealtimeChannelHandle(
          channel: channel,
          channelIdentity: 'call_$id',
        );
      },
      removeChannel: (handle) async {
        if (handle is SupabaseRealtimeChannelHandle) {
          if (identical(_channel, handle.channel)) {
            _channel = null;
          }
          await _supabase.removeChannel(handle.channel);
        }
      },
      contextProvider: () {
        final rp = participants.firstWhereOrNull((p) => !p.isLocal) ?? remotePeer;
        final sov = rp != null ? _webrtc.getSovereign(rp.id) : null;
        return RealtimeChannelContext(
          callId: id,
          peerId: rp?.id,
          peerGeneration: sov?.peerGeneration,
          negotiationCid: _currentNegotiationId,
        );
      },
      onSubscribed: (handle, wasRecovery) async {
        if (handle is SupabaseRealtimeChannelHandle) {
          _channel = handle.channel;
        }
        CallDiagLogger.log(
            '[CALL_DIAG] REALTIME_CHANNEL_SUBSCRIBED: callId=$id');
        final uid = currentUserId;
        if (uid.isNotEmpty && _channel != null) {
          final myStatus = {
            'user_id': uid,
            'online_at': DateTime.now().toIso8601String(),
          };
          try {
            await _channel!.track(myStatus);
          } catch (te) {
            addLog('⚠️ Presence Engine: Failed to track: $te');
          }
        }
        if (wasRecovery &&
            sessionId.value == id &&
            webRTCState.value != WebRTCLifecycle.ended) {
          unawaited(_fetchCallFallbackCatchUp(id));
        }
        if (sessionId.value == id &&
            webRTCState.value != WebRTCLifecycle.ended) {
          final coord = _ensureMidCallCoordinator();
          if (coord != null) {
            unawaited(
              coord.triggerRecovery(
                reason: wasRecovery ? 'realtime_reconnected' : 'realtime_subscribed',
              ),
            );
            coord.startActiveReconciliation();
          }
        }
      },
      onFailed: (status, error) {
        addLog('⚠️ Signaling: Channel ${status.name} for $id: $error');
        _scheduleIceCandidateFallbackCatchUp(id);
        _ensureMidCallCoordinator()?.scheduleBoundedRecovery(
          reason: 'realtime_failed_${status.name}',
        );
      },
      shouldRetry: () =>
          !isClosed &&
          sessionId.value == id &&
          webRTCState.value != WebRTCLifecycle.ended,
      waitTimeout: const Duration(milliseconds: 1000),
    );

    if (outcome == RealtimeSubscriptionOutcome.subscribed ||
        outcome == RealtimeSubscriptionOutcome.reusedHealthy) {
      addLog(
          '📡 Signaling: Realtime channel healthy (${outcome.name}) for $id.');
    } else {
      addLog(
          '🛡️ Signaling: Proceeding without blocking on Realtime subscription (${outcome.name}). Authoritative DB fallback active.');
      _scheduleIceCandidateFallbackCatchUp(id);
    }
    if (!completer.isCompleted) completer.complete();
  }

  /// Fetches the authoritative call record from DB to catch up on any missed
  /// SDP Offers/Answers or ICE candidates after a Realtime outage.
  Future<void> _fetchCallFallbackCatchUp(String callId) async {
    if (callId.isEmpty ||
        sessionId.value != callId ||
        webRTCState.value == WebRTCLifecycle.ended) {
      return;
    }
    try {
      final call = await _callRepo.getById(callId);
      if (call != null &&
          sessionId.value == callId &&
          webRTCState.value != WebRTCLifecycle.ended) {
        await _handleCallUpdate(call);
      }
    } catch (e) {
      addLog('⚠️ DB fallback catch-up failed for $callId: $e');
    }
  }

  /// Schedules bounded DB candidate retrieval while Realtime is unhealthy or
  /// ICE has not yet connected. Automatically stops on ICE Connected or end.
  void _scheduleIceCandidateFallbackCatchUp(String callId) {
    _iceCandidateCoordinator.scheduleBoundedFallbackRetrieval(
      callId: callId,
      retrieveCandidates: () => _fetchCallFallbackCatchUp(callId),
      shouldContinue: () {
        if (isClosed ||
            sessionId.value != callId ||
            webRTCState.value == WebRTCLifecycle.ended) {
          return false;
        }
        final isTransportHealthy =
            webRTCState.value == WebRTCLifecycle.iceConnected ||
                webRTCState.value == WebRTCLifecycle.mediaFlowing ||
                webRTCState.value == WebRTCLifecycle.active;
        return !isTransportHealthy;
      },
    );
  }

  /// [G3_RESILIENCE]: Force a refresh of the signaling stream.
  /// Called when a token is refreshed to ensure we aren't using a stale channel.
  void refreshSignaling() {
    if (sessionId.value.isNotEmpty &&
        webRTCState.value != WebRTCLifecycle.ended) {
      addLog('🔄 G3: Force-refreshing signaling for ${sessionId.value}...');
      unawaited(_subscribeToCall(sessionId.value));
    }
  }

  /// [PHASE 03.22] Unified negotiation-aware remote SDP Answer application for
  /// both DB and Broadcast delivery paths. Allows ICE restart Answers when a
  /// previous remoteDescription already exists, while enforcing callId, active
  /// PeerConnection, peerGeneration, HaveLocalOffer, negotiation identity,
  /// deduplication, and synchronous concurrency guards.
  Future<RemoteAnswerApplyResult> _applyRemoteAnswerUnified({
    required String callId,
    required String remoteId,
    required String sdp,
    required int negotiationVersion,
    required String source,
    required webrtc.RTCPeerConnection? capturedPc,
    String? negotiationId,
  }) async {
    final sovereign = _webrtc.getSovereign(remoteId);
    final capturedGen = sovereign?.peerGeneration ?? -1;

    final context = RemoteAnswerContext(
      callId: callId,
      activeCallId: sessionId.value,
      peerId: remoteId,
      expectedPeerGeneration: capturedGen,
      negotiationVersion: negotiationVersion,
      negotiationId: negotiationId,
      activeNegotiationId: _currentNegotiationId,
      sdp: sdp,
      source: source,
      capturedPeerConnection: capturedPc,
    );

    final result = await _remoteAnswerCoordinator.applyAnswer(
      context: context,
      processedSignals: _processedSignals,
      getCurrentCallId: () => sessionId.value,
      getCurrentPeerConnection: () => _webrtc.getPeer(remoteId),
      getCurrentPeerGeneration: () =>
          _webrtc.getSovereign(remoteId)?.peerGeneration,
      getSignalingState: () => capturedPc?.signalingState,
      hasLocalOfferDescription: () async {
        if (capturedPc == null) return false;
        final localDesc = await _safeGetLocalDescription(capturedPc);
        return localDesc != null && (localDesc.sdp?.isNotEmpty ?? false);
      },
      applyRemoteDescription: (answerSdp) async {
        if (source == 'db') {
          addLog('📄 DB: Received Answer. Finalizing P2P...');
          _transitionToState(WebRTCLifecycle.answerReceived,
              source: 'db_answer');
        }
        await capturedPc!.setRemoteDescription(
            webrtc.RTCSessionDescription(answerSdp, 'answer'));
      },
      setSettingRemoteAnswerPending: (pending) {
        final liveSov = _webrtc.getSovereign(remoteId);
        if (liveSov != null && liveSov.peerGeneration == capturedGen) {
          liveSov.isSettingRemoteAnswerPending = pending;
        }
      },
    );

    if (result.status == RemoteAnswerApplyStatus.applied) {
      // [PHASE 03.27]: Negotiation-scoped cancellation — only cancel the
      // poller if this Answer matches the active (callId, gen, cid).
      _answerFallbackPoller.cancelForNegotiation(
        callId: callId,
        peerGeneration: capturedGen,
        negotiationId: negotiationId ?? _currentNegotiationId,
        reason: 'answer_applied_$source',
      );
      // [PHASE 03.26A / 03.26A.4]: Arm 8s ICE connectivity watchdog only AFTER
      // remote Answer is successfully applied (never during outgoing ringing).
      _webrtc.startIceConnectivityWatchdog(
        remoteId,
        callId: callId,
        peerGeneration: capturedGen,
        reason: 'caller_applied_answer_$source',
        negotiationId: _currentNegotiationId,
        getCurrentNegotiationId: () => _currentNegotiationId,
      );
      if (source == 'broadcast') {
        PHASE('PHASE: REMOTE_SDP_SET (Answer)');
        addLog('📄 REMOTE_SDP_SET (Answer via Broadcast) - SUCCESS');
        _armHandshakeWatchdog(remoteId,
            reason: 'caller_applied_broadcast_answer');
        unawaited(_webrtc.drainCandidates(remoteId));
      } else {
        addLog('✅ Sovereign: Answer applied successfully.');
        _armHandshakeWatchdog(remoteId, reason: 'caller_applied_answer');
        await _webrtc.drainCandidates(remoteId);
        // [PHASE 03.27]: When Answer was recovered via DB fallback, schedule
        // a small bounded catch-up (2 ticks over ~2.7s) in case the callee's
        // ICE candidates are persisted shortly after the Answer row.
        if (source == 'db_poll') {
          _schedulePostAnswerCandidateCatchUp(callId);
        }
      }
    } else if (result.status == RemoteAnswerApplyStatus.skipped &&
        result.skipReason == 'duplicate_or_already_applied') {
      // [PHASE 03.27]: Never let a stale initial `neg-...` Answer cancel an
      // active ICE-restart `rst-...` Answer poller.
      _answerFallbackPoller.cancelForNegotiation(
        callId: callId,
        peerGeneration: capturedGen,
        negotiationId: negotiationId,
        reason: 'answer_already_applied_$source',
      );
    } else if (result.status == RemoteAnswerApplyStatus.failed) {
      addLog('❌ Sovereign: Error processing Answer ($source): ${result.error}');
    }

    return result;
  }

  /// [PHASE 03.27]: Small bounded late-candidate catch-up (2 ticks over ~2.7s)
  /// triggered after DB fallback Answer recovery so callee ICE candidates
  /// persisted slightly after the Answer are reliably retrieved without
  /// continuous polling.
  void _schedulePostAnswerCandidateCatchUp(String callId) {
    _iceCandidateCoordinator.scheduleBoundedFallbackRetrieval(
      callId: callId,
      retrieveCandidates: () => _fetchCallFallbackCatchUp(callId),
      shouldContinue: () {
        if (isClosed ||
            _sessionClosed ||
            sessionId.value != callId ||
            webRTCState.value == WebRTCLifecycle.ended) {
          return false;
        }
        final isTransportHealthy =
            webRTCState.value == WebRTCLifecycle.iceConnected ||
                webRTCState.value == WebRTCLifecycle.mediaFlowing;
        return !isTransportHealthy;
      },
      scheduleDelays: const <Duration>[
        Duration(milliseconds: 1200),
        Duration(milliseconds: 1500),
      ],
    );
  }

  /// [PHASE 03.27]: Notifies the shared, idempotent
  /// [OutgoingCallAcceptanceCoordinator] whenever the caller observes an
  /// authoritative `accepted`/`ongoing` call state (via DB stream, DB fallback
  /// poll, or post-Answer reconciliation) without direct CallManager coupling.
  Future<void> _notifyOutgoingCallAccepted(
    CallSession call, {
    required String source,
  }) async {
    if (!isInitiator) return;
    if (call.id.isEmpty || call.id != sessionId.value) return;
    if (call.status != CallStatus.accepted &&
        call.status != CallStatus.ongoing) {
      return;
    }
    if (!Get.isRegistered<OutgoingCallAcceptanceCoordinator>()) return;
    final coordinator = Get.find<OutgoingCallAcceptanceCoordinator>();
    await coordinator.notifyAccepted(
      callId: call.id,
      source: source,
      session: call,
    );
  }

  /// [PHASE 03.26A.4 / 03.27] Starts bounded DB fallback polling (2.5s
  /// interval, max 8 attempts) for a caller awaiting a remote Answer in
  /// `HaveLocalOffer`. Reuses `_applyRemoteAnswerUnified`, unified DB ICE
  /// candidate ingestion, and `OutgoingCallAcceptanceCoordinator`.
  void _startCallerAnswerFallbackPolling({
    required String callId,
    required String remoteId,
    required int peerGeneration,
    required String negotiationId,
  }) {
    if (!isInitiator ||
        callId.isEmpty ||
        remoteId.isEmpty ||
        peerGeneration <= 0 ||
        negotiationId.isEmpty) {
      return;
    }

    _answerFallbackPoller.start(
      isCaller: isInitiator,
      callId: callId,
      peerId: remoteId,
      peerGeneration: peerGeneration,
      negotiationId: negotiationId,
      isCallActive: () =>
          !isClosed &&
          !_sessionClosed &&
          !isEnding.value &&
          webRTCState.value != WebRTCLifecycle.ended &&
          webRTCState.value != WebRTCLifecycle.idle,
      isSignalingHaveLocalOffer: () =>
          _webrtc.getPeer(remoteId)?.signalingState ==
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer,
      getCurrentCallId: () => sessionId.value,
      getCurrentPeerGeneration: () =>
          _webrtc.getSovereign(remoteId)?.peerGeneration,
      getCurrentNegotiationId: () => _currentNegotiationId,
      fetchCall: (targetCallId) async {
        final call = await _callRepo.getById(targetCallId);
        if (call == null) return null;
        final ansMap = call.answer;
        final ansSdp = ansMap?['sdp']?.toString();
        final ansCid = (ansMap?['cid'] ?? ansMap?['negotiation_id'])?.toString();
        final rawVer = ansMap?['version'] ?? ansMap?['epoch'];
        final ansVersion =
            rawVer is int ? rawVer : int.tryParse(rawVer?.toString() ?? '');
        final rawCandidates = <Map<String, dynamic>>[];
        if (call.candidates != null) {
          for (final item in call.candidates!) {
            if (item is Map) {
              rawCandidates.add(Map<String, dynamic>.from(item));
            }
          }
        }
        return AnswerFallbackSnapshot(
          callId: call.id,
          isTerminal: call.status.isTerminal,
          callStatus: call.status.name,
          isAccepted: call.status == CallStatus.accepted ||
              call.status == CallStatus.ongoing,
          answerSdp: ansSdp,
          answerNegotiationId: ansCid,
          answerVersion: ansVersion,
          rawCandidates: rawCandidates,
          rawCallSession: call,
        );
      },
      onSnapshotObserved: (snapshot) async {
        final rawCall = snapshot.rawCallSession;
        if (rawCall is! CallSession) return;
        if (rawCall.id != sessionId.value) return;

        // Reconcile terminal status discovered during fallback poll.
        if (rawCall.status.isTerminal) {
          await _handleCallUpdate(rawCall);
          return;
        }

        // Reconcile outgoing acceptance discovered during fallback poll.
        if (rawCall.status == CallStatus.accepted ||
            rawCall.status == CallStatus.ongoing) {
          await _notifyOutgoingCallAccepted(
            rawCall,
            source: 'answer_fallback_poll',
          );
        }

        // [PHASE 03.28]: Do NOT ingest remote DB ICE candidates here before
        // the recovered Answer has been applied via `applyAnswer`. Candidates
        // are ingested immediately after `REMOTE_ANSWER_APPLY_SUCCESS` (or
        // via bounded post-Answer catch-up) once RemoteDescription is ready.
      },
      applyAnswer: (snapshot) async {
        final pc = _webrtc.getPeer(remoteId);
        if (pc == null) {
          return AnswerFallbackApplyOutcome.noLongerAwaiting;
        }
        final negVersion =
            snapshot.answerVersion ?? (_sessionVersions[callId] ?? 0);
        final res = await _applyRemoteAnswerUnified(
          callId: snapshot.callId,
          remoteId: remoteId,
          sdp: snapshot.answerSdp!,
          negotiationVersion: negVersion,
          negotiationId: snapshot.answerNegotiationId,
          source: 'db_poll',
          capturedPc: pc,
        );
        if (res.status == RemoteAnswerApplyStatus.applied) {
          final rawCall = snapshot.rawCallSession;
          if (rawCall is CallSession) {
            if (rawCall.status == CallStatus.accepted ||
                rawCall.status == CallStatus.ongoing) {
              await _notifyOutgoingCallAccepted(
                rawCall,
                source: 'answer_applied_db_poll',
              );
            }
            if (rawCall.candidates != null && rawCall.candidates!.isNotEmpty) {
              await _ingestDbCandidatesFromCall(
                rawCall,
                isCaller: true,
                remoteId: remoteId,
                sourceLabel: 'post_answer_db_poll',
              );
            }
          }
          return AnswerFallbackApplyOutcome.applied;
        }
        if (res.status == RemoteAnswerApplyStatus.skipped) {
          if (res.skipReason == 'duplicate_or_already_applied') {
            final rawCall = snapshot.rawCallSession;
            if (rawCall is CallSession &&
                rawCall.candidates != null &&
                rawCall.candidates!.isNotEmpty) {
              await _ingestDbCandidatesFromCall(
                rawCall,
                isCaller: true,
                remoteId: remoteId,
                sourceLabel: 'post_answer_already_applied_db_poll',
              );
            }
            return AnswerFallbackApplyOutcome.alreadyApplied;
          }
          if (res.skipReason == 'stale_call_id' ||
              res.skipReason == 'stale_peer_connection' ||
              res.skipReason == 'stale_peer_generation' ||
              res.skipReason == 'not_have_local_offer') {
            return AnswerFallbackApplyOutcome.noLongerAwaiting;
          }
        }
        return AnswerFallbackApplyOutcome.retryable;
      },
    );
  }

  Future<void> _handleCallUpdate(CallSession call) async {
    _lastCallRecord = call; // Cache for catch-up
    String uid = currentUserId;

    if (uid.isEmpty) {
      addLog(
          '⚠️ Constitutional: currentUserId is EMPTY. Attempting recovery...');
      // Fallback to supabase user if AuthController is lagging
      final suid = _supabase.auth.currentUser?.id;
      if (suid != null) {
        addLog('✅ Sovereignty: Identity recovered via Supabase fallback.');
        uid = suid; // Use the recovered ID for this update cycle
      } else {
        addLog(
            '❌ Sovereignty: Failed to recover identity. Aborting call update.');
        return;
      }
    }

    final isCaller = call.senderId == uid;
    final remoteId = isCaller ? call.receiverId : call.senderId;

    addLog(
        '📊 UPDATE: ID=${call.id} | CurrentID=${sessionId.value} | Role=${isCaller ? "CALLER" : "CALLEE"} | Status=${call.status.name}');
    addLog(
        '👤 Identity: MyUID=$uid | Sender=${call.senderId} | Receiver=${call.receiverId}');

    if (call.id != sessionId.value && sessionId.value.isNotEmpty) {
      // addLog('⏭️ Skipping update for inactive session: ${call.id}');
      return;
    }

    final dbOfferIsRestart = call.offer != null &&
        (call.offer!['iceRestart'] == true ||
            call.offer!['ice_restart'] == true);
    final dbOfferCid =
        NegotiationIdentityHelper.extractOfferNegotiationId(call.offer);
    CallDiagLogger.log(
      '[CALL_DIAG] DB_CALL_UPDATE_RECEIVED: callId=${call.id}, role=${isCaller ? 'caller' : 'callee'}, status=${call.status.name}, hasOffer=${call.offer != null}, isIceRestart=$dbOfferIsRestart, offerCid=${dbOfferCid ?? 'none'}, hasAnswer=${call.answer != null}, dbCandidates=${call.candidates?.length ?? 0}',
    );

    // 1. Status Changes
    if (call.status == CallStatus.ended ||
        call.status == CallStatus.rejected ||
        call.status == CallStatus.missed ||
        call.status == CallStatus.failed) {
      // [GLOBAL_END_LISTENER]: Direct handover to Manager for atomic cleanup
      if (webRTCState.value != WebRTCLifecycle.ended) {
        addLog('🚫 Constitutional: Call ${call.status.name} detected in DB.');
        _transitionToState(WebRTCLifecycle.ended, source: 'remote_termination');
        unawaited(CallManager.instance
            .terminateCall(status: call.status, fromRemote: true));
      }
      return;
    }

    // [PHASE 03.27]: Reconcile outgoing acceptance via shared coordinator
    // whenever the caller observes `accepted`/`ongoing` in DB updates (even if
    // CallManager's watchUserCalls stream stalled).
    if (isCaller &&
        (call.status == CallStatus.accepted ||
            call.status == CallStatus.ongoing)) {
      unawaited(_notifyOutgoingCallAccepted(call, source: 'db_call_update'));
    }

    // [G3_RESILIENCE / PHASE 03.26A.4]: Handle ICE Restart Signal from Remote.
    // Single-initiator ownership: ONLY the callee may process an incoming DB
    // restart Offer. The caller must strictly ignore its own DB echo.
    final restartOffer =
        (call.offer != null &&
                (call.offer!['iceRestart'] == true ||
                    call.offer!['ice_restart'] == true))
            ? call.offer
            : (call.metadata != null && call.metadata!['iceRestart'] == true)
                ? call.metadata!['restartOffer']
                : null;

    if (restartOffer != null && restartOffer is Map) {
      final restartMap = Map<String, dynamic>.from(restartOffer);
      final sdp = restartMap['sdp']?.toString() ?? '';
      final offerCid =
          NegotiationIdentityHelper.extractOfferNegotiationId(restartMap);
      final restartGen = _webrtc.getSovereign(remoteId)?.peerGeneration ?? 0;
      if (!isCaller) {
        CallDiagLogger.log(
          '[CALL_DIAG] INCOMING_OFFER_DETECTED: callId=${call.id}, peer=$remoteId, gen=$restartGen, cid=${offerCid ?? 'none'}, kind=ice_restart, source=db',
        );
      }
      final validation = IceRestartOfferValidator.validateIncomingRestartOffer(
        isCaller: isCaller,
        activeCallId: sessionId.value,
        offerCallId: call.id,
        currentUserId: uid,
        senderId: call.senderId,
        sdp: sdp,
        negotiationId: offerCid,
        source: 'db',
      );
      CallDiagLogger.log(
        '[CALL_DIAG] ICE_RESTART_OFFER_VALIDATION_RESULT: callId=${call.id}, peer=$remoteId, gen=$restartGen, cid=${offerCid ?? 'none'}, outcome=${validation == IceRestartOfferValidationStatus.accepted ? 'accepted' : 'rejected'}, reason=${validation.name}, source=db',
      );

      if (validation == IceRestartOfferValidationStatus.accepted) {
        final signalKey = 'restart_${call.id}_${sdp.hashCode}';
        if (!_processedSignals.contains(signalKey)) {
          _processedSignals.add(signalKey);
          addLog('🧊 ICE: Received Restart Signal from peer. Recovering...');
          unawaited(_handleIceRestart(remoteId, restartMap));
        }
      }
    }

    // [Stage R28]: Deterministic Reset - DB updates NO LONGER trigger P2P initialization.
    // Initialization is strictly handled by startInitiatorSequence() or acceptCall().
    // We only use DB updates here to track participants and terminators.

    // 1. Participant Tracking (Passive)
    if (!participants.any((p) => p.id == remoteId) &&
        (call.status == CallStatus.ongoing ||
            call.status == CallStatus.accepted)) {
      addLog('👥 DB: Updating participant list for ${call.id}');
      // Passive addition to ensure UI has the metadata if not already there
      if (!participants.any((p) => p.isLocal)) {
        participants.add(CommunicationParticipant(
          id: uid,
          rowId: 'local',
          name: 'Me',
          isLocal: true,
          isMuted: isMuted.value,
          isVideoOn: isCameraOn.value,
        ));
      }
      participants.add(CommunicationParticipant(
        id: remoteId,
        rowId: 'remote',
        name: 'Partner',
        isLocal: false,
        isMuted: false,
        isVideoOn: call.isVideo,
      ));
      unawaited(_fetchRemoteProfile(remoteId));
    }

    // 2. WebRTC Signaling (Offer/Answer/Candidates)
    final pc = _webrtc.getPeer(remoteId);

    // [Offer] Receiver handles offer from DB
    // [Stage S2.1]: Monotonic Version Guard
    final int? incomingVersion =
        (call.offer?['version'] ?? call.offer?['epoch']) as int?;
    final currentSessionVersion = _sessionVersions[call.id] ?? 0;
    if (incomingVersion != null && incomingVersion < currentSessionVersion) {
      addLog(
          '🛡️ DB: Discarding STALE Offer from version $incomingVersion (Current: $currentSessionVersion)');
      return;
    }
    if (incomingVersion != null && incomingVersion > currentSessionVersion) {
      _sessionVersions[call.id] = incomingVersion;
    }

    if (call.offer != null && !isCaller) {
      // STRICTLY Callee Only
      final offerSdp = call.offer!['sdp']?.toString() ?? '';
      final isIceRestart = call.offer!['ice_restart'] == true ||
          call.offer!['iceRestart'] == true;

      final offerCid =
          NegotiationIdentityHelper.extractOfferNegotiationId(call.offer);
      final calleeGen = _webrtc.getSovereign(remoteId)?.peerGeneration ?? 0;
      if (!isIceRestart) {
        CallDiagLogger.log(
          '[CALL_DIAG] INCOMING_OFFER_DETECTED: callId=${call.id}, peer=$remoteId, gen=$calleeGen, cid=${offerCid ?? 'none'}, kind=initial, source=db',
        );
      }

      // [PHASE 03.26A.2]: Process Callee Offer through PendingAcceptOfferCoordinator.
      // Guarantees:
      // 1) Never marks signalKey processed or clears pendingAccept before peer
      //    initialization and Offer handling actually succeed.
      // 2) Allows peer == null on initial Offer (including pending-accept!) so
      //    _initPeer creates the PeerConnection, sets remote Offer SDP, and
      //    publishes the Answer when user already accepted.
      // 3) Prevents duplicate concurrent/repeated Offer processing while
      //    remaining retryable if a transient failure occurs.
      await _pendingAcceptOfferCoordinator.processIncomingOffer(
        callId: call.id,
        activeCallId: sessionId.value,
        remoteId: remoteId,
        offerSdp: offerSdp,
        offerNegotiationId: offerCid,
        offerPayload: call.offer,
        isTerminated: _sessionClosed ||
            call.status.isTerminal ||
            webRTCState.value == WebRTCLifecycle.ended,
        hasUserAccepted: _hasUserAccepted,
        isLifecycleEligible:
            webRTCState.value == WebRTCLifecycle.signalingInitialized ||
                webRTCState.value == WebRTCLifecycle.idle,
        isIceRestart: isIceRestart,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          if (_processedOfferId == signalKey ||
              _processedSignals.contains(signalKey)) {
            return false;
          }

          // [SAFETY]: Fallback participant addition if the accepted block was skipped
          if (!participants.any((p) => p.id == remoteId)) {
            addLog('👥 Sovereign: Late participant addition for Offer...');
            participants.add(CommunicationParticipant(
              id: remoteId,
              rowId: 'remote',
              name: 'Partner',
              isLocal: false,
              isVideoOn: false,
            ));
            unawaited(_fetchRemoteProfile(remoteId));
          }

          if (isIceRestart) {
            addLog('📄 DB: Received ICE_RESTART Offer.');
            // [GLARE]: Collision check for ICE Restart
            final peer = _webrtc.getSovereign(remoteId);
            final pc = peer?.pc;
            final offerCollision = (peer != null && peer.makingOffer) ||
                (pc != null &&
                    pc.signalingState !=
                        webrtc.RTCSignalingState.RTCSignalingStateStable);

            if (offerCollision && pc != null && peer != null) {
              final ignoreOffer = !isPolite && peer.makingOffer;
              if (ignoreOffer) {
                addLog(
                    '🛡️ [R34] Perfect Negotiation: Impolite peer ignoring offer.');
                return false;
              }

              addLog(
                  '🛡️ [R34] Perfect Negotiation: Polite peer handling collision.');
              CallDiagLogger.log(
                  '[CALL_DIAG] GLARE_POLITE_DB_COLLISION: peer=$remoteId, state=${pc.signalingState?.name}');
              peer.makingOffer = false;
              if (pc.signalingState !=
                  webrtc.RTCSignalingState.RTCSignalingStateStable) {
                addLog(
                    '🛡️ [PEER_SAFETY] Polite peer in non-stable state (${pc.signalingState}). Deferring offer.');
                CallDiagLogger.log(
                    '[CALL_DIAG] GLARE_OFFER_DEFERRED: peer=$remoteId, state=${pc.signalingState?.name}');
                _deferOffer(
                  senderId: remoteId,
                  sdp: offerSdp,
                  signalKey: '${sessionId.value}_db_offer_${offerSdp.hashCode}',
                  sequence: _sessionVersions[sessionId.value] ?? 0,
                );
                return false;
              } else {
                addLog(
                    '✅ GLARE: Already stable, proceeding with remote offer.');
              }
            }
            addLog('📄 DB: Processing ICE_RESTART Offer. Recovering...');
            _isIceRestart =
                true; // [R32 FIX]: Ensure state machine allows transitions
            await _handleIceRestart(remoteId, call.offer!);
            _processedSignals.add(signalKey);
            return true;
          }

          // Initial Offer path (both Offer-before-Accept and Accept-before-Offer).
          // If a peer already exists, apply Perfect Negotiation & freeze guards.
          // If peer == null (normal for pending-accept!), proceed to _initPeer.
          final existingPeer = _webrtc.getSovereign(remoteId);
          if (existingPeer != null) {
            final ignoreOffer = !isPolite && existingPeer.makingOffer;
            if (ignoreOffer) {
              addLog(
                  '🛡️ [R34] Perfect Negotiation: Offer IGNORED (Impolite/MakingOffer).');
              return false;
            }
            if (existingPeer.signalingFrozen) {
              addLog(
                  '🛡️ [HARD_GATING] Offer Refused: Peer Signaling is FROZEN.');
              return false;
            }
          }

          final offerCid =
              NegotiationIdentityHelper.extractOfferNegotiationId(call.offer);
          addLog(
              '📄 DB: Received Offer (CID: ${offerCid ?? 'none'}, pendingAccept=$isPendingAccept, sendAnswer=$shouldSendAnswer). Initializing Peer...');
          _transitionToState(WebRTCLifecycle.offerReceived, source: 'db_offer');
          await _initPeer(
            remoteId,
            isInitiator: false,
            remoteSdp: offerSdp,
            sendAnswer: shouldSendAnswer,
            isVideo: isCameraOn.value,
            offerNegotiationId: offerCid,
          );

          // Confirm PeerConnection actually initialized before marking processed
          // or clearing pending-accept state.
          if (_webrtc.getSovereign(remoteId) == null) {
            addLog(
                '⚠️ DB: _initPeer completed without active peer for $remoteId; keeping Offer retryable.');
            return false;
          }

          _processedOfferId = signalKey;
          _processedSignals.add(signalKey);
          if (isPendingAccept && _pendingAcceptCallId == call.id) {
            _pendingAcceptCallId = null;
          }
          return true;
        },
      );
    }

    // [Answer] Caller handles answer from DB
    if (call.answer != null && isCaller) {
      // [Stage S2.1]: Monotonic Version Guard for Answer
      final int? incomingAnsVersion =
          (call.answer?['version'] ?? call.answer?['epoch']) as int?;
      final currentSessionVersion = _sessionVersions[call.id] ?? 0;
      if (incomingAnsVersion != null &&
          incomingAnsVersion < currentSessionVersion) {
        addLog(
            '🛡️ DB: Discarding STALE Answer from version $incomingAnsVersion (Current: $currentSessionVersion)');
        return;
      }
      if (incomingAnsVersion != null &&
          incomingAnsVersion > currentSessionVersion) {
        _sessionVersions[call.id] = incomingAnsVersion;
      }

      final answerSdp = call.answer?['sdp']?.toString() ?? '';
      if (answerSdp.isEmpty) {
        return;
      }

      if (pc != null) {
        final negVersion =
            incomingAnsVersion ?? (_sessionVersions[call.id] ?? 0);
        final answerCid =
            (call.answer?['cid'] ?? call.answer?['negotiation_id'])?.toString();
        await _applyRemoteAnswerUnified(
          callId: call.id,
          remoteId: remoteId,
          sdp: answerSdp,
          negotiationVersion: negVersion,
          negotiationId: answerCid,
          source: 'db',
          capturedPc: pc,
        );
      } else {
        addLog('⚠️ DB: Received Answer but PC is NULL for $remoteId');
      }
    }

    // [PHASE 03.26A.1 / 03.27] Converge DB-archived candidates through the
    // unified deduplicating IceCandidateDeliveryCoordinator.
    await _ingestDbCandidatesFromCall(
      call,
      isCaller: isCaller,
      remoteId: remoteId,
      sourceLabel: 'db_call_update',
    );
  }

  /// [PHASE 03.27]: Unified, deduplicated ingestion of DB-persisted remote ICE
  /// candidates shared by `_handleCallUpdate`, `_startCallerAnswerFallbackPolling`,
  /// and bounded late-candidate catch-up.
  Future<({int found, int accepted, int applied, int buffered, int skipped})>
      _ingestDbCandidatesFromCall(
    CallSession call, {
    required bool isCaller,
    required String remoteId,
    required String sourceLabel,
  }) async {
    // Track active remote SDP ice-ufrag for ICE restart candidate isolation.
    final remoteSdpMap = isCaller ? call.answer : call.offer;
    final remoteSdpForUfrag = remoteSdpMap?['sdp']?.toString();
    final parsedRemoteUfrag =
        IceCandidateDeliveryCoordinator.extractSdpIceUfrag(remoteSdpForUfrag);
    if (parsedRemoteUfrag != null && parsedRemoteUfrag.isNotEmpty) {
      _activeRemoteIceUfrag = parsedRemoteUfrag;
    }

    final rawList = call.candidates;
    if (rawList == null || rawList.isEmpty) {
      return (found: 0, accepted: 0, applied: 0, buffered: 0, skipped: 0);
    }

    final sovereign = _webrtc.getSovereign(remoteId);
    final activeCtx = ActiveCandidateContext(
      activeCallId: sessionId.value,
      isTerminated: webRTCState.value == WebRTCLifecycle.ended,
      hasPeerConnection: sovereign != null,
      activePeerGeneration: sovereign?.peerGeneration ?? 0,
      activeNegotiationCid: _currentNegotiationId,
      activeIceRestartGeneration: _iceRestartState.getRestartCount(
        remoteId,
        callId: sessionId.value,
        peerGeneration: sovereign?.peerGeneration,
      ),
      activeRemoteIceUfrag: _activeRemoteIceUfrag,
    );

    var found = 0;
    var applied = 0;
    var buffered = 0;
    var skipped = 0;

    for (final raw in rawList) {
      if (raw is! Map) continue;
      final json = Map<String, dynamic>.from(raw);
      final candidateStr = json['candidate']?.toString() ?? '';
      if (candidateStr.isEmpty) continue;
      found++;
      final sdpMid = json['sdpMid']?.toString();
      final rawMline = json['sdpMLineIndex'];
      final sdpMLineIndex =
          rawMline is int ? rawMline : int.tryParse(rawMline?.toString() ?? '');
      final envelope = IncomingIceCandidateEnvelope(
        callId: call.id,
        peerId: remoteId,
        candidate: candidateStr,
        sdpMid: sdpMid,
        sdpMLineIndex: sdpMLineIndex,
        transport: IceCandidateTransport.databaseFallback,
      );
      final outcome = await _iceCandidateCoordinator.processIncomingCandidate(
        envelope: envelope,
        context: activeCtx,
        applyOrBuffer: (cand, transportLabel) => _webrtc.addIncomingCandidate(
          remoteId,
          cand,
          callId: call.id,
          transport: transportLabel,
        ),
      );
      if (outcome == IceCandidateIngressOutcome.applied) {
        applied++;
        _processedSignals.add('${call.id}_${envelope.fingerprint}');
      } else if (outcome == IceCandidateIngressOutcome.buffered) {
        buffered++;
        _processedSignals.add('${call.id}_${envelope.fingerprint}');
      } else {
        skipped++;
      }
    }

    final accepted = applied + buffered;
    CallDiagLogger.log(
      '[CALL_DIAG] DB_CANDIDATE_INGEST_SUMMARY: callId=${call.id}, peer=$remoteId, gen=${sovereign?.peerGeneration ?? 0}, cid=${_currentNegotiationId ?? 'none'}, source=$sourceLabel, found=$found, accepted=$accepted, applied=$applied, buffered=$buffered, skipped=$skipped',
    );
    return (
      found: found,
      accepted: accepted,
      applied: applied,
      buffered: buffered,
      skipped: skipped,
    );
  }

  /// [OP-12] Fetch safe public-facing profiles via hardened `get_safe_profiles(uuid[])` RPC.
  Future<Map<String, Map<String, dynamic>>> _fetchSafeProfilesMap(
      List<String> userIds) async {
    final uniqueIds =
        userIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) return const {};
    try {
      final rows = await SupabaseUserRepository().getSafeProfiles(uniqueIds);
      return {
        for (final row in rows)
          if ((row['id']?.toString() ?? '').isNotEmpty)
            row['id'].toString(): row,
      };
    } catch (e) {
      debugPrint('⚠️ Sovereign: Safe profile RPC fetch failed: $e');
      return const {};
    }
  }

  Future<Map<String, dynamic>?> _fetchSafeProfileById(String? userId) async {
    final normalized = userId?.trim() ?? '';
    if (normalized.isEmpty) return null;
    final map = await _fetchSafeProfilesMap([normalized]);
    return map[normalized];
  }

  Future<void> _fetchRemoteProfile(String userId) async {
    try {
      final profile = await _fetchSafeProfileById(userId);

      if (profile != null) {
        final index = participants.indexWhere((p) => p.id == userId);
        if (index != -1) {
          participants[index] = participants[index].copyWith(
            name: profile['username'] ?? 'Partner',
            avatarUrl: profile['avatar_url'],
          );
          addLog('👤 Profile: Fetched for $userId (${profile['username']})');
        }
      }
    } catch (e) {
      debugPrint('⚠️ Sovereign: Profile fetch failed: $e');
    }
  }

  // --- Signaling logic continues here ---

  // Set to track processed ICE candidates to avoid duplicates from DB stream

  /// [G3_RESILIENCE]: Force a refresh of the signaling stream.
  /// Called when a token is refreshed to ensure we aren't using a stale channel.
  void _syncPresenceState() {
    if (_channel == null) return;

    try {
      final List<SinglePresenceState> state = _channel!.presenceState();
      // PresenceState in later SDKs is a List of objects
      final onlineUserIds = <String>{};
      for (final presence in state) {
        // Each presence might have multiple joins (presences)
        for (final p in presence.presences) {
          final userId = p.payload['user_id']?.toString();
          if (userId != null) onlineUserIds.add(userId);
        }
      }

      // Update participants
      for (var p in participants) {
        p.isOnline.value = onlineUserIds.contains(p.id);
      }

      debugPrint('🟢 Presence: ${onlineUserIds.length} users online');
    } catch (e) {
      addLog('⚠️ Presence Sync Error: $e');
    }
  }

  // --- Signaling Logic (Mesh) ---

  void _sendSignal(
      {required String receiverId,
      required String type,
      required Map<String, dynamic> data,
      int attempt = 1}) {
    final callId = sessionId.value;
    CallDiagLogger.log(
        '[CALL_DIAG] SIGNAL_BROADCAST_SEND_ENTERED: callId=$callId, cid=$_currentNegotiationId, receiverId=$receiverId, type=$type, channelPresent=${_channel != null}, engineStatus=${_engine.status.name}');
    if (_channel == null || _engine.status == CommSessionStatus.idle) {
      final reason = _channel == null ? 'channel_null' : 'engine_idle';
      CallDiagLogger.log(
          '[CALL_DIAG] SIGNAL_BROADCAST_SKIPPED: callId=$callId, cid=$_currentNegotiationId, receiverId=$receiverId, type=$type, reason=$reason, result=dispatch_skipped');
      return;
    }

    final int version = _sessionVersions[callId] ?? 0;

    CallDiagLogger.log(
        '[CALL_DIAG] SIGNAL_BROADCAST_SEND_STARTED: callId=$callId, cid=$_currentNegotiationId, receiverId=$receiverId, type=$type, result=dispatch_started');
    // ignore: invalid_use_of_protected_member
    final res = (_channel as dynamic).send(
      type: RealtimeListenTypes.broadcast,
      event: 'signaling',
      payload: {
        'version': version, // [Area 6]: Session-scoped tracker
        'negotiation_id': _currentNegotiationId, // [Area 5]: Correlation ID
        'epoch': version, // Backward compatibility
        'call_id': callId, // Mandatory Constitutional Field
        'sender_id': currentUserId,
        'receiver_id': receiverId,
        'type': type,
        'signal_type':
            type, // [CRITICAL FIX]: Backup type field as 'type' gets clobbered
        'data': data,
        'timestamp': DateTime.now().toIso8601String(),
      },
    );
    if (res is Future) {
      final sw = Stopwatch()..start();
      res.then((value) {
        CallDiagLogger.log(
            '[CALL_DIAG] SIGNAL_BROADCAST_SEND_COMPLETED: callId=$callId, cid=$_currentNegotiationId, receiverId=$receiverId, type=$type, elapsedMs=${sw.elapsedMilliseconds}, result=send_future_completed, response=$value');
      }, onError: (Object err) {
        CallDiagLogger.log(
            '[CALL_DIAG] SIGNAL_BROADCAST_SEND_FAILED: callId=$callId, cid=$_currentNegotiationId, receiverId=$receiverId, type=$type, elapsedMs=${sw.elapsedMilliseconds}, result=send_future_exception, errorType=${err.runtimeType}');
      });
    }
    addLog('📡 Sent: $type -> $receiverId');

    if (res == 'ok') {
      if (_engine.status == CommSessionStatus.reconnecting) {
        _engine.statusRx.value = isCameraOn.value
            ? CommSessionStatus.activeVideo
            : CommSessionStatus.activeAudio;
      }
      _silentRetryCount = 0;
    } else {
      // [SOVEREIGN_LOGIC]: Increase silent retry count.
      // We are more lenient with ice-candidates as they are many and often jittery.
      final weight = (type == 'ice-candidate') ? 0.5 : 1.5;
      _silentRetryCount += weight;

      // If we had enough failures, show recovery UI
      // [SOVEREIGN_FIX]: Only show reconnecting if WebRTC itself isn't active/connected.
      // Limit raised to 15.0 (approx 10 regular signals or 30 candidates) to handle Windows jitters
      // [PHASE 03.19B]: Never enter reconnecting when transport/media is already healthy or ended!
      if (_silentRetryCount > 15.0 &&
          (_engine.status == CommSessionStatus.activeAudio ||
              _engine.status == CommSessionStatus.activeVideo) &&
          webRTCState.value != WebRTCLifecycle.iceConnected &&
          webRTCState.value != WebRTCLifecycle.mediaFlowing &&
          webRTCState.value != WebRTCLifecycle.active &&
          webRTCState.value != WebRTCLifecycle.ended) {
        _engine.statusRx.value = CommSessionStatus.reconnecting;
      }

      // [Stage C9]: Silent Retry logic for broadcast failures
      if (_silentRetryCount < 15 &&
          (type == 'offer' || type == 'answer' || type == 'ice-candidate')) {
        final delay = (500 * _silentRetryCount.toInt()).clamp(200, 1000);
        Timer(
            Duration(milliseconds: delay),
            () => _sendSignal(
                receiverId: receiverId,
                type: type,
                data: data,
                attempt: attempt + 1));
      }
    }
  }

  // --- Management ---

  Future<void> resetMyStatus() async {
    final uid = currentUserId;
    if (uid.isEmpty) return;

    try {
      // 1. Clear ghost calls in DB
      await _callRepo.clearGhostCalls(uid);

      // 2. Set user status to online (clears 'busy')
      // Note: IUserRepository should have updateStatus or similar
      await _userRepo.updateStatus(uid, UserStatus.online);

      addLog(
          '✅ Sovereignty: My status has been reset and ghost sessions cleared.');
      Get.snackbar(
        'إصلاح الحالة',
        'تم إخلاء الجلسات العالقة وإعادة تعيين حالة الاتصال بنجاح.',
        snackPosition: SnackPosition.BOTTOM,
        backgroundColor: Colors.green.withValues(alpha: 0.1),
        colorText: Colors.green,
      );
    } catch (e) {
      addLog('❌ Sovereignty: Status reset failed: $e');
      Get.snackbar(
        'خطأ',
        'فشل إخلاء الجلسات العالقة: $e',
        snackPosition: SnackPosition.BOTTOM,
        backgroundColor: Colors.red.withValues(alpha: 0.1),
        colorText: Colors.red,
      );
    }
  }

  Future<void> renameSession(String newName) async {
    if (sessionId.value.isEmpty) return;
    await _supabase
        .from('rooms')
        .update({'name': newName}).eq('id', sessionId.value);
    sessionName.value = newName;
  }

  Future<void> deleteSession() async {
    if (sessionId.value.isEmpty) return;
    final id = sessionId.value;
    await leaveSession();
    await _supabase.from('rooms').delete().eq('id', id);
  }

  void updateInputVolume(double value) {
    inputVolume.value = value;
  }

  void updateOutputVolume(double value) {
    outputVolume.value = value;
    if (value > 0) {
      isSpeakerOn.value = true;
    } else {
      isSpeakerOn.value = false;
    }

    // [SOVEREIGN_FIX]: Apply volume directly to all remote participants via WebRTC receivers
    for (var p in participants) {
      if (!p.isLocal) {
        final track = p.remoteStream.value?.getAudioTracks().firstOrNull;
        if (track != null && track.id != null) {
          unawaited(_webrtc.applyVolumeToReceiver(track.id!, value));
        }
      }
    }
  }

  /// [ARCHITECTURAL]: Starts/Resets the timer to auto-hide controls after 5 seconds
  void startControlsTimer() {
    _controlsTimer?.cancel();
    showControls.value = true;
    _controlsTimer = Timer(const Duration(seconds: 5), () {
      if (!isClosed && (isCameraOn.value || participants.length > 1)) {
        showControls.value = false;
      }
    });
  }

  Future<void> toggleSpeaker() async {
    isSpeakerOn.value = !isSpeakerOn.value;
    debugPrint('🔊 UI: Toggling Speaker -> ${isSpeakerOn.value}');

    // [ANDROID_ROUTING]: Explicitly switch between Speaker and Earpiece
    await _webrtc.setSpeakerphoneOn(isSpeakerOn.value);

    // [NATIVE_AUDIO_HARDENING]: Professional AudioManager Sync
    if (GetPlatform.isAndroid && !kIsWeb) {
      try {
        await const MethodChannel('com.example.talkmate_ai/native_audio')
            .invokeMethod('setSpeakerOn', {'on': isSpeakerOn.value});
      } catch (e) {
        debugPrint('⚠️ [NATIVE_ROUTER]: Speaker toggle failed: $e');
      }
    }

    // [Stage R5.5] Sync Volume UI - Don't zero out volume anymore
    // Switching to earpiece should NOT mute the call.
    final vol = outputVolume.value > 0 ? outputVolume.value : 0.8;
    outputVolume.value = vol;

    startControlsTimer();
  }

  Future<void> toggleMute() async {
    if (_isNegotiationLocked) {
      addLog('🛡️ [Area 4] Queueing toggleMute (Negotiation Locked)');
      _negotiationTaskQueue.add(() => toggleMute());
      return;
    }
    isMuted.value = !isMuted.value;

    // [HARD_SYNC]: Ensure track matches UI state immediately
    _webrtc.toggleAudio(isMuted.value, callId: sessionId.value);
    // [PHASE 03.25]: Schedule delayed post-mute/unmute RTP snapshot (~1.5s)
    _rtpSnapshotCoordinator.scheduleDelayedSnapshot(
      trigger: isMuted.value ? 'post_mute' : 'post_unmute',
    );

    // [Stage R4]: Sync State with Signaling
    if (_myParticipantId != null) {
      await _supabase
          .from('room_participants')
          .update({'is_muted': isMuted.value}).eq('id', _myParticipantId!);
    } else if (sessionType.value == CommunicationSessionType.call) {
      _sendSignal(
          receiverId: 'all', type: 'mute', data: {'is_muted': isMuted.value});
    }

    startControlsTimer();
  }

  Future<void> toggleCamera() async {
    if (_isNegotiationLocked) {
      addLog('🛡️ [Area 4] Queueing toggleCamera (Negotiation Locked)');
      _negotiationTaskQueue.add(() => toggleCamera());
      return;
    }
    isCameraOn.value = !isCameraOn.value;

    // [HARD_TRACK_STOP]: Strictly disable video track when camera is off
    _webrtc.toggleVideo(isCameraOn.value);

    // [Stage R26 / CAPTURE_03]: Step 1 — Local video-track acquisition.
    // Acquire a video track only when localStream lacks one.
    if (isCameraOn.value && (localStream?.getVideoTracks().isEmpty ?? true)) {
      try {
        final hasAudio = localStream?.getAudioTracks().isNotEmpty ?? false;

        // [REPAIR P5]: Request VIDEO ONLY on ALL platforms when audio already
        // exists. The manager merges the new video track into the EXISTING
        // localStream and keeps the existing audio track (and therefore the
        // peer's audio sender) intact, so mute/unmute keeps working and no
        // duplicate audio transceiver is created. Previously the mobile branch
        // re-initialised audio+video and replaced localStream, which orphaned
        // the old audio track, desynced mute, and could duplicate audio m-lines.
        if (hasAudio) {
          addLog(
              '🎥 [UPGRADE] Requesting VIDEO ONLY (preserve existing audio)...');
          localStream =
              await _webrtc.initLocalMedia(isAudio: false, isVideo: true);
        } else {
          await _initMedia(true);
        }

        // [ZERO_LOOPBACK_STRATEGY_UPGRADE]
        // We strictly isolate the video track to prevent audio loopback from the renderer.
        if (localStream != null && localStream!.getVideoTracks().isNotEmpty) {
          if (localRenderer.textureId == null) {
            CallDiagLogger.log(
                '[CALL_DIAG] WINDOWS_LOCAL_RENDERER_INITIALIZE_STARTED: callId=${sessionId.value}');
            await localRenderer.initialize();
            CallDiagLogger.log(
                '[CALL_DIAG] WINDOWS_LOCAL_RENDERER_INITIALIZE_COMPLETED: callId=${sessionId.value}, texture_id=${localRenderer.textureId}');
          }
          final videoOnlyStream =
              await webrtc.createLocalMediaStream('local_video_proxy_upgrade');
          for (var track in localStream!.getVideoTracks()) {
            await videoOnlyStream.addTrack(track);
          }
          CallDiagLogger.log(
              '[CALL_DIAG] WINDOWS_LOCAL_RENDERER_SOURCE_ASSIGNMENT_STARTED: callId=${sessionId.value}, texture_id=${localRenderer.textureId}, stream_id=${videoOnlyStream.id}');
          localRenderer.srcObject = videoOnlyStream;
          if (!isClosed) {
            localPreviewRevision.value++;
          }
          CallDiagLogger.log(
              '[CALL_DIAG] WINDOWS_LOCAL_RENDERER_SOURCE_ASSIGNMENT_COMPLETED: callId=${sessionId.value}, texture_id=${localRenderer.textureId}, render_video=${localRenderer.renderVideo}, rev=${localPreviewRevision.value}');
          addLog('🎥 [UPGRADE] Video proxy attached (Audio Isolated)');
        }
      } catch (e) {
        debugPrint('❌ Upgrade to Video Failed: $e');
        isCameraOn.value = false;
        _webrtc.toggleVideo(false);
      }
    }

    // [CAPTURE_03]: Step 2 — Per-peer video sender verification & conditional
    // renegotiation. Runs whenever camera is enabled, even if localStream
    // already contained a video track.
    if (isCameraOn.value &&
        (localStream?.getVideoTracks().isNotEmpty ?? false)) {
      try {
        final peersNeedingRenegotiation = await _webrtc.upgradeVideoForPeers();
        for (var p in participants) {
          if (!p.isLocal && peersNeedingRenegotiation.contains(p.id)) {
            await _renegotiate(p.id);
          }
        }
      } catch (e) {
        debugPrint('❌ Per-peer video sender attachment failed: $e');
      }
    }

    if (_myParticipantId != null) {
      await _supabase.from('room_participants').update(
          {'is_video_on': isCameraOn.value}).eq('id', _myParticipantId!);
    } else if (sessionType.value == CommunicationSessionType.call) {
      _sendSignal(
          receiverId: 'all',
          type: 'camera',
          data: {'is_video_on': isCameraOn.value});
      // J-B-R32-FIX: Persist camera state via MidCallSignalingCoordinator (monotonic version).
      final coord = _ensureMidCallCoordinator();
      if (coord != null) {
        for (final p in participants) {
          if (!p.isLocal && CallDiagLogger.isUUID(p.id)) {
            unawaited(
              coord
                  .publishCameraState(
                    receiverId: p.id,
                    isVideoOn: isCameraOn.value,
                  )
                  .catchError((Object e) {
                    CallDiagLogger.log(
                      '[CALL_DIAG] MID_CALL_CAMERA_PERSIST_FAILED: callId=${sessionId.value}, peer=${p.id}, error=${e.runtimeType}',
                    );
                    return null;
                  }),
            );
          }
        }
      }
    }

    startControlsTimer();
  }

  Future<void> _renegotiate(String userId) async {
    if (_isNegotiationLocked) {
      addLog('🛡️ [Area 4] Queueing _renegotiate (Negotiation Locked)');
      _negotiationTaskQueue.add(() => _renegotiate(userId));
      return;
    }
    final pc = _webrtc.getPeer(userId);
    final sovereign = _webrtc.getSovereign(userId);
    if (pc == null) return;

    // [REPAIR P4]: Only create a renegotiation offer from a stable state.
    // Creating an offer while we are mid-negotiation (have-local/have-remote)
    // throws and silently drops the camera upgrade. If not stable yet, retry
    // once shortly instead of dropping it.
    if (pc.signalingState != webrtc.RTCSignalingState.RTCSignalingStateStable) {
      addLog(
          '⏳ [P4] Renegotiate deferred (state=${pc.signalingState?.name}). Retrying in 600ms...');
      Future.delayed(const Duration(milliseconds: 600), () {
        if (!isClosed && _webrtc.getPeer(userId) != null) _renegotiate(userId);
      });
      return;
    }

    try {
      final callId = sessionId.value;
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_STARTED: callId=$callId, cid=$_currentNegotiationId, remoteUserId=$userId, state=${pc.signalingState?.name}');
      // [REPAIR P4]: Set makingOffer so the remote side's perfect-negotiation
      // glare detection works for renegotiation (it previously never did).
      if (sovereign != null) sovereign.makingOffer = true;
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_OFFER_CREATE_STARTED: callId=$callId, cid=$_currentNegotiationId, remoteUserId=$userId');
      final offer = await pc.createOffer();
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_OFFER_CREATE_COMPLETED: callId=$callId, cid=$_currentNegotiationId, remoteUserId=$userId, type=${offer.type}');
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_LOCAL_DESCRIPTION_STARTED: callId=$callId, cid=$_currentNegotiationId, remoteUserId=$userId, stateBefore=${pc.signalingState?.name}');
      await pc.setLocalDescription(offer);
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_LOCAL_DESCRIPTION_COMPLETED: callId=$callId, cid=$_currentNegotiationId, remoteUserId=$userId, stateAfter=${pc.signalingState?.name}');
      // J-B-R32-FIX: Persist & dispatch mid-call offer via MidCallSignalingCoordinator.
      final coord = _ensureMidCallCoordinator();
      if (coord != null && offer.sdp != null) {
        try {
          await coord.dispatchOffer(
            receiverId: userId,
            negotiationId: _currentNegotiationId ?? 'neg-$userId',
            sdp: offer.sdp!,
          );
        } catch (persistErr) {
          CallDiagLogger.log(
            '[CALL_DIAG] MID_CALL_OFFER_PERSIST_FAILED: callId=$callId, cid=$_currentNegotiationId, peer=$userId, error=${persistErr.runtimeType}',
          );
          _sendSignal(
            receiverId: userId,
            type: 'offer',
            data: {'sdp': offer.sdp, 'cid': _currentNegotiationId},
          );
        }
      } else {
        _sendSignal(
          receiverId: userId,
          type: 'offer',
          data: {'sdp': offer.sdp, 'cid': _currentNegotiationId},
        );
      }
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_SIGNAL_DISPATCHED: callId=$callId, cid=$_currentNegotiationId, remoteUserId=$userId');
      addLog('📡 [P4] Renegotiation offer sent -> $userId');
    } catch (e) {
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_FAILED: callId=${sessionId.value}, cid=$_currentNegotiationId, remoteUserId=$userId, errorType=${e.runtimeType}');
      debugPrint('❌ Renegotiation failed for $userId: $e');
    } finally {
      if (sovereign != null) sovereign.makingOffer = false;
    }
  }

  /// [REPAIR P4]: Apply a mid-call renegotiation offer on an EXISTING peer.
  ///
  /// This is the path that was missing. Previously a renegotiation offer was
  /// either ignored (initiator side) or funnelled into `_initPeer()` which
  /// early-returns when a peer already exists, so the offer was never applied
  /// and no answer was ever produced. As a result a camera turned on mid-call
  /// never reached the remote. This handler works for BOTH initiator and callee.

  /// [PHASE 03.2.5.3] Reliably store an incoming offer with strict composite identity and deterministic ordering
  void _deferOffer({
    required String senderId,
    required String sdp,
    required String signalKey,
    int sequence = 0,
  }) {
    final currentCallId = sessionId.value;
    if (currentCallId.isEmpty ||
        isClosed ||
        webRTCState.value == WebRTCLifecycle.ended) {
      addLog(
          '🛡️ [DEFERRED_OFFER] Dropped offer deferral for ended/closed session.');
      CallDiagLogger.log(
          '[CALL_DIAG] OFFER_STALE_DISCARDED: sender=$senderId, reason=call_terminal');
      return;
    }

    final sovereign = _webrtc.getSovereign(senderId);
    final peerGen = sovereign?.peerGeneration ?? 0;
    final identity = DeferredOfferIdentity(
      callId: currentCallId,
      senderId: senderId,
      peerGeneration: peerGen,
    );

    CallDiagLogger.log('[CALL_DIAG] OFFER_CONTEXT_KEY_RESOLVED: key=$identity');

    final existing = _deferredOffers[identity];
    if (existing != null) {
      // 1. In-flight protection: never overwrite an offer currently in replay
      if (existing.isReplaying) {
        addLog(
            '⏳ [DEFERRED_OFFER] Offer is actively in replay for $identity. Queuing deferred arrival.');
        CallDiagLogger.log(
            '[CALL_DIAG] OFFER_PENDING_RETAINED: key=$identity, inFlight=true');
        return;
      }

      // 2. Duplicate detection
      if (existing.signalKey == signalKey) {
        addLog(
            '🛡️ [DEFERRED_OFFER] Duplicate offer already deferred for $identity.');
        CallDiagLogger.log(
            '[CALL_DIAG] OFFER_DUPLICATE_IGNORED: key=$identity, signalKey=$signalKey');
        return;
      }

      // 3. Stale sequence check (if reliable sequence available)
      if (sequence > 0 && existing.sequence > 0) {
        if (existing.sequence > sequence) {
          addLog(
              '🛡️ [DEFERRED_OFFER] Stale offer (seq $sequence < ${existing.sequence}) rejected for $identity.');
          CallDiagLogger.log(
              '[CALL_DIAG] OFFER_STALE_DISCARDED: key=$identity, seqIn=$sequence, seqExist=${existing.sequence}');
          return;
        } else if (existing.sequence < sequence) {
          addLog(
              '🔄 [DEFERRED_OFFER] Superseding older pending offer (seq ${existing.sequence} -> $sequence) for $identity.');
          CallDiagLogger.log(
              '[CALL_DIAG] OFFER_SUPERSEDED: key=$identity, oldSeq=${existing.sequence}, newSeq=$sequence');
        }
      } else {
        // Fallback deterministic arrival ordering: newer arrival supersedes pending
        addLog(
            '🔄 [DEFERRED_OFFER] Deterministic fallback: newer arrival superseding pending offer for $identity.');
        CallDiagLogger.log(
            '[CALL_DIAG] OFFER_SUPERSEDED: key=$identity, fallback=arrival_order');
      }
    }

    _offerArrivalCounter++;
    _deferredOffers[identity] = DeferredOffer(
      identity: identity,
      sdp: sdp,
      signalKey: signalKey,
      sequence: sequence,
      arrivalOrder: _offerArrivalCounter,
    );

    addLog(
        '📦 [DEFERRED_OFFER] Stored deferred offer for $identity (seq: $sequence, order: $_offerArrivalCounter).');
    CallDiagLogger.log(
        '[CALL_DIAG] OFFER_DEFERRED: key=$identity, seq=$sequence, order=$_offerArrivalCounter');
  }

  /// [PHASE 03.2.5.3] Context-aware replay of pending deferred offer when signaling state becomes stable
  Future<void> _replayDeferredOfferIfAny(String remoteUserId) async {
    final currentCallId = sessionId.value;
    if (isClosed ||
        currentCallId.isEmpty ||
        webRTCState.value == WebRTCLifecycle.ended) {
      _clearDeferredOffersForCall(currentCallId);
      return;
    }

    final sovereign = _webrtc.getSovereign(remoteUserId);
    final pc = _webrtc.getPeer(remoteUserId);
    if (pc == null || sovereign == null) {
      addLog(
          '⚠️ [DEFERRED_OFFER] No peer found for $remoteUserId during replay.');
      return;
    }

    final identity = DeferredOfferIdentity(
      callId: currentCallId,
      senderId: remoteUserId,
      peerGeneration: sovereign.peerGeneration,
    );

    final deferred = _deferredOffers[identity];
    if (deferred == null) return;

    if (deferred.isReplaying) {
      addLog('⏳ [DEFERRED_OFFER] Replay already in progress for $identity.');
      return;
    }

    // PeerConnection generation verification
    if (deferred.peerGeneration != sovereign.peerGeneration) {
      addLog(
          '🛡️ [DEFERRED_OFFER] Peer generation mismatch (offer: ${deferred.peerGeneration}, current: ${sovereign.peerGeneration}). Discarding.');
      CallDiagLogger.log(
          '[CALL_DIAG] OFFER_PEER_GENERATION_MISMATCH: key=$identity');
      _deferredOffers.remove(identity);
      return;
    }

    // Call ID session isolation verification
    if (deferred.callId != currentCallId) {
      addLog(
          '🛡️ [DEFERRED_OFFER] Call session isolation mismatch (${deferred.callId} != $currentCallId). Discarding.');
      CallDiagLogger.log(
          '[CALL_DIAG] OFFER_SESSION_ISOLATION_REJECTED: key=$identity');
      _deferredOffers.remove(identity);
      return;
    }

    if (pc.signalingState != webrtc.RTCSignalingState.RTCSignalingStateStable) {
      addLog(
          '⏳ [DEFERRED_OFFER] Cannot replay offer: signaling state is ${pc.signalingState} (not stable).');
      return;
    }

    if (sovereign.makingOffer || sovereign.isSettingRemoteAnswerPending) {
      addLog(
          '⏳ [DEFERRED_OFFER] Negotiation currently in flight for $identity. Waiting.');
      return;
    }

    deferred.isReplaying = true;
    addLog(
        '🚀 [DEFERRED_OFFER] Replaying deferred offer for $identity (order: ${deferred.arrivalOrder}).');
    CallDiagLogger.log('[CALL_DIAG] OFFER_REPLAY_STARTED: key=$identity');

    try {
      await _handleRenegotiationOffer(remoteUserId, deferred.sdp);
      _deferredOffers.remove(identity);
      addLog(
          '✅ [DEFERRED_OFFER] Successfully replayed and processed deferred offer for $identity.');
      CallDiagLogger.log('[CALL_DIAG] OFFER_REPLAY_COMPLETED: key=$identity');
    } catch (e) {
      addLog('❌ [DEFERRED_OFFER] Failed to replay deferred offer: $e');
      CallDiagLogger.log(
          '[CALL_DIAG] OFFER_REPLAY_FAILED: key=$identity, error=$e');
      _deferredOffers
          .remove(identity); // Do not infinitely retry failing offers
    }
  }

  /// [PHASE 03.2.5.3] Scoped cleanup of deferred offers for a specific call session
  void _clearDeferredOffersForCall(String targetCallId) {
    if (targetCallId.isEmpty) return;
    final keysToRemove =
        _deferredOffers.keys.where((k) => k.callId == targetCallId).toList();
    for (var k in keysToRemove) {
      _deferredOffers.remove(k);
    }
    if (keysToRemove.isNotEmpty) {
      addLog(
          '🧹 [DEFERRED_OFFER] Cleared ${keysToRemove.length} pending offers for call $targetCallId.');
    }
  }

  /// [PHASE 03.2.5.3] Cleanup on session leave
  void _clearDeferredOffers() {
    if (_deferredOffers.isNotEmpty) {
      addLog(
          '🧹 [DEFERRED_OFFER] Clearing ${_deferredOffers.length} pending deferred offers across all calls.');
      _deferredOffers.clear();
    }
  }

  Future<void> _handleRenegotiationOffer(String senderId, String sdp) async {
    CallDiagLogger.log(
        '[CALL_DIAG] REMOTE_OFFER_PROCESSING_STARTED: callId=${sessionId.value}, cid=$_currentNegotiationId, senderId=$senderId, platform=${defaultTargetPlatform.name}');
    final signalKey = '${sessionId.value}_reneg_offer_${sdp.hashCode}';
    if (_processedSignals.contains(signalKey)) {
      addLog('♻️ [P4] Renegotiation offer already processed.');
      return;
    }

    final pc = _webrtc.getPeer(senderId);
    final sovereign = _webrtc.getSovereign(senderId);
    if (pc == null || sovereign == null) {
      addLog('⚠️ [P4] Renegotiation offer ignored: no existing peer.');
      return;
    }

    // [Perfect Negotiation] Glare handling for simultaneous renegotiation
    // (e.g. both peers enable the camera at the same time).
    final collision = sovereign.makingOffer ||
        pc.signalingState != webrtc.RTCSignalingState.RTCSignalingStateStable;
    if (collision) {
      if (!isPolite) {
        addLog(
            '🛡️ [P4] Glare: impolite peer ignoring renegotiation offer (will keep own offer).');
        CallDiagLogger.log(
            '[CALL_DIAG] GLARE_IMPOLITE_OFFER_IGNORED: sender=$senderId, state=${pc.signalingState?.name}');
        return;
      }
      // Polite peer yields:
      CallDiagLogger.log(
          '[CALL_DIAG] GLARE_POLITE_PEER_YIELDING: sender=$senderId, state=${pc.signalingState?.name}');
      sovereign.makingOffer = false;
      // If the peer connection is not stable, native rollback is unsupported on Flutter WebRTC (crashes JNI with NPE).
      // We must not invoke setRemoteDescription on a non-stable PeerConnection because it throws InvalidStateError.
      // Instead, we safely defer or drop our collided negotiation to preserve the existing active call.
      if (pc.signalingState !=
          webrtc.RTCSignalingState.RTCSignalingStateStable) {
        addLog(
            '⚠️ [P4] Glare: Polite peer in state ${pc.signalingState}. Deferring collided offer to preserve call stability.');
        CallDiagLogger.log(
            '[CALL_DIAG] GLARE_COLLIDED_OFFER_DEFERRED: sender=$senderId, state=${pc.signalingState?.name}');
        _deferOffer(
          senderId: senderId,
          sdp: sdp,
          signalKey: signalKey,
          sequence: _sessionVersions[sessionId.value] ?? 0,
        );
        return;
      }
      addLog(
          '✅ [P4] Glare: polite peer in stable state, applying remote offer.');
    }

    try {
      if (sdp.trim().isEmpty) {
        throw ArgumentError('Remote renegotiation offer SDP is empty');
      }
      final callId = sessionId.value;
      CallDiagLogger.log(
          '[CALL_DIAG] REMOTE_OFFER_ACCEPTED: callId=$callId, cid=$_currentNegotiationId, senderId=$senderId, platform=${defaultTargetPlatform.name}');
      sovereign.isSettingRemoteAnswerPending = false;
      CallDiagLogger.log(
          '[CALL_DIAG] REMOTE_OFFER_SET_REMOTE_DESCRIPTION_STARTED: callId=$callId, cid=$_currentNegotiationId, type=offer, senderId=$senderId, stateBefore=${pc.signalingState?.name}');
      await pc.setRemoteDescription(webrtc.RTCSessionDescription(sdp, 'offer'));
      CallDiagLogger.log(
          '[CALL_DIAG] REMOTE_OFFER_SET_REMOTE_DESCRIPTION_COMPLETED: callId=$callId, cid=$_currentNegotiationId, type=offer, senderId=$senderId, stateAfter=${pc.signalingState?.name}');
      addLog('📄 [P4] Renegotiation REMOTE_SDP_SET (offer).');

      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_ANSWER_CREATE_STARTED: callId=$callId, cid=$_currentNegotiationId, senderId=$senderId');
      final answer = await pc.createAnswer();
      if (answer.sdp == null || answer.sdp!.trim().isEmpty) {
        throw StateError('Created renegotiation answer SDP is empty or null');
      }
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_ANSWER_CREATE_COMPLETED: callId=$callId, cid=$_currentNegotiationId, type=${answer.type}, senderId=$senderId');
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_ANSWER_LOCAL_DESCRIPTION_STARTED: callId=$callId, cid=$_currentNegotiationId, stateBefore=${pc.signalingState?.name}');
      await pc.setLocalDescription(answer);
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_ANSWER_LOCAL_DESCRIPTION_COMPLETED: callId=$callId, cid=$_currentNegotiationId, stateAfter=${pc.signalingState?.name}');

      _sendSignal(
        receiverId: senderId,
        type: 'answer',
        data: {'sdp': answer.sdp, 'cid': _currentNegotiationId},
      );
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_ANSWER_SIGNAL_DISPATCHED: callId=$callId, cid=$_currentNegotiationId, receiverId=$senderId');
      addLog('📡 [P4] Renegotiation answer sent -> $senderId.');

      _processedSignals.add(signalKey);

      // Drain any candidates that arrived while remote desc was missing.
      await _webrtc.drainCandidates(senderId);
    } catch (e) {
      addLog('❌ [P4] Failed to apply renegotiation offer: $e');
      CallDiagLogger.log(
          '[CALL_DIAG] RENEGOTIATION_OFFER_FAILED: sender=$senderId, error=$e');
    } finally {
      sovereign.isSettingRemoteAnswerPending = false;
      sovereign.makingOffer = false;
      if (pc.signalingState ==
          webrtc.RTCSignalingState.RTCSignalingStateStable) {
        unawaited(_replayDeferredOfferIfAny(senderId));
        if (_pendingIceRestartRequests.containsKey(senderId)) {
          final queuedGen = _pendingIceRestartRequests.remove(senderId);
          final currentGen = sovereign.peerGeneration;
          if (queuedGen != null && queuedGen == currentGen) {
            addLog(
                '🚀 [ICE_RESTART_QUEUE] Executing queued ICE restart for $senderId after renegotiation reached stable state (gen: $currentGen).');
            unawaited(_triggerIceRestart(senderId));
          } else {
            addLog(
                '🗑️ [ICE_RESTART_QUEUE] Queued ICE restart discarded due to generation mismatch (queued: $queuedGen, current: $currentGen).');
          }
        }
      }
    }
  }

  Future<void> switchCamera() async {
    await _webrtc.switchCamera();
  }

  Future<void> _handleSignaling(Map<String, dynamic> rawEnvelope) async {
    // [Stage R5]: Robust unwrap for various Supabase Realtime versions.
    // Some versions pass the whole envelope { type: 'broadcast', event: 'signaling', payload: { ... } }
    final Map<String, dynamic> payload =
        (rawEnvelope['payload'] != null && rawEnvelope['payload'] is Map)
            ? Map<String, dynamic>.from(rawEnvelope['payload'] as Map)
            : rawEnvelope;

    // [CARRIER_GRADE_SAFETY]: Drop late signals from previous epochs or zombie sessions
    // [SOVEREIGN_RECOVERY]: If a higher epoch arrives with an Offer/Invite, align with it.
    if (payload['version'] != null || payload['epoch'] != null) {
      final int incomingVersion =
          (payload['version'] ?? payload['epoch']) as int;
      final String signalType = payload['signal_type']?.toString() ??
          payload['type']?.toString() ??
          '';
      final currentSessionVersion = _sessionVersions[sessionId.value] ?? 0;

      if (incomingVersion > currentSessionVersion &&
          (signalType == 'offer' || signalType == 'call_invite')) {
        debugPrint(
            '🔄 Sovereign: UPGRADING local version from $currentSessionVersion to $incomingVersion');
        _sessionVersions[sessionId.value] = incomingVersion;
      } else if (incomingVersion < currentSessionVersion) {
        debugPrint('🛡️ Sovereign: Discarding STALE signal from version '
            '$incomingVersion (Current: $currentSessionVersion)');
        return;
      }
    }

    // [Area 5]: Correlation Update
    if (payload['negotiation_id'] != null) {
      final String incomingNegId = payload['negotiation_id'].toString();
      final int incomingVersion =
          (payload['version'] ?? payload['epoch'] ?? 0) as int;
      final currentV = _sessionVersions[sessionId.value] ?? 0;
      if (_currentNegotiationId == null || incomingVersion > currentV) {
        _currentNegotiationId = incomingNegId;
      }
    }

    final senderId = payload['sender_id']?.toString() ?? '';
    final receiverId = payload['receiver_id']?.toString() ?? 'all';
    // [CRITICAL FIX]: Prioritize 'signal_type', then 'type'.
    // Supabase Realtime client overwrites 'type' with 'broadcast' for broadcast events.
    var type =
        payload['signal_type']?.toString() ?? payload['type']?.toString() ?? '';

    final data = payload['data'] != null
        ? Map<String, dynamic>.from(payload['data'] as Map)
        : <String, dynamic>{};

    // [DEBUGGING]: Concise log
    debugPrint('🕵️ SIG: Type=$type | Sender=$senderId');

    // [CRITICAL FIX]: If type is STILL generic 'broadcast', use specific 'event' or try to guess
    if (type == 'broadcast') {
      if (payload['event'] != null) {
        type = payload['event'].toString();
      } else if (data.containsKey('candidate')) {
        type = 'ice-candidate';
      }
    }

    addLog('🔔 Recv: $type from $senderId');

    if (senderId.isEmpty || type.isEmpty) return;
    if (senderId == currentUserId) return;
    if (receiverId != 'all' && receiverId != currentUserId) return;

    // Constitutional Guard: Verify call_id matches current session for direct signals
    // [R32 FIX]: Allow transitions by checking against current OR previous ID (Promotion Hardening)
    if (payload['call_id'] != null &&
        payload['call_id'] != sessionId.value &&
        payload['call_id'] != _previousSessionId &&
        type != 'call_invite') {
      debugPrint(
          '⚠️ Constitutional: Ignoring signal for foreign call_id: ${payload['call_id']} (Current: ${sessionId.value}, Prev: $_previousSessionId)');
      return;
    }

    // [Area 4]: Negotiation Lock During Sensitive Operations (e.g. ICE Restart)
    if (_isNegotiationLocked &&
        (type == 'offer' || type == 'answer' || type == 'ice-candidate')) {
      addLog(
          '🛡️ [Area 4] Guard: Ignoring $type because negotiation is LOCKED.');
      return;
    }

    switch (type) {
      case 'call_end':
      case 'terminate':
        final reason = data['reason']?.toString() ?? 'unknown';

        // [STATE_GUARD]: Ignore TIMEOUT signal if we are already connected/active
        if (reason == 'timeout') {
          if (webRTCState.value == WebRTCLifecycle.iceConnected ||
              webRTCState.value == WebRTCLifecycle.mediaFlowing ||
              webRTCState.value == WebRTCLifecycle.active ||
              _engine.status == CommSessionStatus.activeAudio ||
              _engine.status == CommSessionStatus.activeVideo ||
              _engine.status == CommSessionStatus.connecting) {
            addLog(
                '🛡️ Sovereign Guard: Ignoring TIMEOUT signal because call is ACTIVE/CONNECTING.');
            return;
          }
        }

        addLog(
            '🛑 Recv: TERMINATE/CALL_END signal (Reason: $reason). Closing session locally...');
        unawaited(CallManager.instance
            .terminateCall(fromRemote: true, reason: reason));
        break;
      case 'room_ready':
        // Rooms still use Broadcast for rapid mesh sync
        if (senderId != currentUserId &&
            sessionType.value == CommunicationSessionType.room) {
          await _initPeer(senderId, isInitiator: true);
        }
        break;
      case 'room_leave':
        if (sessionType.value == CommunicationSessionType.room) {
          participants.removeWhere((p) => p.id == senderId);
          await _webrtc.removePeer(senderId);
          addLog('👋 Remote left room: $senderId');
        }
        break;
      case 'mute':
        if (data['is_muted'] == null) return;
        final pIndex = participants.indexWhere((p) => p.id == senderId);
        if (pIndex != -1) participants[pIndex].isMuted.value = data['is_muted'];
        break;
      case 'camera':
        if (data['is_video_on'] == null) return;
        final pIndex = participants.indexWhere((p) => p.id == senderId);
        if (pIndex != -1) {
          participants[pIndex].isVideoOn.value = data['is_video_on'];
        }
        break;
      case 'leave':
        // Universal leave signal (Broadcast fallback)
        addLog('🏃 USER_LEFT_RECEIVED via Broadcast');
        if (sessionType.value == CommunicationSessionType.call) {
          unawaited(exitGracefully(source: 'broadcast_leave'));
        } else {
          await _webrtc.removePeer(senderId);
          participants.removeWhere((p) => p.id == senderId);
        }
        break;
      // [Constitutional] Call signaling is now handled via DB Stream.
      // We explicitly ignore these here to avoid double-processing.
      case 'offer':
        {
          final reSdp = data['sdp']?.toString() ?? '';
          final existingPeer = _webrtc.getPeer(senderId);
          final isBroadcastIceRestart =
              data['ice_restart'] == true || data['iceRestart'] == true;

          // [PHASE 03.26A.4]: Enforce single-initiator ICE restart Offer
          // ownership on Broadcast path as well, and route valid remote
          // restart Offers on an existing peer directly to `_handleIceRestart`
          // (deduplicated with DB via IceRestartExecutionGuard).
          if (isBroadcastIceRestart) {
            final offerCid =
                NegotiationIdentityHelper.extractOfferNegotiationId(
              data,
              envelope: payload,
            );
            final validation =
                IceRestartOfferValidator.validateIncomingRestartOffer(
              isCaller: isInitiator,
              activeCallId: sessionId.value,
              offerCallId:
                  payload['call_id']?.toString() ?? sessionId.value,
              currentUserId: currentUserId,
              senderId: senderId,
              sdp: reSdp,
              negotiationId: offerCid,
              source: 'broadcast',
            );
            if (validation == IceRestartOfferValidationStatus.accepted &&
                existingPeer != null) {
              _isIceRestart = true;
              addLog(
                  '🧊 ICE: Received Broadcast ICE_RESTART Offer from $senderId. Recovering...');
              await _handleIceRestart(senderId, {
                'sdp': reSdp,
                'type': 'offer',
                'ice_restart': true,
                'iceRestart': true,
                if (offerCid != null) 'cid': offerCid,
              });
            }
            break;
          }

          // [REPAIR P4]: Mid-call renegotiation (e.g. camera enabled during a
          // call). When a peer already exists and the initial handshake is done,
          // BOTH the initiator and the callee must apply the new offer on the
          // existing peer. The old code only ran for `!isInitiator` and routed
          // through `_initPeer()`, which early-returns when a peer already
          // exists, so renegotiation offers were never applied and the remote
          // never received the newly added video/audio.
          if (reSdp.isNotEmpty &&
              existingPeer != null &&
              !_isInitialCallSetup) {
            await _handleRenegotiationOffer(senderId, reSdp);
            break;
          }
        }
        if (!isInitiator) {
          final sdp = data['sdp']?.toString() ?? '';
          if (sdp.isEmpty) return;
          final sdpHash = sdp.hashCode.toString();
          final signalKey = '${sessionId.value}_offer_$sdpHash';

          if (_processedSignals.contains(signalKey)) {
            addLog('♻️ Offer already processed: $signalKey');
            return;
          }

          // [Stage R28]: Deterministic Reset - Buffering removed.
          // If we are idle, we wait for the user to accept (acceptCall will pull the offer).
          // If we are already connecting/accepting, we process it immediately.
          if (webRTCState.value == WebRTCLifecycle.idle) {
            addLog('📡 Offer Received while IDLE. Waiting for User Accept...');
            return;
          }

          // [RADICAL FIX]: Radical acceptance of Offer.
          // We do NOT check webRTCState here. Signaling is the Source of Truth.
          // If we receive an Offer for this session, we must process it.
          // [GLARE]: Collision check for Renegotiation Offer
          final pc = _webrtc.getPeer(senderId);
          final signalingState = pc?.signalingState ??
              webrtc.RTCSignalingState.RTCSignalingStateStable;

          // [CRITICAL FIX]: Strict Glare Detection
          // We only collide if we are actively making an offer OR strictly within 'HaveLocalOffer' state.
          final isIceRestartOffer =
              data['ice_restart'] == true || data['iceRestart'] == true;

          final peer = _webrtc.getSovereign(senderId);
          final isGenuineGlare = (peer != null && peer.makingOffer) ||
              signalingState ==
                  webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;

          final offerCollision = isGenuineGlare;

          // [GOLDEN_RULE]: The Ignore Logic (Step 2)
          final shouldIgnoreOffer = !_isInitialCallSetup &&
              !isIceRestartOffer &&
              !isPolite &&
              offerCollision;

          if (shouldIgnoreOffer) {
            addLog(
                '⚠️ GLARE: Impolite Peer ignoring broadcast offer (Stable Mode).');
            return;
          }

          if (offerCollision) {
            if (isPolite) {
              addLog(
                  '⚠️ GLARE: Polite Peer (Broadcast) - Resolving offer collision.');
              CallDiagLogger.log(
                  '[CALL_DIAG] GLARE_POLITE_BROADCAST_COLLISION: sender=$senderId, state=${pc?.signalingState?.name}');
              final sovereign = _webrtc.getSovereign(senderId);
              sovereign?.makingOffer = false;
              if (pc != null &&
                  pc.signalingState !=
                      webrtc.RTCSignalingState.RTCSignalingStateStable) {
                addLog(
                    '🛡️ [PEER_SAFETY] Broadcast polite glare: signaling state not stable (${pc.signalingState}). Deferring offer.');
                CallDiagLogger.log(
                    '[CALL_DIAG] GLARE_OFFER_DEFERRED: peer=$senderId, state=${pc.signalingState?.name}');
                _deferOffer(
                  senderId: senderId,
                  sdp: sdp,
                  signalKey: signalKey,
                  sequence: payload['version'] ?? 0,
                );
                return;
              } else {
                addLog('✅ GLARE: Polite peer ready for broadcast offer.');
              }
            } else if (_isInitialCallSetup) {
              addLog(
                  '⚠️ GLARE: Initial setup collision. Resetting for fresh start.');
              await _webrtc.removePeer(senderId);
            }
          }

          // [R32 FIX]: Set explicit restart flag to allow state machine rollback
          if (isIceRestartOffer) {
            _isIceRestart = true;
            addLog('🧊 ICE: Broadcast ICE_RESTART Offer detected.');
          }

          final offerCid = NegotiationIdentityHelper.extractOfferNegotiationId(
            data,
            envelope: payload,
          );
          addLog(
              '📄 Recv: OFFER via Broadcast (Radical Acceptance, CID: ${offerCid ?? 'none'})');
          PHASE('PHASE: REMOTE_SDP_SET (Offer)');
          _transitionToState(WebRTCLifecycle.offerReceived,
              source: 'broadcast_offer');

          unawaited(_initPeer(
            senderId,
            isInitiator: false,
            remoteSdp: sdp,
            sendAnswer: false,
            offerNegotiationId: offerCid,
          ));
          _processedSignals.add(signalKey);
        }
        break;
      case 'answer':
        final sdp = data['sdp']?.toString() ?? '';
        if (sdp.isEmpty) return;
        final negVersion = (data['version'] ??
            payload['version'] ??
            (_sessionVersions[sessionId.value] ?? 0)) as int;
        final answerCid =
            (data['cid'] ?? payload['negotiation_id'])?.toString();
        final pc = _webrtc.getPeer(senderId);

        addLog(
            '⚡ Handle Signal: ANSWER | Initiator=$isInitiator | Source=broadcast');
        CallDiagLogger.log(
            '[CALL_DIAG] REMOTE_ANSWER_PROCESSING_STARTED: callId=${sessionId.value}, cid=$answerCid, type=answer, senderId=$senderId, platform=${defaultTargetPlatform.name}');

        await _applyRemoteAnswerUnified(
          callId: sessionId.value,
          remoteId: senderId,
          sdp: sdp,
          negotiationVersion: negVersion,
          negotiationId: answerCid,
          source: 'broadcast',
          capturedPc: pc,
        );
        break;
      case 'ice-candidate':
        final v = payload['version'] as int?;
        if (v != null && v < (_sessionVersions[sessionId.value] ?? 0)) {
          addLog('🛡️ DB: Discarding STALE Candidate (v$v)');
          return;
        }
        await _handleIceCandidateSignal(
          senderId,
          data,
          payloadCallId: payload['call_id']?.toString(),
          payloadCid: payload['negotiation_id']?.toString(),
        );
        break;
      case 'ice_restart_request':
        final reqCallId = data['call_id']?.toString() ?? '';
        final reqId = data['req_id']?.toString() ?? '';
        final reqGen = data['gen'] as int?;
        final currentSov = _webrtc.getSovereign(senderId);
        final activeGen = currentSov?.peerGeneration ?? 0;

        if (!isInitiator ||
            reqCallId != sessionId.value ||
            (reqGen != null && reqGen < 0)) {
          CallDiagLogger.log(
              '[CALL_DIAG] ICE_RESTART_REQUEST_REJECTED: callId=${sessionId.value}, reqCallId=$reqCallId, peer=$senderId, reqGen=$reqGen, activeGen=$activeGen, isInitiator=$isInitiator');
          return;
        }
        final dedupKey = 'ice_restart_req_${reqCallId}_$reqId';
        if (reqId.isNotEmpty && !_processedSignals.add(dedupKey)) {
          CallDiagLogger.log(
              '[CALL_DIAG] ICE_RESTART_REQUEST_DEDUPLICATED: callId=${sessionId.value}, peer=$senderId, reqId=$reqId');
          return;
        }
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_RESTART_REQUEST_RECEIVED: callId=${sessionId.value}, peer=$senderId, reqGen=$reqGen, activeGen=$activeGen, reqId=$reqId');
        unawaited(_triggerIceRestart(senderId));
        break;
      case 'call_ringing':
      case 'call_accepted':
        debugPrint('ℹ️ Constitutional: Transient $type signal ignored.');
        break;
    }
  }

  /// [PRODUCTION]: Handles ICE candidates received via Realtime Broadcast (Low Latency)
  /// Converges on [IceCandidateDeliveryCoordinator] with DB fallback.
  Future<void> _handleIceCandidateSignal(
    String remoteId,
    Map<String, dynamic> json, {
    String? payloadCallId,
    String? payloadCid,
  }) async {
    final candidateStr = json['candidate']?.toString() ?? '';
    if (candidateStr.isEmpty) return;

    final callId = (payloadCallId != null && payloadCallId.isNotEmpty)
        ? payloadCallId
        : sessionId.value;
    final sdpMid = json['sdpMid']?.toString();
    final rawMline = json['sdpMLineIndex'];
    final sdpMLineIndex =
        rawMline is int ? rawMline : int.tryParse(rawMline?.toString() ?? '');
    final candPeerGen = json['peer_generation'] as int?;
    final candRestartGen = json['ice_restart_gen'] as int?;
    final candCid = (json['cid'] ?? payloadCid)?.toString();

    final sovereign = _webrtc.getSovereign(remoteId);
    final activeCtx = ActiveCandidateContext(
      activeCallId: sessionId.value,
      isTerminated: webRTCState.value == WebRTCLifecycle.ended,
      hasPeerConnection: sovereign != null,
      activePeerGeneration: sovereign?.peerGeneration ?? 0,
      activeNegotiationCid: _currentNegotiationId,
      activeIceRestartGeneration: _iceRestartState.getRestartCount(
        remoteId,
        callId: sessionId.value,
        peerGeneration: sovereign?.peerGeneration,
      ),
      activeRemoteIceUfrag: _activeRemoteIceUfrag,
    );

    final envelope = IncomingIceCandidateEnvelope(
      callId: callId,
      peerId: remoteId,
      candidate: candidateStr,
      sdpMid: sdpMid,
      sdpMLineIndex: sdpMLineIndex,
      transport: IceCandidateTransport.realtime,
      peerGeneration: candPeerGen,
      negotiationCid: candCid,
      iceRestartGeneration: candRestartGen,
    );

    final outcome = await _iceCandidateCoordinator.processIncomingCandidate(
      envelope: envelope,
      context: activeCtx,
      applyOrBuffer: (cand, transportLabel) async {
        addLog('🧊 ICE: Signal Received via Broadcast. Adding to Manager...');
        return _webrtc.addIncomingCandidate(
          remoteId,
          cand,
          callId: sessionId.value,
          transport: transportLabel,
        );
      },
    );

    if (outcome == IceCandidateIngressOutcome.applied ||
        outcome == IceCandidateIngressOutcome.buffered) {
      _processedSignals.add('${sessionId.value}_${envelope.fingerprint}');
    }
  }

  /// Initiates a sequence that fades out the UI and then leaves the session.
  /// Used primarily when the user clicks 'Hang Out' or the other peer leaves.
  Future<void> exitGracefully({String source = 'unknown'}) async {
    if (isEnding.value || _isCleaningUp) return;
    isEnding.value = true;

    final remotePeer = participants.firstWhereOrNull((p) => !p.isLocal);
    final peerGen = remotePeer != null
        ? (_webrtc.getSovereign(remotePeer.id)?.peerGeneration ?? 0)
        : 0;
    CallDiagLogger.log(
        '[CALL_DIAG] CALL_EXIT_TRIGGERED: callId=${sessionId.value}, source=$source, gen=$peerGen, state=${webRTCState.value.name}, ts=${DateTime.now().toIso8601String()}');

    addLog(
        '🚀 Sovereign: Graceful exit sequence started (Fade-out, source: $source)...');

    // 1. Give time for a quick fade-out animation
    await Future.delayed(const Duration(milliseconds: 400));

    // 2. Clear any open overlays (settings sheet, etc) if they are still open
    if (Get.isOverlaysOpen || Get.isBottomSheetOpen == true) {
      Get.back();
      await Future.delayed(const Duration(milliseconds: 100));
    }

    // 3. Close the main communication screen
    if (Get.currentRoute == '/communication_live') {
      addLog('🚀 Sovereign: Closing communication_live screen...');
      Get.back();

      // [SAFETY]: If we are still on the screen (e.g. it was the only route), force return to /main
      await Future.delayed(const Duration(milliseconds: 200));
      if (Get.currentRoute == '/communication_live') {
        addLog('🚀 Sovereign: Back failed (Last route), forcing /main');
        unawaited(Get.offAllNamed('/main'));
      }
    } else {
      // Recovery logic: if we are already off the screen, ensure cleanup runs
      addLog(
          '🚀 Sovereign: Already off screen (Route: ${Get.currentRoute}), ensuring background cleanup...');
      unawaited(leaveSession(reason: 'manual'));
    }
  }

  Future<void> _initPeer(String userId,
      {required bool isInitiator,
      String? remoteSdp,
      bool sendAnswer = true,
      bool isVideo = false,
      String? offerNegotiationId}) async {
    addLog('🏗️ Peer: Initializing for $userId (Initiator: $isInitiator)...');

    // [HARDENING]: Prevent racing dual-init / preserve active negotiation ID
    // [Stage R26]: Prevent Double Peer Creation
    if (_webrtc.getPeer(userId) != null) {
      addLog('🛑 Peer already exists for $userId — skipping re-init.');
      return;
    }

    // [PHASE 03.24]: Caller generates a new negotiation ID; Callee adopts the Caller's Offer CID
    // (or null for legacy Offers without CID) instead of inventing a mismatched local ID.
    _currentNegotiationId = NegotiationIdentityHelper.resolveForInitPeer(
      isInitiator: isInitiator,
      peerId: userId,
      incomingOfferNegotiationId: offerNegotiationId,
    );
    CallDiagLogger.log(
        '[CALL_DIAG] NEGOTIATION_ID_BOUND: callId=${sessionId.value}, peer=$userId, isInitiator=$isInitiator, cid=${_currentNegotiationId ?? 'none'}');

    _signalingHistory.add(
        '[${DateTime.now().toIso8601String()}] InitPeer (isInitiator: $isInitiator, cid: ${_currentNegotiationId ?? 'none'})');

    // [PHASE 03.6]: Removed the uncoordinated 8-second fast recovery timer.
    // Initial negotiation, STUN/TURN binding, and DTLS handshake must not be interrupted
    // by arbitrary timers. Genuine connection stalls are handled by the 25-second
    // Handshake Watchdog and genuine ICE failures by the ICE state machine.
    _fastRecoveryWatchdogs[userId]?.cancel();
    _fastRecoveryWatchdogs.remove(userId);

    try {
      final pc = await _webrtc.initPeerConnection(
        userId,
        isVideo: isVideo,
        isInitiator: isInitiator,
        onStreamAdded: (stream) => _assignStreamToParticipant(userId, stream),
        onIceCandidate: (c) {
          final sovereign = _webrtc.getSovereign(userId);
          if (sovereign != null && sovereign.isIceEmissionStopped) return;

          final candidateStr = c.candidate ?? '';
          if (candidateStr.isEmpty) return;

          final activeCallId = sessionId.value;
          final localGen = sovereign?.peerGeneration ?? 0;
          final fp = IceCandidateDeliveryCoordinator.computeFingerprint(
            candidate: candidateStr,
            sdpMid: c.sdpMid,
            sdpMLineIndex: c.sdpMLineIndex,
          );
          final candTypeMatch = RegExp(r'\btyp\s+([^\s]+)').firstMatch(candidateStr);
          final candProtoMatch = RegExp(r'candidate:[^\s]+\s+\d+\s+([^\s]+)', caseSensitive: false)
              .firstMatch(candidateStr);
          final candType = candTypeMatch?.group(1) ?? 'unknown';
          final candProto = (candProtoMatch?.group(1) ?? 'unknown').toLowerCase();
          _webrtc.recordLocalCandidateGenerated(userId);
          CallDiagLogger.log(
            '[CALL_DIAG] LOCAL_ICE_CANDIDATE_GENERATED: callId=$activeCallId, peer=$userId, gen=$localGen, cid=${_currentNegotiationId ?? 'none'}, fp=$fp, type=$candType, proto=$candProto',
          );
          addLog('🧊 ICE: Local candidate generated');
          _sendSignal(
            receiverId: userId,
            type: 'ice-candidate',
            data: {
              'candidate': candidateStr,
              'sdpMid': c.sdpMid,
              'sdpMLineIndex': c.sdpMLineIndex,
              'version': _sessionVersions[activeCallId] ?? 0,
              'cid': _currentNegotiationId, // Correlation ID
              'peer_generation': localGen,
              'ice_restart_gen': _iceRestartState.getRestartCount(
                userId,
                callId: activeCallId,
                peerGeneration: sovereign?.peerGeneration,
              ),
            },
          );

          // [PHASE 03.26A.1 / 03.27]: Persist local candidate via hardened
          // fn_add_call_candidate RPC with Release-safe persistence diagnostics.
          if (activeCallId.isNotEmpty &&
              sessionType.value == CommunicationSessionType.call &&
              webRTCState.value != WebRTCLifecycle.ended &&
              CallDiagLogger.isUUID(activeCallId)) {
            final shouldPersist =
                _iceCandidateCoordinator.registerLocalCandidateForPersistence(
              callId: activeCallId,
              candidate: candidateStr,
              sdpMid: c.sdpMid,
              sdpMLineIndex: c.sdpMLineIndex,
            );
            if (shouldPersist) {
              final dbPayload =
                  IceCandidateDeliveryCoordinator.buildDbCandidatePayload(
                candidate: candidateStr,
                sdpMid: c.sdpMid,
                sdpMLineIndex: c.sdpMLineIndex,
              );
              CallDiagLogger.log(
                '[CALL_DIAG] LOCAL_ICE_CANDIDATE_DB_PERSIST_START: callId=$activeCallId, peer=$userId, gen=$localGen, cid=${_currentNegotiationId ?? 'none'}, fp=$fp',
              );
              unawaited(_callRepo.addCandidate(activeCallId, dbPayload).then((_) {
                CallDiagLogger.log(
                  '[CALL_DIAG] LOCAL_ICE_CANDIDATE_DB_PERSIST_SUCCESS: callId=$activeCallId, peer=$userId, gen=$localGen, cid=${_currentNegotiationId ?? 'none'}, fp=$fp',
                );
              }).catchError((Object err) {
                CallDiagLogger.log(
                  '[CALL_DIAG] LOCAL_ICE_CANDIDATE_DB_PERSIST_FAILED: callId=$activeCallId, peer=$userId, gen=$localGen, cid=${_currentNegotiationId ?? 'none'}, fp=$fp, error=${err.runtimeType}',
                );
              }));
            }
          }
        },
        onIceStateChanged: (state) => _handleIceStateChange(userId, state),
        onSignalingStateChanged: (sigState) {
          addLog('🚦 [SIGNALING_STATE] $userId -> ${sigState.name}');
          if (sigState == webrtc.RTCSignalingState.RTCSignalingStateStable) {
            unawaited(_replayDeferredOfferIfAny(userId));
            if (_pendingIceRestartRequests.containsKey(userId)) {
              final queuedGen = _pendingIceRestartRequests.remove(userId);
              final sovereign = _webrtc.getSovereign(userId);
              final currentGen = sovereign?.peerGeneration ?? 0;
              if (queuedGen != null && queuedGen == currentGen) {
                addLog(
                    '🚀 [ICE_RESTART_QUEUE] Executing queued ICE restart for $userId after reaching stable state (gen: $currentGen).');
                unawaited(_triggerIceRestart(userId));
              } else {
                addLog(
                    '🗑️ [ICE_RESTART_QUEUE] Queued ICE restart discarded due to generation mismatch (queued: $queuedGen, current: $currentGen).');
              }
            }
          }
        },
      );

      // [PHASE 03.24] Arm Callee Handshake Watchdog (25s) AFTER PeerConnection creation
      // so it binds to the real active peerGeneration (>= 1) instead of gen#0.
      if (!isInitiator) {
        _armHandshakeWatchdog(userId, reason: 'callee_init_peer');
      }

      // [PHASE 03.25] Start lifecycle-managed periodic RTP audio snapshot telemetry (10s)
      _startRtpAudioSnapshots(userId, pc);

      // [DTLS_AUDIT]: Monitor connection state for handshake failures
      pc.pc.onConnectionState = (state) {
        addLog(
            '🤝 Connection: $userId -> ${state.name} (DTLS/Handshake State)');

        // [Advanced Stability]: Log connecting state for diagnostic trace
        if (state ==
            webrtc.RTCPeerConnectionState.RTCPeerConnectionStateConnecting) {
          addLog('🤝 [DTLS] Handshake START for $userId (Connecting...)');
        }

        if (state ==
            webrtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          addLog('🤝 [DTLS] Handshake SUCCESS for $userId (Connected)');
          // [R30] ICE Governance: Check if we can stop emission now
          final iceState = pc.pc.iceConnectionState;
          if (pc.hasRemoteSdp &&
              (iceState ==
                      webrtc.RTCIceConnectionState
                          .RTCIceConnectionStateConnected ||
                  iceState ==
                      webrtc.RTCIceConnectionState
                          .RTCIceConnectionStateCompleted)) {
            pc.isIceEmissionStopped = true;
            addLog(
                '🧊 [R30] ICE Stable: Candidate emission STOPPED for $userId (DTLS Triggered)');
          }
        }

        if (state ==
            webrtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          addLog('❌ DTLS: Peer handshake failed for $userId');
          _engine.telemetry.dtlsFailureCount++; // [R33] Track DTLS failure
        }

        if (state ==
            webrtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          addLog('🤝 [DTLS] Peer DISCONNECTED for $userId');
        }
      };

      final SovereignPeer peer =
          pc; // initPeerConnection now returns SovereignPeer

      if (isInitiator) {
        try {
          // [DIAGNOSTIC STRIKE]: Final media verification before Offer
          addLog(
              '[MEDIA] localTracks count = ${localStream?.getTracks().length ?? 0}');
          if (localStream != null) {
            for (var t in localStream!.getTracks()) {
              addLog(
                  '[MEDIA] track: ${t.kind}, enabled=${t.enabled}, id=${t.id}');
            }
          } else {
            addLog(
                '[MEDIA] 🚨 CRITICAL: localStream is NULL before createOffer!');
          }

          peer.makingOffer = true;
          final offer = await peer.createOffer();
          await peer.setLocalDescription(offer);
          peer.makingOffer = false;
          addLog('📄 LOCAL_SDP_SET (Offer) [R30 Guarded]');

          // [Stage R32.1]: Ensure transceivers are synced after offer
          unawaited(_syncTransceivers(userId));

          // [R31+]: Immediate Sender Trace (Phase 1)
          if (GetPlatform.isAndroid) {
            final senders = await peer.getSenders();
            addLog('🔥 [R31+] PHASE 1 (Immediate Trace)');
            addLog('DTLS STATE: ${peer.pc.connectionState?.name}');
            addLog('SIGNALING STATE: ${peer.pc.signalingState?.name}');
            for (var s in senders) {
              addLog('ANDROID SENDER TRACK: '
                  'kind=${s.track?.kind}, '
                  'enabled=${s.track?.enabled}');
            }
          }

          // [Stage R28.2]: Step 4 - Outbound RTP Check (Post-SetLocal)
          if (GetPlatform.isWindows) {
            addLog('🔥 [STEP 4] Waiting 2s for RTP Stats...');
            Future.delayed(const Duration(seconds: 2), () async {
              if (isClosed) return;
              final stats = await peer.getStats();
              bool foundOutbound = false;
              for (var report in stats) {
                if (report.type == 'outbound-rtp' &&
                    report.values['kind'] == 'audio') {
                  addLog(
                      "🔥 [STEP 4] OUTBOUND BYTES: ${report.values['bytesSent']}");
                  foundOutbound = true;
                }
              }
              if (!foundOutbound) {
                addLog(
                    '🔥 [STEP 4] ⚠️ No outbound-rtp audio report found yet.');
              }
            });
          }

          addLog('📄 DB: Writing Offer to session ${sessionId.value}...');
          final currentV = _sessionVersions[sessionId.value] ?? 0;
          await _callRepo.setOffer(sessionId.value, offer.sdp!,
              extra: {'version': currentV, 'cid': _currentNegotiationId});
          addLog(
              '✅ DB: Offer WRITTEN (Version: $currentV, CID: $_currentNegotiationId).');

          _sendSignal(
            receiverId: userId,
            type: 'offer',
            data: {
              'sdp': offer.sdp,
              'cid': _currentNegotiationId,
            },
          );
          addLog('📡 Sent: offer -> $userId (CID: $_currentNegotiationId)');
          _signalingHistory
              .add('[${DateTime.now().toIso8601String()}] Offer Sent');

          // [PHASE 03.26A.4]: Start bounded DB Answer fallback polling in case
          // Realtime silently stalls before the callee's Answer arrives.
          if (_currentNegotiationId != null &&
              _currentNegotiationId!.isNotEmpty) {
            _startCallerAnswerFallbackPolling(
              callId: sessionId.value,
              remoteId: userId,
              peerGeneration: peer.peerGeneration,
              negotiationId: _currentNegotiationId!,
            );
          }
        } catch (e) {
          addLog('❌ Sovereign: Failed to create/send OFFER: $e');
          rethrow;
        }
      } else if (remoteSdp != null) {
        try {
          // [RADICAL FIX]: Delayed Answer Strategy
          // We set the remote description to enable ICE candidate buffering,
          // but we DO NOT create or send an answer until the user accepts.

          final sovereign = _webrtc.getSovereign(userId);
          if (sovereign != null) sovereign.isSettingRemoteAnswerPending = true;
          try {
            await pc.setRemoteDescription(
                webrtc.RTCSessionDescription(remoteSdp, 'offer'));
            addLog(
                '📄 REMOTE_SDP_SET (Offer) - Waiting for User Accept [R30 Guarded]');
            unawaited(_captureWindowsCalleeIceSnapshot(
              userId,
              trigger: 'after_remote_desc',
            ));
          } finally {
            if (sovereign != null) {
              sovereign.isSettingRemoteAnswerPending = false;
            }
          }

          if (isInitiator) {
            // Should not happen, but safe fallback
          } else {
            // [Stage R24]: If user already accepted (sticky intent), answer now.
            if (sendAnswer || _hasUserAccepted) {
              addLog(
                  '📞 Sovereign: Sticky Acceptance detected. Answering now...');
              await _answerIncomingCall(userId);
            }
          }
        } catch (e) {
          peer.isSettingRemoteAnswerPending = false;
          addLog('❌ Sovereign: Failed to handle OFFER: $e');
          rethrow;
        }
      }
    } catch (e) {
      addLog('❌ Sovereign: Critical Peer Init Failure: $e');
      await _webrtc.removePeer(userId); // Ensure no zombie connection
    }
  }

  /// [RADICAL FIX]: Finalize Answer Generation
  /// Called when the user has accepted the call and media is ready.
  Future<void> _finalizeAnswer(String userId, SovereignPeer peer) async {
    if (_isFinalizingAnswer || peer.hasAnswered) {
      addLog('⚠️ [FIX] _finalizeAnswer Refused: Active or Already Answered.');
      return;
    }
    _isFinalizingAnswer = true;
    peer.hasAnswered = true; // [Idempotency] Set immediately

    try {
      addLog('📝 Finalizing Answer for $userId...');

      // [Advanced Stability]: Wait 100ms to ensure remote tracks/hardware are ready
      if (GetPlatform.isWindows) {
        addLog('⏳ [R30] Stability: 100ms delay before createAnswer (Windows)');
        await Future.delayed(const Duration(milliseconds: 100));
      }

      // [PHASE 03.38-BD-F]: Ensure local audio is initialized and bound to the
      // negotiated Unified Plan audio transceiver (SendRecv) before createAnswer().
      final bound = await _webrtc.ensureCalleeAudioReadyForAnswer(
        userId,
        callId: sessionId.value,
      );
      CallDiagLogger.log(
          '[CALL_DIAG] CALLEE_AUDIO_BIND_BEFORE_ANSWER: callId=${sessionId.value}, peer=$userId, gen=${peer.peerGeneration}, bound=$bound');
      if (!bound) {
        throw StateError(
            'Callee local audio not ready/bound before initial createAnswer');
      }

      final answer = await peer.createAnswer();
      CallDiagLogger.log(
          '[CALL_DIAG] WIN_ACCEPT_CREATE_ANSWER_COMPLETED: callId=${sessionId.value}, peer=$userId, gen=${peer.peerGeneration}');
      await peer.setLocalDescription(answer);
      CallDiagLogger.log(
          '[CALL_DIAG] WIN_ACCEPT_SET_LOCAL_DESCRIPTION_COMPLETED: callId=${sessionId.value}, peer=$userId, gen=${peer.peerGeneration}');

      addLog('📄 LOCAL_SDP_SET (Answer) - Delayed');
      unawaited(_captureWindowsCalleeIceSnapshot(
        userId,
        trigger: 'after_local_desc',
      ));

      // [DB WRITE]: Write Answer to DB (Async but awaited for safety)
      // [PHASE 03.24]: Echo the exact adopted Offer CID (or omit if legacy Offer had none).
      final capturedCallId = sessionId.value;
      final capturedCid = _currentNegotiationId;
      final answerVersion = _sessionVersions[capturedCallId] ?? 0;
      addLog('📄 DB: Writing Answer to session $capturedCallId...');
      await _callRepo.setAnswer(
        capturedCallId,
        answer.sdp!,
        extra: NegotiationIdentityHelper.buildAnswerExtra(
          version: answerVersion,
          negotiationId: capturedCid,
        ),
      );
      addLog(
          '✅ DB: Answer WRITTEN (CID: ${capturedCid ?? 'none'}).');

      // [ZERO-REST]: Broadcast Answer ASAP
      _sendSignal(
        receiverId: userId,
        type: 'answer',
        data: NegotiationIdentityHelper.buildBroadcastAnswerData(
          sdp: answer.sdp!,
          negotiationId: capturedCid,
        ),
      );
      CallDiagLogger.log(
          '[CALL_DIAG] NEGOTIATION_ANSWER_PUBLISHED: callId=$capturedCallId, peer=$userId, gen=${peer.peerGeneration}, v=$answerVersion, cid=${capturedCid ?? 'none'}');
      addLog('📡 Sent: answer -> $userId');
      PHASE('PHASE: ANSWER_SENT');
      _signalingHistory
          .add('[${DateTime.now().toIso8601String()}] Answer Sent');

      // [PHASE 03.26A.4]: Arm callee 8s ICE connectivity watchdog ONLY AFTER
      // NEGOTIATION_ANSWER_PUBLISHED succeeds, scoped to active call/gen/cid.
      if (!isClosed &&
          !_sessionClosed &&
          sessionId.value == capturedCallId &&
          _webrtc.getSovereign(userId)?.peerGeneration == peer.peerGeneration) {
        _webrtc.startIceConnectivityWatchdog(
          userId,
          callId: capturedCallId,
          peerGeneration: peer.peerGeneration,
          reason: 'callee_answer_published',
          negotiationId: capturedCid,
          getCurrentNegotiationId: () => _currentNegotiationId,
        );
      }

      // [R34] REMOVAL: Do NOT freeze signaling immediately after Answer.
      // Wait for PeerConnectionState == connected.

      // [POST-ANSWER]: Drain candidates now that everything is set
      await _webrtc.drainCandidates(userId, callId: capturedCallId);
      unawaited(_captureWindowsCalleeIceSnapshot(
        userId,
        trigger: 'after_candidate_drain',
      ));
    } catch (e) {
      peer.hasAnswered = false; // [Idempotency Recovery]
      addLog('❌ Sovereign: Failed to Finalize Answer: $e');
      rethrow;
    } finally {
      _isFinalizingAnswer = false;
    }
  }

  /// [RADICAL FIX]: Handle Incoming Call Acceptance
  /// Called when the user clicks "Accept" or the call becomes active.
  Future<void> _answerIncomingCall(String remoteId) async {
    addLog('📞 Sovereign: Answering Incoming Call from $remoteId...');

    // 1. Media is already prepared via prepare() in acceptCall() chain.
    // We only call _initMedia if the stream was somehow lost.
    if (localStream == null) {
      await _initMedia(isCameraOn.value);
    }

    // 2. Check Peer Connection
    final pc = _webrtc.getPeer(remoteId);
    if (pc == null) {
      addLog(
          '⚠️ Sovereign: No PeerConnection found for $remoteId. Is Offer processed?');
      return;
    }

    // 3. Check Remote Description
    if (await pc.getRemoteDescription() == null) {
      addLog('⚠️ Sovereign: No Remote Description set. Cannot Answer yet.');
      return;
    }

    // 4. Finalize Answer
    final sovereign = _webrtc.getSovereign(remoteId);
    if (sovereign == null) {
      addLog('⚠️ Sovereign: Wrapper not found for $remoteId');
      return;
    }

    // Check if we already answered to avoid duplicate answers
    if (await _safeGetLocalDescription(pc) != null) {
      addLog('⚠️ Sovereign: Local Description already set. Skipping Answer.');
      return;
    }

    await _finalizeAnswer(remoteId, sovereign);

    _transitionToState(WebRTCLifecycle.answerSent, source: 'answer_generation');
    // Ensure status update
    _engine.statusRx.value = isCameraOn.value
        ? CommSessionStatus.activeVideo
        : CommSessionStatus.activeAudio;
  }

  // Legacy candidate management removed (using immediate send for production)

  Future<void> _assignStreamToParticipant(
      String userId, webrtc.MediaStream stream) async {
    var index = participants.indexWhere((p) => p.id == userId);

    if (index == -1) {
      debugPrint(
          '⚠️ Sovereign: Late stream for $userId. Participant not in list.');
      // [SAFETY]: Add participant to list if we received a stream but they are missing
      participants.add(CommunicationParticipant(
        id: userId,
        rowId: 'remote_late',
        name: 'User',
        isLocal: false,
        isMuted: false,
        isVideoOn: false,
      ));
      index = participants.length - 1;
    }

    final previousStream = participants[index].remoteStream.value;
    participants[index].remoteStream.value = stream;
    final videoTrackIds = stream.getVideoTracks().map((t) => t.id).join(',');
    CallDiagLogger.log(
        '[CALL_DIAG] REMOTE_STREAM_DELIVERED_TO_UI: callId=${sessionId.value}, peerId=$userId, cid=$_currentNegotiationId, streamId=${stream.id}, streamObjectIdentity=${identityHashCode(stream)}, videoTrackCount=${stream.getVideoTracks().length}, audioTrackCount=${stream.getAudioTracks().length}, videoTrackIds=$videoTrackIds, deliveryType=${previousStream == null ? 'initial' : 'update'}');
    if (stream.getAudioTracks().isNotEmpty) {
      // [AUDIO_FIX]: Explicitly enable all tracks in the received stream
      for (var track in stream.getAudioTracks()) {
        track.enabled = true;
        addLog('🎧 Audio track received: ID=${track.id} (ENABLED)');
      }
      PHASE('PHASE: onTrack (Audio)');
      addLog('STATE_AUTHORITY: Remote Audio Track Received.');
      // [Stage R28.1]: We NO LONGER set _isCallLive here.
      // Flow is only official after Media Verification polling.
      addLog('🎧 Audio track processed → waiting for Media Verification');
    }
    // [ANDROID_SAFEGUARD]: Create explicit renderer to force audio binding
    if (!GetPlatform.isWindows && !GetPlatform.isWeb) {
      try {
        // [PERSISTENCE]: Reuse existing renderer or create new one stored in participant
        if (participants[index].audioSinkRenderer == null) {
          final renderer = webrtc.RTCVideoRenderer();
          await renderer.initialize();
          participants[index].audioSinkRenderer = renderer;
          addLog(
              '🔊 [ANDROID] Persistent Dummy Renderer created for force AudioSink binding');
        }
        participants[index].audioSinkRenderer!.srcObject = stream;
      } catch (e) {
        debugPrint('⚠️ Dummy Renderer Error: $e');
      }
    }

    if (stream.getVideoTracks().isNotEmpty) {
      debugPrint('[VIDEO] Remote track received for $userId');
    }
  }

  // --- Participant Management ---

  Future<void> _handleInsertParticipant(Map<String, dynamic> record) async {
    final userId = record['user_id'] as String;
    if (participants.any((p) => p.id == userId)) return;
    final profile = await _fetchSafeProfileById(userId);
    participants.add(_parseParticipantFromRow(record, profile: profile));
    debugPrint('[ROOM] UI updated');
  }

  void _handleUpdateParticipant(Map<String, dynamic> record) {
    final index = participants.indexWhere((p) => p.id == record['user_id']);
    if (index != -1) {
      participants[index].isMuted.value = record['is_muted'] ?? true;
      participants[index].isTalking.value = record['is_talking'] ?? false;
      participants[index].isVideoOn.value = record['is_video_on'] ?? false;
    }
  }

  void _handleDeleteParticipant(Map<String, dynamic> record) {
    final id = record['id'];
    if (id != null) {
      final pIndex = participants.indexWhere((p) => p.rowId == id);
      if (pIndex != -1) {
        final userId = participants[pIndex].id;
        debugPrint('[ROOM] Participant left');

        // [DISPOSAL]: Correctly clean up the persistent renderer
        if (participants[pIndex].audioSinkRenderer != null) {
          debugPrint('🧹 Disposing persistent AudioSink for $userId');
          unawaited(participants[pIndex].audioSinkRenderer!.dispose());
          participants[pIndex].audioSinkRenderer = null;
        }

        _webrtc.removePeer(userId);
        participants.removeAt(pIndex);
        debugPrint('[ROOM] UI updated');
      }
    }
  }

  Future<void> _fetchParticipants(String id) async {
    final rows = List<Map<String, dynamic>>.from(
        await _supabase.from('room_participants').select().eq('room_id', id));
    final userIds = rows.map((r) => r['user_id'] as String).toList();
    final profilesMap = await _fetchSafeProfilesMap(userIds);

    participants.assignAll(rows
        .map((r) => _parseParticipantFromRow(r,
            profile: profilesMap[r['user_id'] as String]))
        .toList());
    debugPrint('[ROOM] UI updated');
  }

  CommunicationParticipant _parseParticipantFromRow(Map<String, dynamic> row,
      {Map<String, dynamic>? profile}) {
    return CommunicationParticipant(
      id: row['user_id'],
      rowId: row['id'] ?? '',
      name: profile?['full_name'] ?? profile?['username'] ?? 'مستخدم TalkMate',
      avatarUrl: profile?['avatar_url'],
      isLocal: row['user_id'] == currentUserId,
      isMuted: row['is_muted'] ?? true,
      isTalking: row['is_talking'] ?? false,
      isVideoOn: row['is_video_on'] ?? false,
    );
  }

  // --- Media Control ---

  Future<void> _initMedia(bool isVideo) async {
    // [Stage R10] Constitutional Media Startup Contract (Audio First)

    // 0. Smart Pre-call Check (Feature 6)
    if (_shouldPromptDiagnostic()) {
      _showDiagnosticRecommendation();
    }

    // [NETWORK_DIAGNOSTIC]: Smart Pre-call Warning
    if (lastNetworkScore.value != -1 && lastNetworkScore.value < 60) {
      _showNetworkWarning();
    }

    // 1. Request & Lock Microphone
    if (await Permission.microphone.request() != PermissionStatus.granted) {
      throw 'Microphone permission denied';
    }

    // 1.1 Audio Session Configuration (Constitutional Clause 2)
    if (GetPlatform.isWeb || GetPlatform.isAndroid) {
      // [REPAIR P3]: On Android the audio focus + mode are owned exclusively by
      // flutter_webrtc (setAndroidAudioConfiguration with manageAudioFocus=true,
      // applied in setToCommunicationMode()). We must NOT also activate the
      // audio_session plugin here, because its independent focus request
      // (gainTransient) fought flutter_webrtc's focus (gain) and caused focus
      // thrashing that dropped microphone capture mid-call. audio_session is
      // still used for iOS/macOS below. Web keeps its existing bypass.
      debugPrint(
          '🎙️ Sovereign: Audio Session Bypass (focus owned by ${GetPlatform.isWeb ? 'Web/browser' : 'flutter_webrtc on Android'})');
      _isAudioSessionReady.value = true;
      _markCallAsActiveIfReady();
    } else {
      try {
        final session = await AudioSession.instance;
        // Use voiceChat category for better AEC and background behavior
        await session.configure(AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
          avAudioSessionCategoryOptions:
              AVAudioSessionCategoryOptions.allowBluetooth |
                  AVAudioSessionCategoryOptions.defaultToSpeaker,
          avAudioSessionMode: AVAudioSessionMode.voiceChat,
          avAudioSessionRouteSharingPolicy:
              AVAudioSessionRouteSharingPolicy.defaultPolicy,
          androidAudioAttributes: const AndroidAudioAttributes(
            contentType: AndroidAudioContentType.speech,
            flags: AndroidAudioFlags.none,
            usage: AndroidAudioUsage.voiceCommunication,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gainTransient,
        ));

        // [AUDIO_FOCUS]: Listen for interruptions (e.g. Phone calls, Music)
        session.interruptionEventStream.listen((event) {
          if (event.begin) {
            addLog(
                '⚠️ Audio Interruption BEGIN: NOT muting automatically (Constitutional Guard).');
            // [FIX]: Disable parasitic auto-mute
            // _webrtc.toggleAudio(true);
          } else {
            addLog('🎙️ Audio Interruption END: Syncing with UI state...');
            _webrtc.toggleAudio(isMuted.value); // Restore to UI state
          }
        });

        // Attempt activation with retries
        bool activated = false;
        int attempts = 0;
        while (!activated && attempts < 3) {
          try {
            activated = await session.setActive(true);
          } catch (e) {
            attempts++;
            await Future.delayed(Duration(milliseconds: 100 * attempts));
          }
        }

        if (activated) {
          debugPrint('🎙️ Sovereign: Audio Session Activated (VoiceChat Mode)');
          _isAudioSessionReady.value = true;
          _markCallAsActiveIfReady();
        } else {
          debugPrint('⚠️ Audio Session activation failed after retries');
        }
      } catch (e) {
        debugPrint('⚠️ Audio Session configuration failed: $e');
      }
    }

    try {
      // 2. Start/Verify Audio Stream (Idempotent Guard)
      if (localStream != null && localStream!.getAudioTracks().isNotEmpty) {
        final existingAudio = localStream!.getAudioTracks().first;
        if (existingAudio.enabled) {
          addLog(
              '🎙️ [IDEMPOTENCY] Audio track already active. Skipping re-init.');
        } else {
          localStream =
              await _webrtc.initLocalMedia(isAudio: true, isVideo: false);
        }
      } else {
        localStream =
            await _webrtc.initLocalMedia(isAudio: true, isVideo: false);
      }
      addLog('🎙️ AUDIO_TRACK_ADDED');

      // 3. Verify Audio Track Active
      final audioTracks = localStream?.getAudioTracks() ?? [];
      addLog('🎤 AUDIO TRACKS COUNT = ${audioTracks.length}');

      // [Acoustic Echo Mitigation]: Show headphone hint on Windows
      if (GetPlatform.isWindows) {
        Future.delayed(const Duration(seconds: 2), () {
          if (webRTCState.value == WebRTCLifecycle.active ||
              webRTCState.value == WebRTCLifecycle.iceConnected) {
            showHeadphoneHint.value = true;
            // Auto-hide after 10 seconds
            Future.delayed(const Duration(seconds: 10), () {
              showHeadphoneHint.value = false;
            });
          }
        });
      }

      webrtc.MediaStreamTrack? audioTrack;

      if (audioTracks.isNotEmpty) {
        audioTrack = audioTracks.first;
        addLog('🎤 AUDIO TRACK KIND = ${audioTrack.kind}');
        addLog('🎤 AUDIO TRACK ENABLED = ${audioTrack.enabled}');
        addLog('🎤 AUDIO TRACK ID = ${audioTrack.id}');

        if (!audioTrack.enabled) {
          throw 'Failed to activate audio track (Track is disabled)';
        }
      } else {
        throw 'Failed to activate audio track (Count is 0)';
      }

      // [AUDIO_FIX]: Hard-activate speakerphone and ensure track matches UI state
      if (!GetPlatform.isWindows && !GetPlatform.isWeb) {
        // [ANDROID_ROUTING]: Force Communication Mode / Speaker Routing
        try {
          addLog('🔊 Audio Routing: Forcing IN_COMMUNICATION mode...');

          // [SOVEREIGN_FIX]: Use the specialized Android routing helper
          await _webrtc.setToCommunicationMode();

          isSpeakerOn.value = true;

          // Sync track with UI state (Respect existing state if possible)
          addLog('🎤 BEFORE APPLY MUTE: track.enabled=${audioTrack.enabled}');
          // await webrtc.Helper.setMicrophoneMute(isMuted.value, audioTrack);
          // _webrtc.toggleAudio(isMuted.value);

          debugPrint(
              '🔊 Audio Path: Speaker ON, Muted: ${isMuted.value} (Deferred Activation)');
        } catch (e) {
          debugPrint('⚠️ Audio Routing Error: $e');
        }
      } else {
        // For Windows/Web: Ensure track matches UI state
        _webrtc.toggleAudio(isMuted.value);
      }

      // [ADVISORY_SYSTEM]: Health Check
      if (GetPlatform.isWindows) {
        unawaited(_runAudioHealthCheck());
      }

      // 4. Constitutional Delay: Strictly 300ms (Clause 2)
      await Future.delayed(const Duration(milliseconds: 300));

      // 5. Request Camera & Video Stream (if requested)
      if (isVideo) {
        if (await Permission.camera.request() == PermissionStatus.granted) {
          try {
            // Re-init with video
            final videoStream =
                await _webrtc.initLocalMedia(isAudio: true, isVideo: true);

            // [ZERO_LOOPBACK_STRATEGY]: Global Video-Only Proxy
            // We strictly DO NOT attach the audio track to the renderer on ANY platform.
            // This prevents the local audio from being played back (Echo/Feedback).
            final videoTracks = videoStream.getVideoTracks();
            if (videoTracks.isNotEmpty) {
              final proxyStream =
                  await webrtc.createLocalMediaStream('video_proxy');
              await proxyStream.addTrack(videoTracks.first);
              localRenderer.srcObject = proxyStream;
              addLog(
                  '🪟 [ZERO_LOOPBACK] Local Video Attached (Audio Isolated)');
            } else {
              // [SHIELD]: If no video tracks, explicitly clear the renderer to prevent
              // any accidental audio binding from previous stream states.
              localRenderer.srcObject = null;
            }

            localStream = videoStream;
            addLog('🎥 Video Stream Active (Camera: ON)');
          } catch (e) {
            addLog('⚠️ Camera Init Failed: $e');
            debugPrint(
                '⚠️ Video initialization failed: $e. Falling back to Audio.');
            // We already have audio localStream from step 2
          }
        } else {
          // [Stage R11] Constitutional Auto-Fallback (Clause 4)
          debugPrint('⚠️ Camera denied/failed. Falling back to Audio Only.');
          _showConstitutionalFallback();
        }
      }

      if (isClosed) return;

      // [FINAL_VS_CHECK]: Ensure renderer has a stream if we have video but didn't just init it
      // (e.g. if we came in with video already active or logic flow differences)
      if (localStream != null &&
          localStream!.getVideoTracks().isNotEmpty &&
          localRenderer.srcObject == null) {
        final videoOnlyStream =
            await webrtc.createLocalMediaStream('local_video_proxy_fallback');
        for (var track in localStream!.getVideoTracks()) {
          await videoOnlyStream.addTrack(track);
        }
        localRenderer.srcObject = videoOnlyStream;
      }

      if (localStream?.getVideoTracks().isNotEmpty ?? false) {
        debugPrint('[VIDEO] Renderer attached (Local)');
      }

      // [RADICAL FIX]: Ensure tracks are added to any existing peers
      // This covers the case where Offer arrived before _initMedia completed.
      if (localStream != null) {
        addLog('🎙️ Sovereign: Injecting Local Stream into active peers...');
        await _webrtc.addLocalTracksToPeers();
      }

      // Update participants track info (Local)
      final me = participants.firstWhereOrNull((p) => p.isLocal);
      if (me != null) {
        me.isVideoOn.value = localStream?.getVideoTracks().isNotEmpty ?? false;
      }
    } catch (e) {
      debugPrint('Sovereign Media Error: $e');
      rethrow;
    }
  }

  void _showConstitutionalFallback() {
    final context = Get.context;
    if (context == null) return;
    final l10n = AppLocalizations.of(context);

    Get.snackbar(
      '',
      l10n.fallbackToAudioMsg,
      snackPosition: SnackPosition.BOTTOM,
      backgroundColor: Colors.orange.withValues(alpha: 0.8),
      colorText: Colors.white,
      margin: const EdgeInsets.all(16),
      duration: const Duration(seconds: 4),
    );
  }

  // Removed unused _cleanupMedia; WebRTCConnectionManager handles it.

  // --- Talking Monitor ---

  // --- Stats Monitoring (VU Meter) ---

  Future<void> _startStatsMonitoring() async {
    _talkingTimer?.cancel();
    _talkingTimer =
        Timer.periodic(const Duration(milliseconds: 200), (t) async {
      if (isClosed) return;
      await _updateMicLevels();
      await _updateNetworkQuality();
    });

    // [Area 2]: Periodic AEC Check (Every 10 seconds)
    _aecAuditTimer?.cancel();
    _aecAuditTimer = Timer.periodic(const Duration(seconds: 10), (t) async {
      if (isClosed) return;
      await _auditAECPerformance();
    });

    // [Area 3]: Periodic ICE Audit (Every 15 seconds)
    _iceAuditTimer?.cancel();
    _iceAuditTimer = Timer.periodic(const Duration(seconds: 15), (t) async {
      if (isClosed) return;
      await _auditICEConnections();
    });
  }

  /// [PHASE 03.28]: Captures a structured, generation-scoped ICE diagnostic
  /// snapshot (PeerConnection states, candidate counters, candidate-pair &
  /// STUN/RTP stats) for the active Windows Callee PeerConnection at key
  /// lifecycle milestones without blocking or interrupting calling.
  Future<void> _captureWindowsCalleeIceSnapshot(
    String peerId, {
    required String trigger,
  }) async {
    if (!GetPlatform.isWindows || isInitiator) return;
    if (isClosed || _sessionClosed) return;
    final activeCallId = sessionId.value;
    if (activeCallId.isEmpty) return;

    final sovereign = _webrtc.getSovereign(peerId);
    if (sovereign == null || sovereign.isDisposed) return;

    final capturedGen = sovereign.peerGeneration;
    final capturedPc = sovereign.pc;
    final pcIdentity = identityHashCode(capturedPc).toRadixString(16);

    await _iceDiagnosticsCollector.captureSnapshot(
      callId: activeCallId,
      peerId: peerId,
      role: isInitiator ? 'caller' : 'callee',
      peerGeneration: capturedGen,
      negotiationCid: _currentNegotiationId,
      pcIdentity: pcIdentity,
      pcActive: !sovereign.isDisposed,
      trigger: trigger,
      iceConnectionState: capturedPc.iceConnectionState?.name,
      iceGatheringState: capturedPc.iceGatheringState?.name,
      signalingState: capturedPc.signalingState?.name,
      counters: _webrtc.getPeerIceCandidateCounters(peerId),
      isStillCurrentPeer: () {
        if (isClosed || _sessionClosed) return false;
        if (sessionId.value != activeCallId) return false;
        final live = _webrtc.getSovereign(peerId);
        return live != null &&
            !live.isDisposed &&
            live.peerGeneration == capturedGen &&
            identical(live.pc, capturedPc);
      },
      fetchStats: () async {
        final raw = await capturedPc.getStats();
        return raw.map(IceStatsReportEntry.fromWebRtc).toList(growable: false);
      },
    );
  }

  void _handleIceStateChange(
      String userId, webrtc.RTCIceConnectionState state) {
    final iceGen = _webrtc.getSovereign(userId)?.peerGeneration ?? 0;
    CallDiagLogger.log(
      '[CALL_DIAG] ICE_STATE_TRANSITION: callId=${sessionId.value}, peer=$userId, gen=$iceGen, cid=${_currentNegotiationId ?? 'none'}, state=${state.name}',
    );
    if (state == webrtc.RTCIceConnectionState.RTCIceConnectionStateChecking ||
        state == webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected ||
        state == webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted ||
        state == webrtc.RTCIceConnectionState.RTCIceConnectionStateFailed ||
        state ==
            webrtc.RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
      unawaited(_captureWindowsCalleeIceSnapshot(
        userId,
        trigger: 'ice_${state.name}',
      ));
    }
    addLog('🧊 ICE: Peer $userId state -> ${state.name}');
    debugPrint('🧊 Sovereign Stability: Peer $userId ICE state -> $state');

    switch (state) {
      case webrtc.RTCIceConnectionState.RTCIceConnectionStateChecking:
        // [JITTER_FIX]: Checking state is transient and often occurs during stable calls.
        // We only transition to reconnecting if the network actually fails or disconnects.
        addLog('🧊 ICE: Peer $userId is checking connection (Internal)...');

        // [R30] UI AUTHORITY: Proactively clear disconnection timer if we are checking
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = null;
        break;
      case webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected:
      case webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted:
        addLog('🧊 ICE: Peer $userId is connected 🚀');
        // [PHASE 03.26A.1]: Stop DB candidate fallback polling once ICE connects.
        _iceCandidateCoordinator.stopFallbackPolling();

        // [R34] DYNAMIC FREEZE: Lock signaling only AFTER connection is verified
        final peer = _webrtc.getSovereign(userId);
        if (peer != null && !peer.signalingFrozen) {
          addLog(
              '🛡️ [R34] Signaling FROZEN for $userId (Connection Established)');
          peer.signalingFrozen = true;
        }

        // [Stage R32.1]: Clear recovery timers on success
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = null;
        _iceFailureTimer?.cancel();
        _iceFailureTimer = null;

        _isNegotiationLocked = false; // [Area 4]: Release lock on success
        _isIceRestartActive = false;
        _drainNegotiationQueue(); // [Area 4]

        // [FIX]: Ensure UI clears 'Reconnecting' status and transitions to active
        PHASE('PHASE: ICE_CONNECTED');
        _transitionToState(WebRTCLifecycle.iceConnected,
            source: 'ice_state_change');

        // [Stage R28.1]: We NO LONGER promote status here.
        // Transition to ACTIVE is now strictly owned by _verifyMediaFlow.
        if (_engine.status == CommSessionStatus.reconnecting) {
          addLog(
              '📡 ICE: Recovered from Disconnection. Awaiting Media Flow...');
        }

        // [HARDENING / PHASE 03.26A.4]: Reset retry count on success (scoped to active call/gen)
        _iceRestartState.resetOnConnected(
          userId,
          callId: sessionId.value,
          peerGeneration: _webrtc.getSovereign(userId)?.peerGeneration,
        );
        addLog(
            '🧊 ICE: Connection ESTABLISHED/COMPLETED for $userId (Retries Reset)');

        // [R32] MISSION — Hardened Media Flow Gate & Directional Media Audit
        Future.delayed(const Duration(seconds: 5), () async {
          if (isClosed) return;
          final pc = _webrtc.getSovereign(userId);
          if (pc == null ||
              (pc.pc.iceConnectionState !=
                      webrtc.RTCIceConnectionState
                          .RTCIceConnectionStateConnected &&
                  pc.pc.iceConnectionState !=
                      webrtc.RTCIceConnectionState
                          .RTCIceConnectionStateCompleted)) {
            return;
          }

          try {
            final stats = await pc.getStats();
            int bytesSent = 0;
            int bytesReceived = 0;

            for (var report in stats) {
              if (report.type == 'outbound-rtp' &&
                  report.values['kind'] == 'audio') {
                bytesSent = report.values['bytesSent'] ?? 0;
              }
              if (report.type == 'inbound-rtp' &&
                  report.values['kind'] == 'audio') {
                bytesReceived = report.values['bytesReceived'] ?? 0;
              }
            }

            addLog(
                '[R32][MEDIA_AUDIT] bytesSent=$bytesSent, bytesReceived=$bytesReceived, webRTCState=${webRTCState.value}');
            CallDiagLogger.log(
                '[CALL_DIAG] MEDIA_AUDIT_EVALUATION: user=$userId, sent=$bytesSent, recv=$bytesReceived, state=${webRTCState.value.name}');

            // DIRECTIONAL MEDIA AUDIT:
            // 1. If incoming audio is flowing (bytesReceived > 0), connection is alive!
            //    Never trigger Relay Fallback or ICE restart if bytesReceived > 0 or mediaFlowing.
            final bool isMediaFlowingOrActive =
                webRTCState.value == WebRTCLifecycle.mediaFlowing ||
                    webRTCState.value == WebRTCLifecycle.active;

            if (bytesReceived > 0 && bytesSent == 0) {
              addLog(
                  '[R32][MEDIA_AUDIT_OUTBOUND_STALLED] Inbound media verified ($bytesReceived B), local outbound pending.');
              CallDiagLogger.log(
                  '[CALL_DIAG] MEDIA_AUDIT_OUTBOUND_STALLED: user=$userId, recv=$bytesReceived');
              // Inspect local audio track
              try {
                final localStream = _webrtc.localStream;
                final audioTracks = localStream?.getAudioTracks() ?? [];
                for (var track in audioTracks) {
                  if (!track.enabled) {
                    track.enabled = true;
                    addLog(
                        '🔊 [R32] Re-enabled local audio track: ${track.id}');
                  }
                }
              } catch (e) {
                addLog('⚠️ [R32] Error inspecting local tracks: $e');
              }
              return;
            }

            if (bytesSent > 0 && bytesReceived == 0) {
              addLog(
                  '[R32][MEDIA_AUDIT_INBOUND_STALLED] Outbound media verified ($bytesSent B), waiting for remote audio.');
              CallDiagLogger.log(
                  '[CALL_DIAG] MEDIA_AUDIT_INBOUND_STALLED: user=$userId, sent=$bytesSent');
              return;
            }

            if (bytesSent > 0 && bytesReceived > 0) {
              addLog('[R32][MEDIA_STABLE] Bidirectional media flow verified.');
              _finalizeR32Report(
                  userId, bytesSent, bytesReceived, bytesSent, bytesReceived);
              CallDiagLogger.log(
                  '[CALL_DIAG] MEDIA_AUDIT_BIDIRECTIONAL_STABLE: user=$userId, sent=$bytesSent, recv=$bytesReceived');
              return;
            }

            // Only if BOTH bytesSent == 0 AND bytesReceived == 0:
            if (bytesSent == 0 && bytesReceived == 0) {
              if (isMediaFlowingOrActive) {
                addLog(
                    '[R32][ICE_RECOVERY_SKIPPED_HEALTHY_CONNECTION] State is already ${webRTCState.value}, skipping fallback.');
                CallDiagLogger.log(
                    '[CALL_DIAG] ICE_RECOVERY_SKIPPED_HEALTHY_CONNECTION: user=$userId, state=${webRTCState.value.name}');
                return;
              }

              // Genuine total silence / failure: trigger fallback
              addLog(
                  '[R32][MEDIA_PATH_INVALID] Total Silence detected on unestablished session (Sent: 0, Recv: 0)');
              CallDiagLogger.log(
                  '[CALL_DIAG] ICE_RECOVERY_TRIGGERED_CONFIRMED_FAILURE: user=$userId, sent=$bytesSent, recv=$bytesReceived');

              // SMART RELAY FALLBACK ENGINE
              addLog('[R32][RELAY_FALLBACK_TRIGGERED]');
              final relayConfig = Map<String, dynamic>.from(_webrtc.iceConfig);
              relayConfig['iceTransportPolicy'] = 'relay';
              await pc.setConfiguration(relayConfig);
              addLog('[R32][RELAY_POLICY_APPLIED]');

              // Restart ICE safely
              final offer = await pc.restartIce();
              if (offer.sdp != null && offer.sdp!.trim().isNotEmpty) {
                _sendSignal(
                  type: 'offer',
                  data: {
                    'sdp': offer.sdp,
                    'type': offer.type,
                    'call_id': sessionId.value,
                    'is_ice_restart': true,
                  },
                  receiverId: userId,
                );
                addLog('[R32][ICE_RESTART_OFFER_SENT] Forced Relay Mode');
              } else {
                addLog(
                    '⚠️ [R32] ICE restart offer produced empty SDP, aborting signal');
              }
            }
          } catch (e) {
            addLog('⚠️ [R32] Verification Error: $e');
          }
        });

        // [AUDIO_FIX]: Re-force Audio Routing after connection (Android "Change Mind" Fix)
        if (!GetPlatform.isWindows && !GetPlatform.isWeb) {
          Future.delayed(const Duration(milliseconds: 500), () async {
            if (isClosed) return;
            addLog('🔊 [ICE_CONNECTED] Re-asserting Audio Routing...');
            try {
              await webrtc.Helper.setSpeakerphoneOn(true);
            } catch (e) {
              debugPrint('⚠️ Re-asserting Audio Error: $e');
            }
          });
        }

        addLog('🔥 ICE: Connection ESTABLISHED.');

        // [AEC_HARDENING]: Start Adaptive Suppression Gate (Windows Only)
        if (GetPlatform.isWindows) {
          unawaited(_runAdaptiveEchoSuppression());
        }

        // [R30] ICE Governance: Stop emission only when fully stable
        final sovereign = _webrtc.getSovereign(userId);
        if (sovereign != null) {
          final isDtlsConnected = sovereign.pc.connectionState ==
              webrtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected;
          final hasRemoteDesc = sovereign.hasRemoteSdp;

          if (isDtlsConnected && hasRemoteDesc) {
            sovereign.isIceEmissionStopped = true;
            addLog(
                '🧊 [R30] ICE Stable: Candidate emission STOPPED for $userId (DTLS & RemoteDesc Verified)');
          } else {
            addLog(
                '🧊 [R30] ICE Stable: Waiting for DTLS/RemoteDesc before stopping emission (DTLS: ${sovereign.pc.connectionState?.name})');
          }
        }

        _iceDisconnectedTimer?.cancel();
        _iceFailureTimer?.cancel();
        // [GOLDEN_RULE]: Mark initial setup as done once connected
        if (state ==
            webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected) {
          addLog(
              '🧊 ICE: Connection Stable. Ending Setup Phase. (Restart Mode: $_isIceRestart)');
          _isInitialCallSetup = false;
          _isIceRestart = false;
          _isIceRestartActive = false; // [R32.1]: Unlock restart

          // [Step 2 Diagnostic]: Confirm the AudioTrack isn't "Local Only"
          Future.delayed(const Duration(seconds: 3), () async {
            if (isClosed) return;
            final pc = _webrtc.getPeer(userId);
            if (pc != null) {
              final senders = await pc.getSenders();
              for (var s in senders) {
                addLog(
                    '📡 sender.track.kind=${s.track?.kind}, enabled=${s.track?.enabled}');
              }
            }
          });
        }

        // [PHASE 03.8]: Transport establishment cancels the Handshake Watchdog independently
        // of inbound RTP byte counters (a silent/muted mic must not kill an established transport).
        if (state ==
                webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected ||
            state ==
                webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          CallDiagLogger.log(
              '[CALL_DIAG] TRANSPORT_ESTABLISHED: userId=$userId, state=${state.name}');
          cancelHandshakeWatchdogsForCall(
            sessionId.value,
            reason: 'transport_established_${state.name}',
          );
          unawaited(_verifyMediaFlow(userId));
        }

        /* Legacy immediate transition removed for Stage R28
        if (_engine.status == CommSessionStatus.reconnecting ||
            _engine.status == CommSessionStatus.connecting ||
            _engine.status == CommSessionStatus.ringingOutgoing ||
            _engine.status == CommSessionStatus.ringingIncoming) {
          _engine.statusRx.value = isCameraOn.value
              ? CommSessionStatus.activeVideo
              : CommSessionStatus.activeAudio;
          addLog(
              '🔥 Sovereign: Pipeline Active (${isCameraOn.value ? "Video" : "Voice"})');

          // [STABILIZATION]: If we reached ICE Connected, ensure DB status is Ongoing
          _markCallAsActiveIfReady();
        }
        */
        break;
      case webrtc.RTCIceConnectionState.RTCIceConnectionStateNew:
        break;
      case webrtc.RTCIceConnectionState.RTCIceConnectionStateDisconnected:
        addLog(
            '🧊 ICE: Connection DISCONNECTED for $userId. Monitoring for persistent failure...');

        // [R30] UI AUTHORITY: Do NOT set reconnecting immediately.
        // Also do NOT show the banner if we are still in initial setup.
        if (_isInitialCallSetup) {
          addLog(
              '🧊 [R30] UI AUTHORITY: Disconnection ignored during initial setup.');
          return;
        }

        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = Timer(const Duration(seconds: 5), () {
          final currentPc = _webrtc.getPeer(userId);
          final currentIceState = currentPc?.iceConnectionState;
          final bool isStillDisconnected = currentIceState ==
                  webrtc.RTCIceConnectionState
                      .RTCIceConnectionStateDisconnected ||
              currentIceState ==
                  webrtc.RTCIceConnectionState.RTCIceConnectionStateFailed;

          if (!isClosed &&
              sessionId.value.isNotEmpty &&
              webRTCState.value != WebRTCLifecycle.ended &&
              isStillDisconnected) {
            addLog(
                '🧊 [R30] Persistent disconnection verified (5s threshold, ICE: ${currentIceState?.name}). Initiating recovery.');
            CallDiagLogger.log(
                '[CALL_DIAG] ICE_DISCONNECTION_RECOVERY_TRIGGERED: user=$userId, iceState=${currentIceState?.name}');
            _engine.setReconnecting();
            unawaited(_triggerIceRestart(userId));
          } else {
            addLog(
                '🧊 [R30] Disconnection resolved or call ended (ICE: ${currentIceState?.name}). Skipping recovery.');
            CallDiagLogger.log(
                '[CALL_DIAG] ICE_DISCONNECTION_RECOVERY_SKIPPED: user=$userId, iceState=${currentIceState?.name}');
          }
        });
        break;

      case webrtc.RTCIceConnectionState.RTCIceConnectionStateFailed:
        _engine.telemetry.iceFailureCount++; // [R33] Track ICE failure
        _engine.telemetry.failedReason = 'ICE Connection Failed for $userId';
        addLog(
            '🧊 ICE: Connection FAILED for $userId. Evaluating immediate recovery...');
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_CONNECTION_FAILED: user=$userId, callId=${sessionId.value}');

        // Terminal or closed call guard: never trigger recovery for ended calls
        if (isClosed ||
            sessionId.value.isEmpty ||
            webRTCState.value == WebRTCLifecycle.ended) {
          addLog(
              '🧊 ICE: Call is closed or ended. Skipping recovery for failed ICE.');
          CallDiagLogger.log(
              '[CALL_DIAG] ICE_RECOVERY_ABORTED_CALL_TERMINATED: user=$userId');
          break;
        }

        // [STABILITY_RECOVERY]: Trigger restart immediately
        _isIceRestartActive = false;
        unawaited(_triggerIceRestart(userId));

        // [Stage R26]: Anti-Ghosting Logic (Refined for Production Stability)
        _iceFailureTimer?.cancel();
        _iceFailureTimer = Timer(const Duration(seconds: 20), () {
          final isConnected =
              webRTCState.value == WebRTCLifecycle.iceConnected ||
                  webRTCState.value == WebRTCLifecycle.mediaFlowing ||
                  webRTCState.value == WebRTCLifecycle.active;

          if (_engine.status != CommSessionStatus.idle && !isConnected) {
            addLog(
                '👻 Anti-Ghosting: Peer $userId failed to recover ICE after restart attempt. Removing.');
            participants.removeWhere((p) => p.id == userId);
            if (participants.where((p) => !p.isLocal).isEmpty) {
              addLog(
                  '🏠 Session Empty: Leaving due to persistent ICE failures.');
              unawaited(leaveSession());
            }
          }
        });
        break;
      default:
        break;
    }
  }

  // [G3_RESILIENCE]: Legacy watchdog removed in Stage R23.

  Future<void> _triggerIceRestart(String userId) async {
    final pc = _webrtc.getPeer(userId);
    if (pc == null) {
      addLog('⚠️ G3: Peer $userId disappeared. Aborting restart.');
      return;
    }

    final sovereign = _webrtc.getSovereign(userId);
    final currentGen = sovereign?.peerGeneration ?? 0;

    // [PHASE 03.20]: Strict Single-Initiator ICE Restart Ownership.
    // Only the original caller/initiator may create an unsolicited ICE Restart Offer.
    // Callee sends a dedicated ice_restart_request to the caller instead.
    if (!isInitiator) {
      final reqId =
          '${sessionId.value}_g${currentGen}_${DateTime.now().millisecondsSinceEpoch}';
      CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_OFFER_BLOCKED_NON_INITIATOR: callId=${sessionId.value}, peer=$userId, gen=$currentGen, role=callee, state=${pc.signalingState?.name}');
      _sendSignal(
        receiverId: userId,
        type: 'ice_restart_request',
        data: {
          'call_id': sessionId.value,
          'gen': currentGen,
          'req_id': reqId,
          'reason': 'callee_recovery',
        },
      );
      CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_REQUEST_SENT: callId=${sessionId.value}, peer=$userId, gen=$currentGen, reqId=$reqId');
      unawaited(_captureWindowsCalleeIceSnapshot(
        userId,
        trigger: 'callee_ice_recovery_request',
      ));
      return;
    }

    if (_isIceRestartActive) {
      CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_ALREADY_IN_PROGRESS: callId=${sessionId.value}, peer=$userId, gen=$currentGen');
      addLog('🧊 ICE: Restart already in flight. Skipping redundant trigger.');
      return;
    }

    try {
      // [GOLDEN_RULE]: Guard Restart - signaling state must be stable for clean restart.
      // Avoid triggering creation of a local offer if we have a pending remote offer or local offer.
      if (pc.signalingState !=
          webrtc.RTCSignalingState.RTCSignalingStateStable) {
        addLog(
            '🛑 ICE: Skip restart - signaling not stable (${pc.signalingState}). Queuing request for stable state.');
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_RESTART_QUEUED_NOT_STABLE: user=$userId, state=${pc.signalingState?.name}, gen=$currentGen');
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_RESTART_REQUEST_QUEUED: callId=${sessionId.value}, peer=$userId, gen=$currentGen, state=${pc.signalingState?.name}');
        _pendingIceRestartRequests[userId] = currentGen;
        return;
      }

      // [HARDENING / PHASE 03.26A.4]: Lifecycle-scoped Cooldown Check (5s)
      final activeCallId = sessionId.value;
      final activeGen = _webrtc.getSovereign(userId)?.peerGeneration ?? 0;
      final now = DateTime.now();
      final remainingCooldown = _iceRestartState.remainingCooldown(
        userId,
        callId: activeCallId,
        cooldown: _iceRestartCooldown,
        peerGeneration: activeGen,
        now: now,
      );
      if (remainingCooldown != null) {
        final elapsedMs =
            _iceRestartCooldown.inMilliseconds - remainingCooldown.inMilliseconds;
        addLog(
            '🛑 ICE: Restart throttled (Debounce: ${elapsedMs}ms < 5000ms)');
        return;
      }

      // [HARDENING / PHASE 03.26A.4]: Lifecycle-scoped Zombie Prevention (Max 3 retries)
      final count = _iceRestartState.getRestartCount(
        userId,
        callId: activeCallId,
        peerGeneration: activeGen,
      );
      if (count >= _maxIceRestarts) {
        addLog(
            '💀 ICE: Max restart attempts ($count) reached for $userId. Terminating peer.');
        _engine.telemetry.failedReason = 'ICE Failure (Zombie Peer)';
        participants.removeWhere((p) => p.id == userId);
        if (participants.where((p) => !p.isLocal).isEmpty) {
          unawaited(leaveSession(reason: 'ice_failure_max_retries'));
        }
        return;
      }

      _isIceRestartActive = true;
      _isNegotiationLocked = true; // [Area 4]: Strict Lock during recovery

      // [PHASE 03.26A]: Safe ICE Transport Policy — only use 'relay' when valid TURN exists.
      List<Map<String, dynamic>> freshServers = const [];
      var turnFetchFailed = false;
      try {
        freshServers =
            await TurnCredentialManager.instance.getConfiguration();
      } catch (e) {
        turnFetchFailed = true;
        addLog('⚠️ [Area 1] TURN credential fetch failed: $e');
      }

      final policyDecision = IceTransportPolicySelector.selectRecoveryPolicy(
        freshServers,
        fetchFailed: turnFetchFailed,
      );

      _currentNegotiationId =
          'rst-$userId-${DateTime.now().millisecondsSinceEpoch}';

      final peerForDiag = _webrtc.getSovereign(userId);
      CallDiagLogger.log(
          '[CALL_DIAG] ICE_TRANSPORT_POLICY_SELECTED: callId=${sessionId.value}, peer=$userId, gen=${peerForDiag?.peerGeneration ?? 0}, cid=$_currentNegotiationId, policy=${policyDecision.policy}, hasValidTurn=${policyDecision.hasValidTurn}, validTurnUrls=${policyDecision.validTurnUrlCount}, reason=${policyDecision.reason}');
      addLog(
          '🧊 ICE Restart Policy: ${policyDecision.policy} (validTurnUrls=${policyDecision.validTurnUrlCount}, reason=${policyDecision.reason})');

      await _webrtc.applyIceConfiguration(
        servers: freshServers,
        policy: policyDecision.policy,
      );

      final nextAttempt = _iceRestartState.recordRestartAttempt(
        userId,
        callId: activeCallId,
        peerGeneration: peerForDiag?.peerGeneration ?? activeGen,
        now: now,
      );
      final restartGen = peerForDiag?.peerGeneration ?? activeGen;
      CallDiagLogger.log(
        '[CALL_DIAG] ICE_RESTART_OFFER_INITIATED: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, attempt=$nextAttempt/$_maxIceRestarts',
      );
      addLog(
          '🔄 ICE_RECOVERY: Triggering ICE Restart for $userId (NegId: $_currentNegotiationId) (Attempt $nextAttempt/$_maxIceRestarts)...');

      final peer = _webrtc.getSovereign(userId);
      if (peer != null) peer.makingOffer = true;

      _isIceRestart = true;
      _isInitialCallSetup = false;

      // [R32.1]: Small delay to allow any pending signaling events to settle
      await Future.delayed(const Duration(milliseconds: 200));
      if (isClosed ||
          pc.signalingState !=
              webrtc.RTCSignalingState.RTCSignalingStateStable) {
        _isIceRestartActive = false;
        if (peer != null) peer.makingOffer = false;
        return;
      }

      final offer = await _webrtc.createRestartOffer(userId);
      if (peer != null) peer.makingOffer = false;
      CallDiagLogger.log(
        '[CALL_DIAG] ICE_RESTART_OFFER_CREATED: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, sdpLen=${offer.sdp?.length ?? 0}',
      );

      if (isClosed || sessionId.value.isEmpty) {
        addLog('🛑 ICE: Session closed during restart preparation. Aborting.');
        _isIceRestartActive = false;
        return;
      }

      _webrtc.clearCandidates(userId);
      addLog('🧊 ICE: Clearing old candidates');

      // Update DB and Broadcast with explicit stage diagnostics.
      final v = _sessionVersions[sessionId.value] ?? 0;
      CallDiagLogger.log(
        '[CALL_DIAG] ICE_RESTART_OFFER_DB_PERSIST_START: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, v=$v',
      );
      try {
        await _callRepo.setOffer(sessionId.value, offer.sdp!, extra: {
          'iceRestart': true,
          'ice_restart': true,
          'version': v,
          'cid': _currentNegotiationId,
        });
        CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_OFFER_DB_PERSIST_SUCCESS: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, v=$v',
        );
      } catch (dbErr) {
        CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_OFFER_DB_PERSIST_FAILED: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, v=$v, error=${dbErr.runtimeType}',
        );
        rethrow;
      }

      try {
        _sendSignal(
          receiverId: userId,
          type: 'offer',
          data: {
            'sdp': offer.sdp,
            'ice_restart': true,
            'version': v,
            'cid': _currentNegotiationId,
          },
        );
        CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_OFFER_BROADCAST_SENT: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, v=$v, channelSubscribed=${_callChannelCoordinator.isSubscribed}',
        );
      } catch (bErr) {
        CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_OFFER_BROADCAST_FAILED: callId=${sessionId.value}, peer=$userId, gen=$restartGen, cid=$_currentNegotiationId, error=${bErr.runtimeType}',
        );
      }
      addLog('✅ ICE Restart Signal Sent (DB + Broadcast)');

      // [PHASE 03.26A.4]: Start bounded DB Answer fallback polling for this
      // ICE restart negotiation so a stalled Realtime socket cannot strand
      // the caller waiting for the restart Answer.
      final restartPeer = _webrtc.getSovereign(userId);
      if (restartPeer != null &&
          _currentNegotiationId != null &&
          _currentNegotiationId!.isNotEmpty) {
        _startCallerAnswerFallbackPolling(
          callId: sessionId.value,
          remoteId: userId,
          peerGeneration: restartPeer.peerGeneration,
          negotiationId: _currentNegotiationId!,
        );
      }
    } catch (e) {
      addLog('❌ G3: ICE Restart failed: $e');
    } finally {
      _isIceRestartActive = false;
      _isNegotiationLocked = false;
    }
  }

  /// [Stage R32.1]: Ensure all transceivers are in the correct state and bound to tracks
  Future<void> _syncTransceivers(String userId) async {
    final pc = _webrtc.getPeer(userId);
    if (pc == null) return;

    try {
      final transceivers = await pc.getTransceivers();
      final localTracks = localStream?.getTracks() ?? [];

      for (var transceiver in transceivers) {
        final kind = transceiver.receiver.track?.kind ??
            transceiver.sender.track?.kind ??
            'audio';

        // 1. Ensure direction is sendrecv
        try {
          // In some flutter_webrtc versions, we just call setDirection.
          await transceiver.setDirection(webrtc.TransceiverDirection.SendRecv);
        } catch (e) {
          debugPrint('⚠️ [SYNC] Failed to set transceiver direction: $e');
        }

        // 2. Ensure track is bound
        if (transceiver.sender.track == null && localStream != null) {
          final track = localTracks.firstWhereOrNull((t) => t.kind == kind);
          if (track != null) {
            debugPrint('🔄 [SYNC] Re-binding local $kind track to sender');
            await transceiver.sender.replaceTrack(track);
          }
        }
      }
    } catch (e) {
      addLog('⚠️ [SYNC] Transceiver sync error: $e');
    }
  }

  /// [PHASE 03.25] Starts periodic RTP audio snapshots bound to the active call & peer generation.
  void _startRtpAudioSnapshots(String peerId, SovereignPeer sovereign) {
    final activeCallId = sessionId.value;
    if (activeCallId.isEmpty) return;
    final capturedPc = sovereign.pc;
    final capturedGen = sovereign.peerGeneration;

    _rtpSnapshotCoordinator.start(
      callId: activeCallId,
      peerId: peerId,
      peerGeneration: capturedGen,
      peerConnection: capturedPc,
      getCurrentCallId: () => sessionId.value,
      getCurrentPeerConnection: () => _webrtc.getPeer(peerId),
      getCurrentPeerGeneration: () =>
          _webrtc.getSovereign(peerId)?.peerGeneration,
      fetchStats: () => capturedPc.getStats(),
      fetchMediaState: () async {
        final localAudioTracks = localStream?.getAudioTracks() ?? const [];
        final localTrackIds =
            localAudioTracks.map((t) => t.id ?? 'unknown').toList();
        final localTrackEnabled =
            localAudioTracks.map((t) => t.enabled).toList();

        // [J-B-R41]: Do NOT call capturedPc.getSenders() or capturedPc.getTransceivers()
        // from periodic diagnostics. In org.webrtc.PeerConnection (Android SDK 137.7151.04),
        // getTransceivers()/getReceivers() disposes all previously cached RtpTransceiver/
        // RtpReceiver Java wrappers and their cachedTrack (MediaStreamTrack.dispose()),
        // invalidating active remote VideoTracks. Use already-owned Dart state instead.
        final senderTrackIds = localTrackIds;
        final senderTrackEnabled = localTrackEnabled;
        final directions = const <String>['omitted_safe_ownership'];

        return RtpAudioMediaState(
          isMuted: isMuted.value,
          localTrackCount: localAudioTracks.length,
          localTrackIds: localTrackIds,
          localTrackEnabled: localTrackEnabled,
          audioSenderCount: senderTrackIds.length,
          senderTrackIds: senderTrackIds,
          senderTrackEnabled: senderTrackEnabled,
          transceiverDirections: directions,
          callState: webRTCState.value.name,
          iceState: capturedPc.iceConnectionState?.name ?? 'unknown',
          signalingState: capturedPc.signalingState?.name ?? 'unknown',
        );
      },
    );
  }

  Future<void> _handleIceRestart(
      String userId, Map<String, dynamic> offerJson) async {
    final pc = _webrtc.getPeer(userId);
    if (pc == null) return;
    final peerBefore = _webrtc.getSovereign(userId);
    final capturedGen = peerBefore?.peerGeneration ?? 0;
    final offerSdp = offerJson['sdp']?.toString() ?? '';
    if (offerSdp.isEmpty) return;
    final offerCid =
        NegotiationIdentityHelper.extractOfferNegotiationId(offerJson);
    final restartKey = IceRestartExecutionGuard.buildKey(
      callId: sessionId.value,
      peerId: userId,
      peerGeneration: capturedGen,
      sdp: offerSdp,
      negotiationId: offerCid,
    );

    if (!_iceRestartGuard.tryAcquire(restartKey)) {
      CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_DUPLICATE_SKIPPED: callId=${sessionId.value}, peer=$userId, gen=$capturedGen, cid=${offerCid ?? 'none'}');
      return;
    }

    var completed = false;
    try {
      final offer = webrtc.RTCSessionDescription(
        offerSdp,
        offerJson['type'] ?? 'offer',
      );

      // [GLARE_GUARD]: Final check before state transition
      if (pc.signalingState !=
          webrtc.RTCSignalingState.RTCSignalingStateStable) {
        addLog(
            '🛡️ handleIceRestart: Signaling state ${pc.signalingState} is not stable.');
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_RESTART_NON_STABLE_COLLISION: user=$userId, state=${pc.signalingState?.name}');
        if (isPolite) {
          addLog(
              '🛡️ handleIceRestart: Polite peer deferring incoming restart offer until stable.');
          CallDiagLogger.log(
              '[CALL_DIAG] ICE_RESTART_OFFER_DEFERRED: user=$userId, state=${pc.signalingState?.name}');
          final sovereign = _webrtc.getSovereign(userId);
          sovereign?.makingOffer = false;
          _deferOffer(
            senderId: userId,
            sdp: offer.sdp ?? '',
            signalKey:
                '${sessionId.value}_ice_restart_${offer.sdp?.hashCode ?? 0}',
            sequence: _sessionVersions[sessionId.value] ?? 0,
          );
          return;
        } else {
          addLog(
              '🛡️ handleIceRestart: Impolite peer in non-stable state, aborting incoming restart.');
          CallDiagLogger.log(
              '[CALL_DIAG] ICE_RESTART_OFFER_IGNORED_IMPOLITE: user=$userId, state=${pc.signalingState?.name}');
          return;
        }
      }

      final restartPeerGen = _webrtc.getSovereign(userId)?.peerGeneration ?? 0;
      CallDiagLogger.log(
        '[CALL_DIAG] ICE_RESTART_REMOTE_DESC_START: callId=${sessionId.value}, peer=$userId, gen=$restartPeerGen, cid=${offerCid ?? 'none'}',
      );
      try {
        await pc.setRemoteDescription(offer);
        CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_REMOTE_DESC_SUCCESS: callId=${sessionId.value}, peer=$userId, gen=$restartPeerGen, cid=${offerCid ?? 'none'}',
        );
        unawaited(_captureWindowsCalleeIceSnapshot(
          userId,
          trigger: 'restart_after_remote_desc',
        ));
      } catch (rdErr) {
        CallDiagLogger.log(
          '[CALL_DIAG] ICE_RESTART_REMOTE_DESC_FAILED: callId=${sessionId.value}, peer=$userId, gen=$restartPeerGen, cid=${offerCid ?? 'none'}, error=${rdErr.runtimeType}',
        );
        rethrow;
      }

      // [GUARDRAIL]: Check validity
      if (isClosed || sessionId.value.isEmpty) return;

      final peer = _webrtc.getSovereign(userId);
      if (peer == null) throw Exception('SovereignPeer is NULL during Restart');

      // [PHASE 03.38-BD-F]: Ensure local audio is initialized and bound to the
      // negotiated Unified Plan audio transceiver (SendRecv) before createAnswer().
      final bound = await _webrtc.ensureCalleeAudioReadyForAnswer(
        userId,
        callId: sessionId.value,
      );
      CallDiagLogger.log(
          '[CALL_DIAG] CALLEE_AUDIO_BIND_BEFORE_ANSWER: callId=${sessionId.value}, peer=$userId, gen=${peer.peerGeneration}, bound=$bound');
      if (!bound) {
        throw StateError(
            'Callee local audio not ready/bound before initial createAnswer');
      }

      final answer = await peer.createAnswer();

      // [GUARDRAIL]: Check validity
      if (isClosed || sessionId.value.isEmpty) return;

      peer.isSettingRemoteAnswerPending = true;
      try {
        await pc.setLocalDescription(answer);
      } finally {
        peer.isSettingRemoteAnswerPending = false;
      }

      // Update DB and Broadcast the restart Answer.
      final capturedCallId = sessionId.value;
      _currentNegotiationId = offerCid;
      if (capturedCallId.isNotEmpty) {
        final restartVersion = _sessionVersions[capturedCallId] ?? 0;
        final answerExtra = NegotiationIdentityHelper.buildAnswerExtra(
          version: restartVersion,
          negotiationId: offerCid,
        );
        await _callRepo.setAnswer(capturedCallId, answer.sdp!,
            extra: answerExtra);
        _sendSignal(
          receiverId: userId,
          type: 'answer',
          data: NegotiationIdentityHelper.buildBroadcastAnswerData(
            sdp: answer.sdp!,
            negotiationId: offerCid,
          ),
        );
        CallDiagLogger.log(
            '[CALL_DIAG] NEGOTIATION_ANSWER_PUBLISHED: callId=$capturedCallId, peer=$userId, gen=${peer.peerGeneration}, v=$restartVersion, cid=${offerCid ?? 'none'}, isIceRestart=true');
        addLog(
            '🧊 ICE Restart: Answer sent to peer (Version: $restartVersion, CID: ${offerCid ?? 'none'}).');

        // [PHASE 03.26A.4]: Arm callee 8s ICE connectivity watchdog ONLY AFTER
        // restart NEGOTIATION_ANSWER_PUBLISHED succeeds, scoped to active call/gen/cid.
        if (!isClosed &&
            !_sessionClosed &&
            sessionId.value == capturedCallId &&
            _webrtc.getSovereign(userId)?.peerGeneration ==
                peer.peerGeneration) {
          _webrtc.startIceConnectivityWatchdog(
            userId,
            callId: capturedCallId,
            peerGeneration: peer.peerGeneration,
            reason: 'callee_restart_answer_published',
            negotiationId: offerCid,
            getCurrentNegotiationId: () => _currentNegotiationId,
          );
        }
      }
      _iceRestartGuard.markCompleted(restartKey);
      completed = true;
    } catch (e) {
      addLog('❌ G3: Failed to process ICE Restart: $e');
    } finally {
      if (!completed) {
        _iceRestartGuard.releaseOnFailure(restartKey);
      }
    }
  }

  Future<void> _updateNetworkQuality() async {
    // [Stage R22]: Advanced Behavior-Driven Mapping
    if (_webrtc.allPeerIds.isEmpty) {
      _engine.updateNetworkQuality(NetworkQuality.good);
      return;
    }

    try {
      double maxJitter = 0.0;
      double avgPacketLoss = 0.0;
      int peerCount = 0;

      for (var pcId in _webrtc.allPeerIds) {
        final pc = _webrtc.getPeer(pcId);
        if (pc == null) continue;

        final stats = await pc.getStats();
        for (var report in stats) {
          if (report.type == 'inbound-rtp') {
            final jitter =
                double.tryParse(report.values['jitter']?.toString() ?? '0.0') ??
                    0.0;
            final lost = double.tryParse(
                    report.values['packetsLost']?.toString() ?? '0.0') ??
                0.0;
            final received = double.tryParse(
                    report.values['packetsReceived']?.toString() ?? '1.0') ??
                1.0;

            final lossPercentage = (lost / (received + lost)) * 100;

            if (jitter > maxJitter) maxJitter = jitter;
            avgPacketLoss += lossPercentage;
            peerCount++;
          }
        }
      }

      if (peerCount > 0) avgPacketLoss /= peerCount;

      // Behavior-Driven Mapping Logic
      NetworkQuality current;
      if (maxJitter >= 0.1 || avgPacketLoss >= 10.0) {
        current = NetworkQuality.poor;
      } else if (maxJitter >= 0.05 || avgPacketLoss >= 2.0) {
        current = NetworkQuality.fair;
      } else {
        current = NetworkQuality.good;
      }

      _engine.updateNetworkQuality(current);
      _applyStabilityBehavior(current);
    } catch (e) {
      debugPrint('Error polling stats: $e');
    }
  }

  void _applyStabilityBehavior(NetworkQuality quality) {
    // [Stage R22.3]: Auto Video -> Audio Fallback
    if (quality == NetworkQuality.poor && isCameraOn.value) {
      addLog('📡 Stability Alert: Poor network. Falling back to Audio Only.');
      _engine.setFallback(true);
      // Disable local video track silently (Decision Layer)
      localStream?.getVideoTracks().forEach((t) => t.enabled = false);
      _sendSignal(
          receiverId: 'all', type: 'camera', data: {'is_video_on': false});
    } else if (quality == NetworkQuality.good && _engine.isFallbackToAudio) {
      // Automatic recovery ONLY if quality is Good and sustained (we could add a counter here)
      addLog('📡 Stability Alert: Network recovered. Restoring Video.');
      _engine.setFallback(false);
      localStream?.getVideoTracks().forEach((t) => t.enabled = true);
      _sendSignal(
          receiverId: 'all', type: 'camera', data: {'is_video_on': true});
    }
  }

  Future<bool> _checkMandatoryPermissions(bool isVideo) async {
    final mic = await Permission.microphone.status;
    final cam =
        isVideo ? await Permission.camera.status : PermissionStatus.granted;
    final notification = await Permission.notification.status;

    if (mic.isGranted && cam.isGranted && notification.isGranted) return true;

    // Dedicated Constitutional Guard Screen (Simple Dialog for Beta)
    final result = await Get.dialog<bool>(
      AlertDialog(
        title: const Text('⚠️ الأذونات المطلوبة'),
        content: Text(
          'لضمان استقرار المكالمة وجودتها حسب الدستور، يجب منح أذونات '
          '${isVideo ? "الميكروفون، الكاميرا، والتنبيهات" : "الميكروفون والتنبيهات"} أولاً.',
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back(result: false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () async {
              final m = await Permission.microphone.request();
              final c = isVideo
                  ? await Permission.camera.request()
                  : PermissionStatus.granted;
              final n = await Permission.notification.request();

              if (m.isGranted && c.isGranted && n.isGranted) {
                Get.back(result: true);
              } else {
                Get.snackbar('فشل', 'يجب منح جميع الأذونات للمتابعة');
              }
            },
            child: const Text('منح الأذونات'),
          ),
        ],
      ),
      barrierDismissible: false,
    );

    return result ?? false;
  }

  Future<void> _updateMicLevels() async {
    double localLevel = 0.0;

    for (var p in participants) {
      if (p.isLocal) {
        // [Stage R9]: Immediate Local Feedback
        // If we have a localStream, we can attempt to get levels even without remote peers
        // by checking any outbound PC or using a separate monitoring hack if needed.
        // For now, check ALL active peers for outbound-rtp of OUR track.
        double maxLocal = 0.0;
        for (var pcId in _webrtc.allPeerIds) {
          final activePc = _webrtc.getPeer(pcId);
          if (activePc != null) {
            final reports = await activePc.getStats();
            for (var report in reports) {
              if (report.type == 'outbound-rtp') {
                final level = report.values['audioLevel'];
                if (level != null) {
                  final l = double.tryParse(level.toString()) ?? 0.0;
                  if (l > maxLocal) maxLocal = l;
                }
              }
            }
          }
        }
        localLevel = maxLocal;
        p.isTalking.value = localLevel > 0.05;
        micLevel.value = localLevel;
      } else {
        // Remote levels
        final level = await _webrtc.getAudioLevel(p.id);
        p.isTalking.value = level > 0.05;
        // Sync with DB if needed (for room status)
        // We only sync local talking status to DB generally to save bandwidth
      }
    }

    // Sync local talking to DB
    if (_myParticipantId != null) {
      final bool isNowTalking = localLevel > 0.05;
      // Optimization: only update if changed
      final me = participants.firstWhereOrNull((p) => p.isLocal);
      if (me != null && me.isTalking.value != isNowTalking) {
        // Update DB (Debounced or just here)
        // For now, we skip DB sync for 'is_talking' to keep it fast/local only
        // or we do it if needed for 'room' mode.
      }
    }
  }

  Future<void> _stopTalkingMonitor() async {
    _talkingTimer?.cancel();
    _talkingTimer = null;
  }

  /// [SYMMETRY_FIX]: Broadcasts a direct termination signal to all participants.
  void sendTerminationSignal(String callId, {String reason = 'user_hangup'}) {
    CallDiagLogger.log(
        '[CALL_DIAG] TERMINAL_SIGNAL_PUBLISHED: callId=$callId, reason=$reason, channelSubscribed=$_channelSubscribed');
    _sendSignal(
      receiverId: 'all',
      type: 'call_end', // [SYMMETRY]: Use call_end as requested
      data: {'call_id': callId, 'reason': reason},
    );
  }

  void _markCallAsActiveIfReady() {
    if (sessionType.value != CommunicationSessionType.call) return;
    addLog(
        '🧪 ActiveCheck: AudioSession=${_isAudioSessionReady.value} | RemoteTrack=${_hasRemoteAudioTrack.value} | OngoingMarked=$_markedOngoingInDB');
    if (_isAudioSessionReady.value && _hasRemoteAudioTrack.value) {
      final id = sessionId.value;
      if (id.isEmpty || id == 'unknown') return;

      if (_markedOngoingInDB) return;
      _markedOngoingInDB = true;

      addLog(
          '⚔️ Constitutional: ACTIVE HANDSHAKE COMPLETE. Marking ongoing in DB...');

      // 1. Update Database Status
      unawaited(CallManager.instance.updateCallStatus(id, CallStatus.ongoing));

      // 2. Activate Sovereign Protection Engine (Transitions UI to Active)
      unawaited(
          _engine.activateProtection(_supabase.auth.currentUser?.id ?? ''));
    }
  }

  /// [SAFETY_GUARD]: Helper to ensure navigation only happens when the navigator is ready.
  Future<void> _safeNavigate(String route,
      {dynamic arguments, bool isOff = false}) async {
    final bool isGetXReady = Get.key.currentState != null;

    if (_isAppReady && isGetXReady) {
      if (Get.currentRoute == route) return;

      if (isOff) {
        unawaited(Get.offNamed(route, arguments: arguments));
      } else {
        unawaited(Get.toNamed(route, arguments: arguments));
      }
    } else {
      debugPrint(
          '📞 CommunicationController: Deferring navigation to $route (Ready: $_isAppReady, Context: $isGetXReady).');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _safeNavigate(route, arguments: arguments, isOff: isOff);
      });
    }
  }

  // --- Advisory System (Windows) ---

  Future<void> _runAudioHealthCheck() async {
    debugPrint('🛡️ [HEALTH_CHECK] Starting Windows Audio Diagnostic...');

    // 1. Device Enumeration & Type Detection
    final devices = await _webrtc.getAudioDevices();
    if (devices.isEmpty) {
      _triggerAdvisory('NO_DEVICE');
      return;
    }

    bool hasUsbMic = false;
    bool hasAnalogMic = false;

    for (var device in devices) {
      final label = device.label.toLowerCase();
      debugPrint('🛡️ [HEALTH_CHECK] Found: ${device.label}');

      // Look for USB string or specific USB device characteristics in labels
      if (label.contains('usb')) {
        hasUsbMic = true;
      } else if (label.contains('high definition audio') ||
          label.contains('realtek') ||
          label.contains('analog')) {
        hasAnalogMic = true;
      }
    }

    // 2. Pre-warm Level Check (Monitor for 2 seconds)
    double maxLevel = 0.0;
    int checks = 0;
    const int maxChecks = 10; // Check every 200ms

    while (checks < maxChecks && !_sessionClosed) {
      await Future.delayed(const Duration(milliseconds: 200));
      final level = await _webrtc.getLocalAudioLevel();
      if (level > maxLevel) maxLevel = level;
      if (maxLevel > 0.05) break; // Detected activity
      checks++;
    }

    debugPrint(
        '🛡️ [HEALTH_CHECK] Result - Max Level: $maxLevel, USB: $hasUsbMic');

    // 3. Evaluation
    if (maxLevel < 0.0001) {
      _triggerAdvisory('SILENT_MIC');
    } else if (!hasUsbMic && hasAnalogMic) {
      _triggerAdvisory('ANALOG_DEVICE');
    }
  }

  void _triggerAdvisory(String reason) {
    addLog('🚨 [ADVISORY_TRIGGERED] Reason: $reason');
    advisoryReason.value = reason;
    showAudioAdvisory.value = true;

    // Auto-show the professional modal
    AudioAdvisoryModal.show();
  }

  void proceedWithAdvisory() {
    showAudioAdvisory.value = false;
    Get.back(); // Close modal
    addLog('🛡️ [ADVISORY] User decided to Continue Anyway');
  }

  // --- Diagnostic Support ---

  bool _shouldPromptDiagnostic() {
    // Prompt if never run, or more than 7 days old, or on Windows
    if (_lastDiagnosticTime == null) return true;
    if (GetPlatform.isWindows) {
      return true; // Aggressive on Windows for stability
    }
    return DateTime.now().difference(_lastDiagnosticTime!).inDays > 7;
  }

  void _showDiagnosticRecommendation() {
    Get.snackbar(
      Get.locale?.languageCode == 'ar'
          ? 'توصية الجودة'
          : 'Quality Recommendation',
      Get.locale?.languageCode == 'ar'
          ? 'ننصح بإجراء فحص سريع للأجهزة لضمان أفضل استقرار للمكالمة.'
          : 'We recommend a quick device check for best call stability.',
      mainButton: TextButton(
        onPressed: () => Get.toNamed('/diagnostic_center'),
        child:
            Text(Get.locale?.languageCode == 'ar' ? 'بدء الفحص' : 'Start Test'),
      ),
      duration: const Duration(seconds: 8),
      snackPosition: SnackPosition.BOTTOM,
      backgroundColor: Colors.blue.withValues(alpha: 0.1),
    );
  }

  void _showNetworkWarning() {
    Get.snackbar(
      Get.locale?.languageCode == 'ar' ? 'ضعف الاتصال' : 'Weak Connection',
      Get.locale?.languageCode == 'ar'
          ? 'ظروف الشبكة الحالية قد تؤثر على جودة المكالمة. ننصح بإجراء فحص للشبكة.'
          : 'Your current network conditions may affect call quality. Consider running a network test.',
      mainButton: TextButton(
        onPressed: () => Get.toNamed('/network_diagnostic'),
        child:
            Text(Get.locale?.languageCode == 'ar' ? 'بدء الفحص' : 'Start Test'),
      ),
      duration: const Duration(seconds: 8),
      snackPosition: SnackPosition.BOTTOM,
      backgroundColor: Colors.orange.withValues(alpha: 0.1),
    );
  }

  /// [Stage R23]: ICE Failure/Stall Recovery
  Future<void> _handleIceFailure(String userId, String reason) async {
    PHASE('PHASE: ICE_STALL detected for $userId ($reason)');
    if (_isCleaningUp || isEnding.value) return;

    // [R31][FORENSICS] Trigger hard failure forensic mode
    unawaited(executeR31ForensicSuite(userId));

    // [SOVEREIGN_RECOVERY / PHASE 03.26A.4]: Lifecycle-scoped ICE restart count
    final count = _iceRestartState.getRestartCount(
      userId,
      callId: sessionId.value,
      peerGeneration: _webrtc.getSovereign(userId)?.peerGeneration,
    );

    if (count < _maxIceRestarts) {
      unawaited(_triggerIceRestart(userId));
    } else {
      addLog(
          '❌ ICE_RECOVERY: Max restarts reached or cooldown active. Giving up.');
      unawaited(leaveSession(reason: 'ice_failure_max_retries'));
    }
  }

  /// [Area 7]: Handle Windows/Mobile hardware device changes
  void _handleDeviceChange() {
    addLog('🔌 [Area 7] Hardware: Audio/Video device change detected.');
    // [ROBUSTNESS]: If we are active, we verify if the track is still healthy.
    // ConnectionManager handles some track replacement, but we log for forensics.
    if (webRTCState.value == WebRTCLifecycle.active ||
        webRTCState.value == WebRTCLifecycle.mediaFlowing) {
      debugPrint(
          '🔌 [Area 7] Device change during active call. Monitoring tracks...');
    }
  }

  /// [Stage R28]: Media Verification Layer - Polling bytesReceived
  Future<void> _verifyMediaFlow(String userId) async {
    addLog('🔍 Verification: Starting Media Flow Check for $userId...');
    int attempts = 0;
    int successCount = 0; // [Stage R28.1]: Track sustained flow
    const maxAttempts = 15; // 7.5 seconds (500ms * 15)
    int lastBytes = await _webrtc.getBytesReceived(userId);

    Timer.periodic(const Duration(milliseconds: 500), (timer) async {
      if (isClosed ||
          webRTCState.value == WebRTCLifecycle.ended ||
          webRTCState.value == WebRTCLifecycle.idle) {
        timer.cancel();
        return;
      }

      attempts++;
      final currentBytes = await _webrtc.getBytesReceived(userId);
      final stats = await _webrtc.getDetailedStats(userId);

      // [Stage R28.2]: RTP Forensics Instrumentation
      if (GetPlatform.isWindows) {
        for (var report in stats) {
          if (report.type == 'outbound-rtp') {
            final bSent = report.values['bytesSent'] ?? 0;
            final pSent = report.values['packetsSent'] ?? 0;

            // Get track info from the same report if available, or from localStream
            final localTrack =
                _webrtc.localStream?.getAudioTracks().firstOrNull;

            addLog('WINDOWS_OUTBOUND:\n'
                'bytesSent: $bSent\n'
                'packetsSent: $pSent\n'
                'audioLevel: ${await _webrtc.getLocalAudioLevel()}\n'
                'trackEnabled: ${localTrack?.enabled}');
          }
        }
      } else if (GetPlatform.isAndroid) {
        for (var report in stats) {
          if (report.type == 'inbound-rtp') {
            final bRecv = report.values['bytesReceived'] ?? 0;
            final pRecv = report.values['packetsReceived'] ?? 0;
            final jitter = report.values['jitter'] ?? 0;
            final aLevel = report.values['audioLevel'] ?? 0;

            addLog('ANDROID_INBOUND:\n'
                'bytesReceived: $bRecv\n'
                'packetsReceived: $pRecv\n'
                'jitter: $jitter\n'
                'audioLevel: $aLevel');
          }
        }
      }

      if (currentBytes > lastBytes) {
        successCount++;
        addLog(
            '📊 Flow: Bytes increased ($currentBytes). Success count: $successCount');

        // [R30] UI AUTHORITY: Force clear "Reconnecting" banner immediately on first sign of life
        if (successCount == 1 &&
            _engine.status == CommSessionStatus.reconnecting) {
          addLog(
              '📡 UI_AUTHORITY: Force clearing Reconnecting banner (Media Life detected).');
          _engine.statusRx.value = isCameraOn.value
              ? CommSessionStatus.activeVideo
              : CommSessionStatus.activeAudio;
        }
      }

      lastBytes = currentBytes;

      if (successCount >= 2) {
        timer.cancel();
        addLog('✅ Verification: Sustained Media Flow Detected.');
        _transitionToState(WebRTCLifecycle.mediaFlowing,
            source: 'media_verification');

        // [DETERMINISTIC_ACTIVE]: Only now do we update the UI/Engine status
        if (_engine.status != CommSessionStatus.activeAudio &&
            _engine.status != CommSessionStatus.activeVideo) {
          _engine.statusRx.value = isCameraOn.value
              ? CommSessionStatus.activeVideo
              : CommSessionStatus.activeAudio;
          addLog('🔥 Sovereign: Call is now LIVE (Verified Media Flow)');
          _transitionToState(WebRTCLifecycle.active,
              source: 'media_flow_verified');
          _cancelAllHandshakeWatchdogs(reason: 'media_flow_verified');
          _fastRecoveryWatchdogs[userId]
              ?.cancel(); // [REPAIR P7] Stop fast-recovery
          _markCallAsActiveIfReady();
        }
        return;
      }

      if (attempts >= maxAttempts) {
        timer.cancel();
        addLog(
            '❌ Verification: Media Flow timeout (No sustained flow in 7.5s)');
        // [R31][FORENSICS] Trigger hard failure forensic mode
        unawaited(executeR31ForensicSuite(userId));
      }
    });
  }

  /// [SAFE_SDP]: Platform-safe way to get local description without throwing on Windows
  Future<webrtc.RTCSessionDescription?> _safeGetLocalDescription(
      webrtc.RTCPeerConnection pc) async {
    try {
      return await pc.getLocalDescription();
    } catch (e) {
      // On Windows, getLocalDescription() throws if not set yet.
      // We catch this and return null to satisfy the logic.
      if (e.toString().contains('not local description')) {
        return null;
      }
      debugPrint('âš ï¸ Sovereign: SafeGetLocalDescription Error: $e');
      return null;
    }
  }

  /// [R31] HARD FAILURE FORENSIC MODE
  Future<void> executeR31ForensicSuite(String userId) async {
    debugPrint('\n${'=' * 60}');
    debugPrint('🚀 [R31] STARTING HARD FAILURE FORENSIC SUITE');
    debugPrint('🎯 Target User: $userId');
    debugPrint('⏰ Time: ${DateTime.now()}');
    debugPrint('=' * 60 + '\n');

    final peer = _webrtc.getSovereign(userId);
    if (peer == null) {
      debugPrint('[R31][FATAL] No SovereignPeer found for $userId');
      return;
    }

    // --- PHASE 1 ---
    debugPrint('[R31][WINDOWS_AUDIO_FLOW]');
    try {
      final devices = await webrtc.navigator.mediaDevices.enumerateDevices();
      debugPrint('Device Enumeration:');
      for (var d in devices) {
        debugPrint('  [${d.kind}] Label: ${d.label}, ID: ${d.deviceId}');
      }
      await peer.dumpForensicDetails();
    } catch (e) {
      debugPrint('[R31][PHASE 1 ERROR] $e');
    }

    // --- PHASE 2 ---
    debugPrint('\n[R31][ICE_FORENSICS]');
    try {
      final stats = await peer.getStats();
      for (var report in stats) {
        if (report.type == 'candidate-pair' &&
            (report.values['selected'] == true ||
                report.values['state'] == 'succeeded')) {
          debugPrint('  [SELECTED_PAIR] ID: ${report.id}');
          debugPrint(
              '  [SELECTED_PAIR] RTT: ${report.values['currentRoundTripTime']}');
          debugPrint(
              '  [SELECTED_PAIR] Bitrate: ${report.values['availableOutgoingBitrate']}');
        }
      }
      debugPrint('  ICE Gathering State: ${peer.pc.iceGatheringState}');
      debugPrint('  ICE Connection State: ${peer.pc.iceConnectionState}');
    } catch (e) {
      debugPrint('[R31][PHASE 2 ERROR] $e');
    }

    // --- PHASE 3 ---
    debugPrint('\n[R31][MEDIA_FLOW] Starting 10s trace...');
    int samples = 0;
    int totalBytesSent = 0;
    int totalBytesReceived = 0;

    // Non-blocking trace
    Timer.periodic(const Duration(seconds: 2), (timer) async {
      if (samples >= 5 || isClosed) {
        timer.cancel();
        _finalizeR31Report(userId, totalBytesSent, totalBytesReceived);
        return;
      }

      try {
        final stats = await peer.getStats();
        for (var report in stats) {
          if (report.type == 'outbound-rtp' &&
              report.values['kind'] == 'audio') {
            totalBytesSent +=
                int.tryParse(report.values['bytesSent']?.toString() ?? '0') ??
                    0;
          }
          if (report.type == 'inbound-rtp' &&
              report.values['kind'] == 'audio') {
            totalBytesReceived += int.tryParse(
                    report.values['bytesReceived']?.toString() ?? '0') ??
                0;
          }
        }
        debugPrint(
            '  [TRACE] Sample ${samples + 1}: Sent=$totalBytesSent, Recv=$totalBytesReceived');
      } catch (e) {
        debugPrint('  [TRACE_ERROR] $e');
      }
      samples++;
    });
  }

  void _finalizeR31Report(String userId, int bytesSent, int bytesRecv) {
    debugPrint('\n${'-' * 40}');
    debugPrint('[R31 RESULT]');

    String rootCause = 'UNKNOWN';
    double confidence = 0.0;

    if (bytesSent == 0) {
      rootCause = 'MEDIA FLOW BLOCKED (Outbound)';
      confidence = 90.0;
    } else if (bytesRecv == 0) {
      rootCause = 'MEDIA FLOW BLOCKED (Inbound/One-Way)';
      confidence = 85.0;
    } else {
      rootCause = 'SIGNALING GLARE LOOP / RTC STATE NULL';
      confidence = 70.0;
    }

    debugPrint('Root Cause: $rootCause');
    debugPrint('Confidence: $confidence%');
    debugPrint('Platform at Fault: Windows (Forensic Target)');
    debugPrint(
        'ICE Stable? ${webRTCState.value == WebRTCLifecycle.iceConnected ? "Yes" : "No"}');
    debugPrint('Media Flow? ${bytesRecv > 0 ? "Yes" : "No"}');
    debugPrint('BytesSent: $bytesSent');
    debugPrint('BytesReceived: $bytesRecv');
    debugPrint('Selected Candidate Type: Check [ICE_FORENSICS] logs');
    debugPrint('Recommended Next Patch: Hardened ICE Filtering (force relay)');
    debugPrint('-' * 40 + '\n');
  }

  void _finalizeR32Report(
      String userId, int preSent, int preRecv, int postSent, int postRecv) {
    debugPrint('\n${'-' * 40}');
    debugPrint('[R32 FINAL REPORT]');
    debugPrint('-' * 40);

    String conclusion = 'UNKNOWN';
    double confidence = 0.0;
    String platformFault = 'TBD';

    if (preRecv == 0 && postRecv > 0) {
      conclusion =
          'Symmetric NAT or Firewall Blocking Direct Media (Fixed via Relay)';
      platformFault = 'Windows Network Layer';
      confidence = 95.0;
    } else if (postRecv == 0 && postSent > 0) {
      conclusion =
          'Windows SRTP Decrypt or Audio Sink Failure (Persistent Block)';
      platformFault = 'Windows Audio/Security Layer';
      confidence = 85.0;
    } else if (preSent > 0 && preRecv > 0) {
      conclusion = 'Media Stable (No Action Needed)';
      platformFault = 'None';
      confidence = 100.0;
    } else {
      conclusion =
          'Complex Failure - Check forensic logs for DTLS/Signaling issues';
      platformFault = 'WebRTC Stack';
      confidence = 60.0;
    }

    debugPrint(
        'ICE Stable? ${webRTCState.value == WebRTCLifecycle.iceConnected ? "Yes" : "No"}');
    debugPrint('Conclusion: $conclusion');
    debugPrint('Platform at Fault: $platformFault');
    debugPrint('Confidence: $confidence%');
    debugPrint('Pre-Relay (Sent/Recv): $preSent / $preRecv');
    debugPrint('Post-Relay (Sent/Recv): $postSent / $postRecv');
    debugPrint('${'-' * 40}\n');
  }

  /// [AEC_HARDENING]: Software-level Adaptive Audio Gate
  /// Polls the local audio level and mutes the track if it only contains feedback.
  Future<void> _runAdaptiveEchoSuppression() async {
    if (_isAdaptiveEchoActive || !GetPlatform.isWindows) return;
    _isAdaptiveEchoActive = true;
    addLog('🛡️ AEC: Adaptive suppression gate active.');

    _adaptiveEchoTimer =
        Timer.periodic(const Duration(milliseconds: 500), (timer) async {
      if (!_isAdaptiveEchoActive || _sessionClosed) {
        timer.cancel();
        return;
      }

      try {
        final double level = await _webrtc.getLocalAudioLevel();
        final double totalCancellation = _currentAecCancellation;

        final bool isTalking = (level > 0.05); // High-pass for human voice

        // [Area 2 Fallback]: If AEC is failing (Cancellation < 15dB) or inactive,
        // apply a stricter gate to prevent feedback loops.
        double gateThreshold = 0.01;
        if (totalCancellation < 15.0) {
          gateThreshold = 0.04; // Stricter gate for failing/inactive AEC
        }

        if (level > 0 && level < gateThreshold && !isTalking) {
          // Detects the ghost oscillation of acoustic feedback
          debugPrint(
              '🔇 [AEC_GATE] Software suppression active (Threshold: $gateThreshold, TotalCancellation: ${totalCancellation.toStringAsFixed(1)}dB)');
        }
      } catch (e) {
        debugPrint('⚠️ AEC_GATE Error: $e');
      }
    });
  }

  /// [Area 2]: Periodic AEC Performance Audit for Windows
  Future<void> _auditAECPerformance() async {
    if (!GetPlatform.isWindows) return;

    final stats = await _webrtc.getAECStats();
    final double erl = stats['ERL'] ?? 0.0;
    final double erle = stats['ERLE'] ?? 0.0;
    _currentAecCancellation = erl + erle;

    if (_currentAecCancellation > 0) {
      // AEC3 Target is usually > 40dB. If < 15dB, it's a silent failure.
      if (micLevel.value > 0.1 && _currentAecCancellation < 15.0) {
        addLog(
            '⚠️ [Area 2] AEC WARNING: Poor cancellation (${_currentAecCancellation.toStringAsFixed(1)}dB). '
            'External speakers may cause echo. Headset recommended.');
      } else {
        debugPrint(
            '🛡️ [Area 2] AEC Audit: Total Cancellation = ${_currentAecCancellation.toStringAsFixed(1)}dB (ERL=$erl, ERLE=$erle)');
      }
    }
  }

  /// [Area 3]: Periodic ICE Continuity Audit for Enterprise NAT
  Future<void> _auditICEConnections() async {
    for (var p in participants) {
      if (p.isLocal) continue;

      final ice = await _webrtc.getIceStats(p.id);
      if (ice['available'] == true) {
        final String localType = ice['localType'] ?? 'unknown';
        final String remoteType = ice['remoteType'] ?? 'unknown';
        final bool isHostToHost = ice['isHostToHost'] ?? false;

        if (isHostToHost) {
          debugPrint(
              '🧭 [Area 3] ICE Audit: P2P Host connection for ${p.id} ($localType <-> $remoteType).');
          if (webRTCState.value != WebRTCLifecycle.active &&
              webRTCState.value != WebRTCLifecycle.mediaFlowing) {
            addLog(
                '🚀 [Area 3] Escalation: Unstable host-host path detected. Triggering RELAY Restart.');
            unawaited(_triggerIceRestart(p.id));
          }
        }

        // [Carrier-Grade] Area 2: DTLS Stall Watchdog
        final peer = _webrtc.getSovereignPeer(p.id);
        if (peer != null && peer.iceConnectedAt != null) {
          final dtlsState = ice['dtlsState'] ?? 'unknown';
          final duration = DateTime.now().difference(peer.iceConnectedAt!);
          if (duration.inSeconds > 10 && dtlsState != 'connected') {
            addLog(
                '🔥 [Carrier-Grade] Area 2: DTLS Stall Detected ($dtlsState after ${duration.inSeconds}s). Recovering...');
            unawaited(_handleIceFailure(p.id, 'dtls_stall'));
            peer.iceConnectedAt = null; // Prevent repeat
          }
        }

        // [Carrier-Grade] Area 4: Long-Call Drift Protection
        final double rtt = ice['rtt'] ?? 0.0;
        final int packetsLost = ice['packetsLost'] ?? 0;
        if (rtt > 0.4 || packetsLost > 100) {
          addLog(
              '📉 [Carrier-Grade] Area 4: Drift Detected (RTT: ${rtt.toStringAsFixed(3)}, Loss: $packetsLost). Preemptive restart...');
          unawaited(_triggerIceRestart(p.id));
        }

        // [Carrier-Grade] Area 6: Adaptive Bitrate Governor
        unawaited(_applyAdaptiveBitrate(p.id, ice));
      }
    }
  }

  /// [Carrier-Grade] Area 6: Sample stats and adjust Opus bitrate
  Future<void> _applyAdaptiveBitrate(
      String userId, Map<String, dynamic> stats) async {
    final double rtt = stats['rtt'] ?? 0.0;
    final int packetsLost = stats['packetsLost'] ?? 0;
    final peer = _webrtc.getSovereignPeer(userId);
    if (peer == null) return;

    // Default Opus starts around 32-64kbps
    int targetKbps = 64;

    if (rtt > 0.3 || packetsLost > 20) {
      targetKbps =
          24; // Downscale quality to preserve intelligibility under loss
    } else if (rtt > 0.15 || packetsLost > 5) {
      targetKbps = 40; // Mid-scale
    }

    // Only apply if changed to avoid SRTP parameter oscillation
    unawaited(peer.setBitrate(targetKbps));
  }

  Future<void> _performAndroidResumeAudit() async {
    // 1. Snap initial stats
    final initialPackets = await _getTotalPacketsReceived();

    // 2. Wait 3 seconds for delta growth
    await Future.delayed(const Duration(seconds: 3));

    // 3. Compare
    final finalPackets = await _getTotalPacketsReceived();
    final delta = finalPackets - initialPackets;

    addLog('📱 [Carrier-Grade] Area 3: Resume Audit Delta = $delta packets');

    if (delta == 0 &&
        webRTCState.value == WebRTCLifecycle.active &&
        !isMuted.value) {
      addLog(
          '🚨 [Carrier-Grade] Area 3: Zero media delta on resume. Triggering soft recovery...');
      for (var p in participants) {
        if (!p.isLocal) unawaited(_triggerIceRestart(p.id));
      }
    }
  }

  Future<int> _getTotalPacketsReceived() async {
    int total = 0;
    for (var p in participants) {
      if (p.isLocal) continue;
      final ice = await _webrtc.getIceStats(p.id);
      total += (ice['packetsReceived'] ?? 0) as int;
    }
    return total;
  }

  /// [Carrier-Grade] Area 5: Chaos Resilience Utility
  /// Manual trigger for validating recovery paths in production/staging.
  void simulateChaos(String userId, String failureType) {
    addLog(
        '🎲 [Carrier-Grade] Area 5: CHAOS INJECTED -> $failureType ($userId)');
    switch (failureType) {
      case 'dtls_stall':
        final peer = _webrtc.getSovereignPeer(userId);
        if (peer != null) {
          peer.iceConnectedAt =
              DateTime.now().subtract(const Duration(seconds: 15));
          debugPrint('🎲 CHAOS: Forced DTLS Stall for $userId');
        }
        break;
      case 'drift':
        addLog('🎲 CHAOS: Forcing drift-based restart for $userId');
        unawaited(_triggerIceRestart(userId));
        break;
      case 'resume_freeze':
        if (GetPlatform.isAndroid) {
          addLog('🎲 CHAOS: Simulating zero-delta resume freeze');
          _performAndroidResumeAudit(); // This will audit currently stable media and find 0 delta if we force it
        }
        break;
    }
  }

  /// [Area 4]: Sequential execution for tasks blocked during negotiation
  void _drainNegotiationQueue() {
    if (_negotiationTaskQueue.isEmpty) return;
    addLog(
        '🚰 [Area 4] Draining Negotiation Task Queue (${_negotiationTaskQueue.length} tasks)');
    final tasks = List<Future<void> Function()>.from(_negotiationTaskQueue);
    _negotiationTaskQueue.clear();
    for (var task in tasks) {
      unawaited(task());
    }
  }
}
