import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_user_repository.dart';
import 'package:talkmate_ai/data/repositories/supabase/supabase_user_repository.dart';

void main() {
  group('OP-04.21.1 Safe Profile Read-Path Adoption Tests', () {
    test('Maps online, busy, offline, and privacy-masked NULL presence safely',
        () {
      final onlineUser = SupabaseUserRepository.mapSafeProfileRow({
        'id': 'u1',
        'username': 'alice',
        'full_name': 'Alice Doe',
        'avatar_url': 'https://example.com/a.png',
        'avatar_revision': 3,
        'about': 'Hi',
        'is_online': true,
        'current_status': 'online',
        'last_offline_at': null,
      });
      expect(onlineUser.status, equals(UserStatus.online));
      expect(onlineUser.displayName, equals('Alice Doe'));
      expect(onlineUser.avatarRevision, equals(3));
      expect(onlineUser.lastSeen, isNull);

      final busyUser = SupabaseUserRepository.mapSafeProfileRow({
        'id': 'u2',
        'username': 'bob',
        'full_name': null,
        'avatar_url': null,
        'avatar_revision': 0,
        'about': null,
        'is_online': true,
        'current_status': 'busy',
        'last_offline_at': null,
      });
      expect(busyUser.status, equals(UserStatus.busy));
      expect(busyUser.displayName, equals('bob'));
      expect(busyUser.photoUrl, isNull);

      final offlineUser = SupabaseUserRepository.mapSafeProfileRow({
        'id': 'u3',
        'username': 'carol',
        'is_online': false,
        'current_status': null,
        'last_offline_at': '2026-12-13T10:00:00Z',
      });
      expect(offlineUser.status, equals(UserStatus.offline));
      expect(offlineUser.lastSeen, equals(DateTime.utc(2026, 12, 13, 10, 0)));

      final maskedUser = SupabaseUserRepository.mapSafeProfileRow({
        'id': 'u4',
        'username': 'dave',
        'is_online': null,
        'current_status': null,
        'last_offline_at': null,
      });
      expect(maskedUser.status, equals(UserStatus.offline));
      expect(maskedUser.lastSeen, isNull);
    });

    test('Preserves complete-profile fields when composed with base AppUser',
        () {
      final base = AppUser(
        id: 'u1',
        email: 'alice@example.com',
        displayName: 'Old Name',
        photoUrl: 'https://example.com/old.png',
        about: 'Old about',
        fcmTokens: const ['tok-1'],
        status: UserStatus.offline,
        createdAt: DateTime.utc(2026, 1, 1),
        privacyShowLastSeen: true,
        privacyShowProfilePhoto: false,
        privacyShowStatus: true,
        avatarRevision: 1,
      );

      final composed = SupabaseUserRepository.mapSafeProfileRow({
        'id': 'u1',
        'username': 'alice',
        'full_name': 'Alice Updated',
        'avatar_url': null, // privacy-masked photo
        'avatar_revision': 2,
        'about': 'New about',
        'is_online': true,
        'current_status': 'busy',
        'last_offline_at': null,
      }, base: base);

      expect(composed.email, equals('alice@example.com'));
      expect(composed.fcmTokens, equals(['tok-1']));
      expect(composed.privacyShowLastSeen, isTrue);
      expect(composed.privacyShowProfilePhoto, isFalse);
      expect(composed.photoUrl, isNull);
      expect(composed.status, equals(UserStatus.busy));
      expect(composed.avatarRevision, equals(2));
    });

    test('MockUserRepository.getSafeProfilesMap deduplicates and handles empty',
        () async {
      final repo = MockUserRepository.instance;
      await repo.upsertUser(AppUser(id: 'u-10', email: 'a@test.local', createdAt: DateTime.utc(2026, 1, 1)));
      await repo.upsertUser(AppUser(id: 'u-11', email: 'b@test.local', createdAt: DateTime.utc(2026, 1, 1)));

      expect(await repo.getSafeProfilesMap([]), isEmpty);
      final map = await repo.getSafeProfilesMap(['u-10', 'u-10', 'u-11', 'missing']);
      expect(map.keys, unorderedEquals(['u-10', 'u-11']));
    });
  });
}
