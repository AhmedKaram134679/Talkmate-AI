import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/data/models/device_model.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/utils/device_identity.dart';

class SupabaseUserRepository implements IUserRepository {
  SupabaseUserRepository();

  final SupabaseClient _client = Supabase.instance.client;

  // [Stage R22.5]: Resilience Helper
  Future<T> _retry<T>(Future<T> Function() action,
      {int maxAttempts = 3}) async {
    int attempts = 0;
    while (true) {
      try {
        attempts++;
        return await action();
      } catch (e) {
        if (attempts >= maxAttempts) rethrow;
        final bool isConnError = e.toString().contains('Connection closed') ||
            e.toString().contains('Connection terminated') ||
            e.toString().contains('Connection reset') ||
            e.toString().contains('SocketException');
        if (!isConnError) rethrow;

        debugPrint(
            '⚠️ SupabaseUserRepo: Retrying request (Attempt $attempts/$maxAttempts) due to: $e');
        await Future.delayed(Duration(seconds: 1 * attempts));
      }
    }
  }

  /// [OP-19 / R-01] Allowlisted columns permitted by Transaction 2 INSERT policy.
  /// Never includes protected columns (`fcm_token`, `fcm_tokens`, `status`,
  /// `last_seen`, `created_at`, `avatar_revision`).
  static Map<String, dynamic> buildSafeInsertPayload(AppUser user) {
    return {
      'id': user.id,
      'username': user.displayName,
      'avatar_url': user.photoUrl,
      'about': user.about,
      'privacy_show_last_seen': user.privacyShowLastSeen,
      'privacy_show_profile_photo': user.privacyShowProfilePhoto,
      'privacy_show_status': user.privacyShowStatus,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };
  }

  /// [OP-19 / R-01] Allowlisted columns permitted by Transaction 2 UPDATE policy.
  /// Excludes `id`, `email`, `created_at`, `fcm_token`, `fcm_tokens`, `status`,
  /// `last_seen`, `platform`, `is_online`, and `avatar_revision`.
  static Map<String, dynamic> buildSafeUpdatePayload(AppUser user) {
    return {
      'username': user.displayName,
      'avatar_url': user.photoUrl,
      'about': user.about,
      'privacy_show_last_seen': user.privacyShowLastSeen,
      'privacy_show_profile_photo': user.privacyShowProfilePhoto,
      'privacy_show_status': user.privacyShowStatus,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };
  }

  @override
  Future<void> upsertUser(AppUser user) async {
    final currentAuthUser = _client.auth.currentUser;
    if (currentAuthUser == null || currentAuthUser.id != user.id) {
      throw StateError('Unauthorized: Cannot upsert profile of another user.');
    }

    await _retry(() async {
      // [OP-19 / R-01] Check own-row existence first so INSERT vs UPDATE uses
      // strictly allowlisted column sets and conflict paths can never attempt
      // to update protected columns (`id`, `email`, `fcm_tokens`, `status`,
      // `last_seen`, `created_at`, `avatar_revision`).
      final existing = await _client
          .from('profiles')
          .select('id')
          .eq('id', user.id)
          .maybeSingle()
          .timeout(const Duration(seconds: 10));

      if (existing == null) {
        await _client
            .from('profiles')
            .insert(buildSafeInsertPayload(user))
            .timeout(const Duration(seconds: 15));
      } else {
        await _client
            .from('profiles')
            .update(buildSafeUpdatePayload(user))
            .eq('id', user.id)
            .timeout(const Duration(seconds: 15));
      }
    });
  }

  @override
  Future<AppUser?> getById(String userId) async {
    AppUser? completeProfile;
    int attempts = 0;
    while (attempts < 3) {
      try {
        final response = await _client
            .from('profiles')
            .select()
            .eq('id', userId)
            .maybeSingle()
            .timeout(const Duration(seconds: 10));

        if (response != null) {
          completeProfile = AppUser.fromJson(response);
        }
        break;
      } catch (e) {
        attempts++;
        debugPrint(
            'SupabaseUserRepository: getById error (Attempt $attempts): $e');
        if (attempts >= 3) break;
        await Future.delayed(Duration(seconds: 2 * attempts));
      }
    }

    // [OP-04.21.1] Overlay protected Presence fields from `get_safe_profiles` RPC
    // while preserving complete-profile fields when available, or falling back to
    // the safe RPC if direct `profiles` read is restricted by RLS.
    try {
      final safeRows = await getSafeProfiles([userId]);
      if (safeRows.isNotEmpty) {
        return mapSafeProfileRow(safeRows.first, base: completeProfile);
      }
    } catch (e) {
      debugPrint('SupabaseUserRepository: getSafeProfiles overlay failed: $e');
    }

    return completeProfile;
  }

  @override
  Future<Map<String, AppUser>> getSafeProfilesMap(List<String> userIds) async {
    final uniqueIds = userIds.where((id) => id.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) return {};
    final rows = await getSafeProfiles(uniqueIds);
    final result = <String, AppUser>{};
    for (final row in rows) {
      final id = row['id']?.toString();
      if (id != null && id.isNotEmpty) {
        result[id] = mapSafeProfileRow(row);
      }
    }
    return result;
  }

  /// Maps a single `get_safe_profiles` RPC row into [AppUser], preserving
  /// complete-profile fields from [base] when provided and preserving privacy-masked
  /// NULL presence fields without fabricating online/offline status.
  static AppUser mapSafeProfileRow(
    Map<String, dynamic> row, {
    AppUser? base,
  }) {
    final isOnline = row['is_online'] as bool?;
    final currentStatus = row['current_status']?.toString();
    final lastOfflineRaw = row['last_offline_at']?.toString();
    final DateTime? lastOfflineAt =
        lastOfflineRaw != null ? DateTime.tryParse(lastOfflineRaw) : null;

    UserStatus mappedStatus;
    if (isOnline == true) {
      mappedStatus =
          currentStatus == 'busy' ? UserStatus.busy : UserStatus.online;
    } else if (isOnline == false) {
      mappedStatus = UserStatus.offline;
    } else {
      // Privacy-masked NULL: preserve offline/masked neutral state without fabricating online.
      mappedStatus = UserStatus.offline;
    }

    final displayName = (row['full_name']?.toString().trim().isNotEmpty == true)
        ? row['full_name'].toString()
        : (row['username']?.toString() ?? base?.displayName);

    final avatarRevRaw = row['avatar_revision'];
    final avatarRev = avatarRevRaw is int
        ? avatarRevRaw
        : int.tryParse(avatarRevRaw?.toString() ?? '');

    if (base != null) {
      return AppUser(
        id: base.id,
        email: base.email,
        displayName: displayName ?? base.displayName,
        photoUrl: row.containsKey('avatar_url')
            ? row['avatar_url']?.toString()
            : base.photoUrl,
        about: row['about']?.toString() ?? base.about,
        fcmTokens: base.fcmTokens,
        status: mappedStatus,
        lastSeen: lastOfflineAt,
        createdAt: base.createdAt,
        privacyShowLastSeen: base.privacyShowLastSeen,
        privacyShowProfilePhoto: base.privacyShowProfilePhoto,
        privacyShowStatus: base.privacyShowStatus,
        avatarRevision: avatarRev ?? base.avatarRevision,
      );
    }

    return AppUser(
      id: row['id']?.toString() ?? '',
      email: '',
      displayName: displayName,
      photoUrl: row['avatar_url']?.toString(),
      about: row['about']?.toString(),
      status: mappedStatus,
      lastSeen: lastOfflineAt,
      createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      avatarRevision: avatarRev ?? 0,
    );
  }

  @override
  Stream<AppUser?> watchById(String userId) {
    return _client
        .from('profiles')
        .stream(primaryKey: ['id'])
        .eq('id', userId)
        .asyncMap((data) async {
          final base = data.isNotEmpty ? AppUser.fromJson(data.first) : null;
          try {
            final safeRows = await getSafeProfiles([userId]);
            if (safeRows.isNotEmpty) {
              return mapSafeProfileRow(safeRows.first, base: base);
            }
          } catch (_) {}
          return base;
        });
  }

  /// [OP-04.20] Safe batched profile + presence read via deployed `get_safe_profiles` RPC.
  /// Returns exact columns: id, username, full_name, avatar_url, avatar_revision,
  /// about, is_online, current_status, last_offline_at.
  Future<List<Map<String, dynamic>>> getSafeProfiles(
      List<String> userIds) async {
    if (userIds.isEmpty) return [];
    final results = <Map<String, dynamic>>[];
    const batchSize = 100;
    for (var i = 0; i < userIds.length; i += batchSize) {
      final batch = userIds.sublist(
        i,
        i + batchSize > userIds.length ? userIds.length : i + batchSize,
      );
      final response = await _client.rpc(
        'get_safe_profiles',
        params: {'p_user_ids': batch},
      ).timeout(const Duration(seconds: 10));
      if (response is List) {
        results.addAll(response.cast<Map<String, dynamic>>());
      }
    }
    return results;
  }

  @override
  Future<void> updateStatus(String userId, UserStatus status,
      {DateTime? lastSeen}) async {
    // [OP-19 / R-02] Direct writes to `profiles.status` and `profiles.last_seen`
    // are prohibited under Transaction 2. Presence state is owned exclusively
    // by the database-backed PresenceService RPC lifecycle (`start_presence_session`,
    // `heartbeat_presence_session`, `end_presence_session`).
    debugPrint(
      'ℹ️ SupabaseUserRepository.updateStatus($status) ignored: '
      'direct profiles.status/last_seen writes are retired in favor of PresenceService RPCs.',
    );
  }

  @override
  Future<List<AppUser>> searchByNameOrEmail(String query,
      {int limit = 20, List<String>? userIds}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return [];

    // Sanitize query to prevent PostgREST filter syntax injection (commas, parens, backslashes)
    final sanitized = trimmed.replaceAll(RegExp(r'[,().\\]'), '').trim();
    if (sanitized.isEmpty) return [];

    // [SEC-04 Hardening]: Strictly use secure search_users RPC to prevent full table scraping.
    // Unsafe direct profiles.select() fallback has been completely removed to preserve privacy controls.
    try {
      final rpcRes = await _client.rpc('search_users', params: {
        'p_query': sanitized,
        'p_limit': limit,
      });
      if (rpcRes != null && rpcRes is List) {
        var users = rpcRes
            .map((map) => AppUser.fromJson(map as Map<String, dynamic>))
            .toList();
        if (userIds != null && userIds.isNotEmpty) {
          users = users.where((u) => userIds.contains(u.id)).toList();
        }
        return users;
      }
      return [];
    } catch (e) {
      debugPrint(
          '⚠️ SupabaseUserRepo: search_users RPC error (type: ${e.runtimeType})');
      return [];
    }
  }

  @override
  Future<void> updatePrivacy(
    String userId, {
    bool? showLastSeen,
    bool? showProfilePhoto,
    bool? showStatus,
  }) async {
    await _retry(() async {
      final Map<String, dynamic> data = {};
      if (showLastSeen != null) data['privacy_show_last_seen'] = showLastSeen;
      if (showProfilePhoto != null) {
        data['privacy_show_profile_photo'] = showProfilePhoto;
      }
      if (showStatus != null) data['privacy_show_status'] = showStatus;

      if (data.isNotEmpty) {
        await _client.from('profiles').update(data).eq('id', userId);
      }
    });
  }

  @override
  Future<void> updateProfile(
    String userId, {
    String? displayName,
    String? about,
    String? photoUrl,
  }) async {
    final currentAuthUser = _client.auth.currentUser;
    if (currentAuthUser == null || currentAuthUser.id != userId) {
      throw StateError('Unauthorized: Cannot update profile of another user.');
    }

    await _retry(() async {
      // 1. If photoUrl is supplied, enforce atomic server revision RPC
      if (photoUrl != null && photoUrl.trim().isNotEmpty) {
        await _client.rpc('update_profile_avatar_atomic', params: {
          'p_user_id': userId,
          'p_photo_url': photoUrl.trim(),
        }).timeout(const Duration(seconds: 15));
      }

      // 2. Update ordinary text fields if present
      final Map<String, dynamic> data = {};
      if (displayName != null) data['username'] = displayName.trim();
      if (about != null) data['about'] = about.trim();

      if (data.isNotEmpty) {
        await _client
            .from('profiles')
            .update(data)
            .eq('id', userId)
            .timeout(const Duration(seconds: 15));
      }
    });
  }

  @override
  Future<void> addFcmToken(String userId, String token,
      {String? deviceId,
      String? platform,
      DateTime? lastUpdate,
      Map<String, dynamic>? webPushSubscription}) async {
    await _retry(() async {
      if (userId.isEmpty) {
        debugPrint('⚠️ addFcmToken called with empty userId, skipping RPC.');
        return;
      }
      debugPrint('✅ Calling RPC register_device_token via Retry Guard:');

      await _client.rpc('register_device_token', params: {
        'p_user_id': userId,
        'p_fcm_token': token,
        'p_device_id': deviceId ?? 'unknown',
        'p_platform': platform ?? (kIsWeb ? 'web' : Platform.operatingSystem),
        'p_web_push_subscription': webPushSubscription,
      });

      debugPrint('FCM token registered via RPC for $userId');
    });
  }

  @override
  Future<void> updateWebPushSubscription(String userId, String subscriptionJson,
      {String? deviceId}) async {
    await _retry(() async {
      Map<String, dynamic> sub = {};
      try {
        final decodedStr = Uri.decodeFull(subscriptionJson);
        final parsed = jsonDecode(
            decodedStr.startsWith('{') ? decodedStr : subscriptionJson);
        if (parsed is Map) {
          sub = Map<String, dynamic>.from(parsed);
        }
      } catch (e) {
        debugPrint(
            'SupabaseUserRepository: failed to parse web push subscription JSON ($e)');
        sub = {'raw': subscriptionJson};
      }

      await _client.from('user_devices').upsert({
        'user_id': userId,
        'device_id': deviceId ?? 'web-unknown',
        'web_push_subscription': sub,
        'platform': 'web',
        'is_active': true,
        'updated_at': DateTime.now().toIso8601String(),
      }, onConflict: 'user_id, device_id');
      debugPrint('Web Push subscription saved for $userId');
    });
  }

  @override
  Future<void> updateDevicePresence(String userId, String deviceId,
      {bool? isOnline, String? appState}) async {
    await _retry(() async {
      final Map<String, dynamic> data = {
        'last_active_at': DateTime.now().toIso8601String(),
      };
      if (isOnline != null) data['is_online'] = isOnline;
      if (appState != null) data['app_state'] = appState;

      await _client
          .from('user_devices')
          .update(data)
          .match({'user_id': userId, 'device_id': deviceId});
    });
  }

  @override
  Future<List<DeviceModel>> getUserDevices(String userId) async {
    try {
      final currentDeviceId = await DeviceIdentity.getId();
      final response = await _client
          .from('user_devices')
          .select()
          .eq('user_id', userId)
          .eq('is_active', true)
          .order('last_active_at', ascending: false);

      return (response as List)
          .map((data) =>
              DeviceModel.fromJson(data, currentDeviceId: currentDeviceId))
          .toList();
    } catch (e) {
      debugPrint('getUserDevices failed: $e');
      return [];
    }
  }

  @override
  Future<void> revokeDevice(String userId, String deviceId) async {
    try {
      await _client
          .from('user_devices')
          .delete()
          .match({'user_id': userId, 'device_id': deviceId});
    } catch (e) {
      debugPrint('revokeDevice failed: $e');
      rethrow;
    }
  }

  @override
  Future<void> revokeAllOtherDevices(
      String userId, String currentDeviceId) async {
    try {
      await _client
          .from('user_devices')
          .delete()
          .match({'user_id': userId}).neq('device_id', currentDeviceId);
    } catch (e) {
      debugPrint('revokeAllOtherDevices failed: $e');
      rethrow;
    }
  }
}
