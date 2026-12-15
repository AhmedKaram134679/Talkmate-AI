import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/supabase/supabase_user_repository.dart';

void main() {
  group('OP-19 Transaction 2 Client Compatibility Remediation Tests', () {
    const protectedColumns = <String>{
      'email',
      'fcm_token',
      'fcm_tokens',
      'status',
      'last_seen',
      'created_at',
      'avatar_revision',
      'is_online',
      'platform',
    };

    const allowedInsertColumns = <String>{
      'id',
      'username',
      'full_name',
      'about',
      'avatar_url',
      'privacy_show_last_seen',
      'privacy_show_profile_photo',
      'privacy_show_status',
      'allow_email_discovery',
      'updated_at',
    };

    const allowedUpdateColumns = <String>{
      'username',
      'full_name',
      'about',
      'avatar_url',
      'privacy_show_last_seen',
      'privacy_show_profile_photo',
      'privacy_show_status',
      'allow_email_discovery',
      'updated_at',
    };

    final sampleUser = AppUser(
      id: '11111111-1111-4111-8111-111111111101',
      email: 'qa-a@staging.local',
      displayName: 'QA User A',
      photoUrl: 'https://example.com/a.png',
      about: 'Testing Transaction 2',
      fcmTokens: const ['token-secret-1'],
      status: UserStatus.online,
      lastSeen: DateTime.utc(2026, 12, 15, 8, 0),
      createdAt: DateTime.utc(2026, 1, 1),
      privacyShowLastSeen: true,
      privacyShowProfilePhoto: false,
      privacyShowStatus: true,
      avatarRevision: 7,
    );

    test('R-01: buildSafeInsertPayload contains ONLY Transaction 2 allowlisted INSERT columns', () {
      final payload = SupabaseUserRepository.buildSafeInsertPayload(sampleUser);

      expect(payload['id'], sampleUser.id);
      expect(payload['username'], 'QA User A');
      expect(payload['avatar_url'], 'https://example.com/a.png');
      expect(payload['about'], 'Testing Transaction 2');
      expect(payload['privacy_show_profile_photo'], false);

      for (final col in protectedColumns) {
        expect(payload.containsKey(col), isFalse,
            reason: 'Protected column "$col" must NEVER be in INSERT payload');
      }
      for (final key in payload.keys) {
        expect(allowedInsertColumns.contains(key), isTrue,
            reason: 'Unexpected INSERT column "$key"');
      }
    });

    test('R-01: buildSafeUpdatePayload excludes id and all protected columns', () {
      final payload = SupabaseUserRepository.buildSafeUpdatePayload(sampleUser);

      expect(payload.containsKey('id'), isFalse,
          reason: 'id must NEVER be in UPDATE payload');
      for (final col in protectedColumns) {
        expect(payload.containsKey(col), isFalse,
            reason: 'Protected column "$col" must NEVER be in UPDATE payload');
      }
      for (final key in payload.keys) {
        expect(allowedUpdateColumns.contains(key), isTrue,
            reason: 'Unexpected UPDATE column "$key"');
      }
    });

    test('R-01 & R-02: SupabaseUserRepository does not call upsert(user.toJson()) or direct profiles.status/last_seen update', () {
      final src = File('lib/data/repositories/supabase/supabase_user_repository.dart')
          .readAsStringSync();

      expect(src.contains('.upsert(user.toJson())'), isFalse);
      expect(src.contains("'status': status.name"), isFalse);
      expect(src.contains("'last_seen': lastSeen"), isFalse);
    });
  });
}
