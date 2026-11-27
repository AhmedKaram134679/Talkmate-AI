import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

/// Lightweight, platform-agnostic representation of a WebRTC stats report used
/// so `IceDiagnosticsCollector` can be unit-tested deterministically without
/// native `flutter_webrtc` channels.
class IceStatsReportEntry {
  final String id;
  final String type;
  final Map<dynamic, dynamic> values;

  const IceStatsReportEntry({
    required this.id,
    required this.type,
    required this.values,
  });

  factory IceStatsReportEntry.fromWebRtc(webrtc.StatsReport report) {
    return IceStatsReportEntry(
      id: report.id,
      type: report.type,
      values: report.values,
    );
  }
}

/// Candidate counters tracked per PeerConnection generation.
class PeerIceCandidateCounters {
  final int localGenerated;
  final int remoteReceived;
  final int remoteApplied;
  final int remoteDeferred;
  final int remoteFailed;

  const PeerIceCandidateCounters({
    this.localGenerated = 0,
    this.remoteReceived = 0,
    this.remoteApplied = 0,
    this.remoteDeferred = 0,
    this.remoteFailed = 0,
  });
}

/// Parsed candidate-pair and RTP connectivity summary from `getStats()`.
///
/// Any metric not provided by the installed platform WebRTC implementation is
/// kept as `null` (rendered as `unavailable`), never fabricated as `0`.
class ParsedIceConnectivityStats {
  final int candidatePairCount;
  final String? pairState;
  final bool? nominated;
  final bool? selected;
  final String? localCandidateId;
  final String? remoteCandidateId;
  final String? localCandidateType;
  final String? localProtocol;
  final String? remoteCandidateType;
  final String? remoteProtocol;
  final int? requestsSent;
  final int? responsesReceived;
  final int? pairBytesSent;
  final int? pairBytesReceived;
  final int? outboundAudioBytesSent;
  final int? inboundAudioBytesReceived;

  const ParsedIceConnectivityStats({
    required this.candidatePairCount,
    this.pairState,
    this.nominated,
    this.selected,
    this.localCandidateId,
    this.remoteCandidateId,
    this.localCandidateType,
    this.localProtocol,
    this.remoteCandidateType,
    this.remoteProtocol,
    this.requestsSent,
    this.responsesReceived,
    this.pairBytesSent,
    this.pairBytesReceived,
    this.outboundAudioBytesSent,
    this.inboundAudioBytesReceived,
  });

  static const ParsedIceConnectivityStats unavailable =
      ParsedIceConnectivityStats(candidatePairCount: 0);
}

/// Snapshot metadata emitted by [IceDiagnosticsCollector.captureSnapshot].
class IceDiagnosticSnapshot {
  final String callId;
  final String peerId;
  final String role;
  final int peerGeneration;
  final String negotiationCid;
  final String pcIdentity;
  final bool pcActive;
  final String trigger;
  final String iceConnectionState;
  final String iceGatheringState;
  final String signalingState;
  final PeerIceCandidateCounters counters;
  final ParsedIceConnectivityStats stats;
  final String? statsError;
  final DateTime timestamp;

  const IceDiagnosticSnapshot({
    required this.callId,
    required this.peerId,
    required this.role,
    required this.peerGeneration,
    required this.negotiationCid,
    required this.pcIdentity,
    required this.pcActive,
    required this.trigger,
    required this.iceConnectionState,
    required this.iceGatheringState,
    required this.signalingState,
    required this.counters,
    required this.stats,
    this.statsError,
    required this.timestamp,
  });

  String toDiagLine() {
    String fmt(Object? v) => v == null ? 'unavailable' : '$v';
    final errPart = statsError != null ? ', statsError=$statsError' : '';
    return '[CALL_DIAG] WINDOWS_CALLEE_ICE_SNAPSHOT: '
        'callId=$callId, '
        'peer=$peerId, '
        'role=$role, '
        'gen=$peerGeneration, '
        'cid=$negotiationCid, '
        'pcId=$pcIdentity, '
        'pcActive=$pcActive, '
        'trigger=$trigger, '
        'ice=$iceConnectionState, '
        'gathering=$iceGatheringState, '
        'signaling=$signalingState, '
        'localGen=${counters.localGenerated}, '
        'remoteRecv=${counters.remoteReceived}, '
        'remoteApplied=${counters.remoteApplied}, '
        'remoteDeferred=${counters.remoteDeferred}, '
        'remoteFailed=${counters.remoteFailed}, '
        'pairs=${stats.candidatePairCount}, '
        'pairState=${fmt(stats.pairState)}, '
        'nominated=${fmt(stats.nominated)}, '
        'selected=${fmt(stats.selected)}, '
        'localCandId=${fmt(stats.localCandidateId)}, '
        'remoteCandId=${fmt(stats.remoteCandidateId)}, '
        'localCandType=${fmt(stats.localCandidateType)}, '
        'localProto=${fmt(stats.localProtocol)}, '
        'remoteCandType=${fmt(stats.remoteCandidateType)}, '
        'remoteProto=${fmt(stats.remoteProtocol)}, '
        'reqSent=${fmt(stats.requestsSent)}, '
        'respRecv=${fmt(stats.responsesReceived)}, '
        'pairBytesSent=${fmt(stats.pairBytesSent)}, '
        'pairBytesRecv=${fmt(stats.pairBytesReceived)}, '
        'outRtpBytes=${fmt(stats.outboundAudioBytesSent)}, '
        'inRtpBytes=${fmt(stats.inboundAudioBytesReceived)}'
        '$errPart, '
        'ts=${timestamp.toIso8601String()}';
  }
}

/// [PHASE 03.28] Production-safe, generation-scoped ICE diagnostics collector.
///
/// Design invariants:
/// - Never throws or interrupts calling if `getStats()` fails or omits fields.
/// - Represents missing/unsupported statistics as `unavailable` (never `0`).
/// - Strictly verifies `(callId, peerGeneration, pcIdentity)` before emitting
///   so a stale PeerConnection cannot publish stats attributed to a newer call.
class IceDiagnosticsCollector {
  final void Function(String line) _log;

  IceDiagnosticsCollector({
    void Function(String line)? diagLog,
  }) : _log = diagLog ?? CallDiagLogger.log;

  /// Parses `candidate-pair`, `local-candidate`, `remote-candidate`, and audio
  /// RTP stats safely without assuming all browser-standard fields exist.
  static ParsedIceConnectivityStats parseReports(
    List<IceStatsReportEntry> reports,
  ) {
    final pairs = <IceStatsReportEntry>[];
    final byId = <String, IceStatsReportEntry>{};
    int? outRtpBytes;
    int? inRtpBytes;

    for (final report in reports) {
      byId[report.id] = report;
      if (report.type == 'candidate-pair') {
        pairs.add(report);
      } else if (report.type == 'outbound-rtp' && _isAudioReport(report)) {
        final b = _parseInt(report.values['bytesSent']);
        if (b != null) outRtpBytes = (outRtpBytes ?? 0) + b;
      } else if (report.type == 'inbound-rtp' && _isAudioReport(report)) {
        final b = _parseInt(report.values['bytesReceived']);
        if (b != null) inRtpBytes = (inRtpBytes ?? 0) + b;
      }
    }

    IceStatsReportEntry? chosenPair;
    if (pairs.isNotEmpty) {
      chosenPair = pairs.firstWhere(
        (p) => p.values['selected'] == true,
        orElse: () => pairs.firstWhere(
          (p) => p.values['nominated'] == true,
          orElse: () => pairs.firstWhere(
            (p) => p.values['state']?.toString() == 'succeeded',
            orElse: () => pairs.firstWhere(
              (p) => p.values['state']?.toString() == 'in-progress',
              orElse: () => pairs.first,
            ),
          ),
        ),
      );
    }

    if (chosenPair == null) {
      return ParsedIceConnectivityStats(
        candidatePairCount: 0,
        outboundAudioBytesSent: outRtpBytes,
        inboundAudioBytesReceived: inRtpBytes,
      );
    }

    final pv = chosenPair.values;
    final localId = _parseNonEmptyString(pv['localCandidateId']);
    final remoteId = _parseNonEmptyString(pv['remoteCandidateId']);
    final localCand = localId != null ? byId[localId]?.values : null;
    final remoteCand = remoteId != null ? byId[remoteId]?.values : null;

    return ParsedIceConnectivityStats(
      candidatePairCount: pairs.length,
      pairState: _parseNonEmptyString(pv['state']),
      nominated: _parseBool(pv['nominated']),
      selected: _parseBool(pv['selected']),
      localCandidateId: localId,
      remoteCandidateId: remoteId,
      localCandidateType: _parseNonEmptyString(localCand?['candidateType']),
      localProtocol: _parseNonEmptyString(localCand?['protocol']),
      remoteCandidateType: _parseNonEmptyString(remoteCand?['candidateType']),
      remoteProtocol: _parseNonEmptyString(remoteCand?['protocol']),
      requestsSent: _parseInt(pv['requestsSent']),
      responsesReceived: _parseInt(pv['responsesReceived']),
      pairBytesSent: _parseInt(pv['bytesSent']),
      pairBytesReceived: _parseInt(pv['bytesReceived']),
      outboundAudioBytesSent: outRtpBytes,
      inboundAudioBytesReceived: inRtpBytes,
    );
  }

  /// Captures and logs one structured ICE diagnostic snapshot if and only if
  /// the PeerConnection still matches the active `(callId, peerGeneration, pcIdentity)`.
  ///
  /// Returns `null` without logging if the PeerConnection became stale.
  Future<IceDiagnosticSnapshot?> captureSnapshot({
    required String callId,
    required String peerId,
    required String role,
    required int peerGeneration,
    required String? negotiationCid,
    required String pcIdentity,
    required bool pcActive,
    required String trigger,
    required String? iceConnectionState,
    required String? iceGatheringState,
    required String? signalingState,
    required PeerIceCandidateCounters counters,
    required bool Function() isStillCurrentPeer,
    required Future<List<IceStatsReportEntry>> Function() fetchStats,
  }) async {
    if (callId.isEmpty || peerGeneration <= 0 || !isStillCurrentPeer()) {
      return null;
    }

    ParsedIceConnectivityStats parsedStats =
        ParsedIceConnectivityStats.unavailable;
    String? statsError;

    try {
      final reports = await fetchStats();
      if (!isStillCurrentPeer()) {
        return null;
      }
      parsedStats = parseReports(reports);
    } catch (e) {
      if (!isStillCurrentPeer()) {
        return null;
      }
      statsError = e.runtimeType.toString();
    }

    final snapshot = IceDiagnosticSnapshot(
      callId: callId,
      peerId: peerId,
      role: role,
      peerGeneration: peerGeneration,
      negotiationCid:
          (negotiationCid != null && negotiationCid.isNotEmpty)
              ? negotiationCid
              : 'none',
      pcIdentity: pcIdentity,
      pcActive: pcActive,
      trigger: trigger,
      iceConnectionState: _normalizeState(iceConnectionState),
      iceGatheringState: _normalizeState(iceGatheringState),
      signalingState: _normalizeState(signalingState),
      counters: counters,
      stats: parsedStats,
      statsError: statsError,
      timestamp: DateTime.now(),
    );

    _log(snapshot.toDiagLine());
    return snapshot;
  }

  static bool _isAudioReport(IceStatsReportEntry report) {
    final kind = report.values['kind']?.toString().toLowerCase() ??
        report.values['mediaType']?.toString().toLowerCase();
    return kind == 'audio';
  }

  static String _normalizeState(String? raw) {
    if (raw == null || raw.trim().isEmpty) return 'unavailable';
    return raw.trim();
  }

  static String? _parseNonEmptyString(Object? value) {
    if (value == null) return null;
    final s = value.toString().trim();
    return s.isEmpty ? null : s;
  }

  static int? _parseInt(Object? value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString());
  }

  static bool? _parseBool(Object? value) {
    if (value == null) return null;
    if (value is bool) return value;
    final s = value.toString().toLowerCase();
    if (s == 'true') return true;
    if (s == 'false') return false;
    return null;
  }
}
