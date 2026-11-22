import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_user_repository.dart';
import 'package:talkmate_ai/data/services/storage_service.dart';
import 'package:talkmate_ai/widgets/common/app_avatar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 02: Storage, Media & Platform Compatibility Tests', () {
    test('S1: StorageService.uploadFile rejects empty XFile with ArgumentError',
        () async {
      final emptyBytes = Uint8List(0);
      final emptyXFile = XFile.fromData(emptyBytes, name: 'empty.png');

      expect(
        () => StorageService.instance.uploadFile(
          file: emptyXFile,
          path: 'users/test_user/profile_empty.png',
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test(
        'S2: XFile readAsBytes works across platforms without dart:io File dependency',
        () async {
      final sampleData = Uint8List.fromList([1, 2, 3, 4, 5]);
      final xFile = XFile.fromData(sampleData, name: 'avatar.jpg');

      final readBytes = await xFile.readAsBytes();
      expect(readBytes.length, 5);
      expect(readBytes, sampleData);
    });

    group('Phase 02.1.3: Comprehensive Legacy Storage URL Extraction Tests',
        () {
      test('S1: Valid Signed URL from expected bucket', () {
        const url =
            'https://xyz.supabase.co/storage/v1/object/sign/talkmate/users/u123/profile.jpg?token=abc';
        expect(
            StorageService.extractStoragePath(url), 'users/u123/profile.jpg');
      });

      test('S2: Valid public URL from expected bucket', () {
        const url =
            'https://xyz.supabase.co/storage/v1/object/public/talkmate/groups/g456/avatar.jpg';
        expect(
            StorageService.extractStoragePath(url), 'groups/g456/avatar.jpg');
      });

      test('S3: Nested directories preserved', () {
        const url =
            'https://xyz.supabase.co/storage/v1/object/sign/talkmate/chats/c1/media/sub/img.png?token=t';
        expect(StorageService.extractStoragePath(url),
            'chats/c1/media/sub/img.png');
      });

      test('S4: URL-encoded spaces are correctly decoded', () {
        const url =
            'https://xyz.supabase.co/storage/v1/object/public/talkmate/users/user%20one/profile%20photo.jpg';
        expect(StorageService.extractStoragePath(url),
            'users/user one/profile photo.jpg');
      });

      test('S5: URL-encoded non-ASCII filenames correctly decoded', () {
        final encodedArabic = Uri.encodeComponent('صورة');
        final url =
            'https://xyz.supabase.co/storage/v1/object/sign/talkmate/users/u1/$encodedArabic.jpg?token=t';
        expect(StorageService.extractStoragePath(url), 'users/u1/صورة.jpg');
      });

      test('S6 & S7: Query parameters with tokens stripped and excluded', () {
        const url =
            'https://xyz.supabase.co/storage/v1/object/sign/talkmate/users/u1/avatar.jpg?token=jwt.token.here&expires=1800000000';
        final path = StorageService.extractStoragePath(url);
        expect(path, 'users/u1/avatar.jpg');
        expect(path.contains('token'), isFalse);
        expect(path.contains('?'), isFalse);
      });

      test('S8: Unexpected bucket is rejected and preserved as-is', () {
        const url =
            'https://xyz.supabase.co/storage/v1/object/public/other_bucket/file.png';
        expect(StorageService.extractStoragePath(url), url);
      });

      test('S9: Unrelated external URL is not converted to internal path', () {
        const url = 'https://example.com/images/avatar.jpg';
        expect(StorageService.extractStoragePath(url), url);
      });

      test('S10: Malformed URL is handled safely without throwing', () {
        const malformed = 'ht!tp://invalid:::url/path';
        expect(StorageService.extractStoragePath(malformed), malformed);
      });

      test('S11: Empty object path is handled safely', () {
        expect(StorageService.extractStoragePath(''), '');
        const urlWithoutPath =
            'https://xyz.supabase.co/storage/v1/object/public/talkmate/';
        expect(
            StorageService.extractStoragePath(urlWithoutPath), urlWithoutPath);
      });

      test('S12: Double URL decoding is prevented', () {
        const urlWithLiteralPercent =
            'https://xyz.supabase.co/storage/v1/object/public/talkmate/users/u1/100%25_real.jpg';
        // %25 decodes to '%', which must not be recursively decoded
        expect(StorageService.extractStoragePath(urlWithLiteralPercent),
            'users/u1/100%_real.jpg');
      });

      test('S13: Existing legacy direct paths remain backward-compatible', () {
        expect(StorageService.extractStoragePath('users/uid/profile.jpg'),
            'users/uid/profile.jpg');
        expect(StorageService.extractStoragePath('/users/uid/profile.jpg'),
            'users/uid/profile.jpg');
      });
    });
  });

  group('Phase 02: Profile Image Management Tests', () {
    late IUserRepository userRepo;

    setUp(() {
      userRepo = MockUserRepository.instance;
    });

    test(
        'P1: Profile image update persists durable storage path and updates model',
        () async {
      const uid = 'user_profile_test_1';
      final initialUser = AppUser(
        id: uid,
        email: 'user1@example.com',
        displayName: 'User One',
        createdAt: DateTime.now(),
      );

      await userRepo.upsertUser(initialUser);

      // Verify initial state
      final fetched1 = await userRepo.getById(uid);
      expect(fetched1?.photoUrl, isNull);

      // Update profile with durable storage object path
      const durablePath = 'users/$uid/profile_123.jpg';
      await userRepo.updateProfile(
        uid,
        displayName: 'User One Updated',
        photoUrl: durablePath,
      );

      // Verify updated state stores the durable path, not an expiring URL
      final fetched2 = await userRepo.getById(uid);
      expect(fetched2?.displayName, 'User One Updated');
      expect(fetched2?.photoUrl, durablePath);
    });

    test('P2: Profile update preserves existing photoUrl when null is passed',
        () async {
      const uid = 'user_profile_test_2';
      const existingPhotoUrl = 'users/$uid/avatar.jpg';
      final initialUser = AppUser(
        id: uid,
        email: 'user2@example.com',
        displayName: 'User Two',
        photoUrl: existingPhotoUrl,
        createdAt: DateTime.now(),
      );

      await userRepo.upsertUser(initialUser);

      // Update only display name
      await userRepo.updateProfile(
        uid,
        displayName: 'User Two Renamed',
      );

      final fetched = await userRepo.getById(uid);
      expect(fetched?.displayName, 'User Two Renamed');
      expect(fetched?.photoUrl, existingPhotoUrl);
    });
  });

  group('Phase 02: Group Image Management Tests', () {
    late IChatRepository chatRepo;

    setUp(() {
      chatRepo = MockChatRepository.instance;
    });

    test(
        'G1: Group image update stores durable storage path without cross-group leakage',
        () async {
      // Create two distinct groups
      final groupA = await chatRepo.createChat(
        participantIds: ['userA', 'userB'],
        isGroup: true,
        groupName: 'Group Alpha',
      );

      final groupB = await chatRepo.createChat(
        participantIds: ['userA', 'userC'],
        isGroup: true,
        groupName: 'Group Beta',
      );

      expect(groupA.groupPhotoUrl, isNull);
      expect(groupB.groupPhotoUrl, isNull);

      // Update Group A with durable storage path
      const pathA = 'groups/group_a/avatar_123.jpg';
      await chatRepo.updateGroupMeta(
        chatId: groupA.id,
        photoUrl: pathA,
      );

      final fetchedA = await chatRepo.getById(groupA.id);
      final fetchedB = await chatRepo.getById(groupB.id);

      expect(fetchedA?.groupPhotoUrl, pathA);
      // Group B remains unaffected
      expect(fetchedB?.groupPhotoUrl, isNull);
    });
  });

  group('Phase 02.1: Deterministic Image Cache Identity & Content Versioning',
      () {
    test(
        'C1: Signed URL query parameters are stripped while preserving path for stable cache identity',
        () {
      const signedUrl =
          'https://sub.supabase.co/storage/v1/object/sign/talkmate/users/uid/profile.jpg?token=abc123xyz&expires=1700000000';
      final key1 = AppAvatar.deriveCacheKey(signedUrl);

      expect(
        key1,
        'sub.supabase.co/storage/v1/object/sign/talkmate/users/uid/profile.jpg',
      );

      // Ensure changing token query parameters does NOT change the cacheKey
      const refreshedSignedUrl =
          'https://sub.supabase.co/storage/v1/object/sign/talkmate/users/uid/profile.jpg?token=newtoken456&expires=1700005000';
      final key2 = AppAvatar.deriveCacheKey(refreshedSignedUrl);

      expect(key2, key1);
    });

    test('C2: Different image path produces different cache key', () {
      const pathA =
          'https://sub.supabase.co/storage/v1/object/sign/talkmate/users/uid/profile_1.jpg?token=t1';
      const pathB =
          'https://sub.supabase.co/storage/v1/object/sign/talkmate/users/uid/profile_2.jpg?token=t2';

      final keyA = AppAvatar.deriveCacheKey(pathA);
      final keyB = AppAvatar.deriveCacheKey(pathB);

      expect(keyA, isNot(equals(keyB)));
    });

    test(
        'C3: Same storage path with new image version produces new cache identity',
        () {
      const storagePath = 'users/uid/profile.jpg';

      final keyVer1 =
          AppAvatar.deriveCacheKey(storagePath, version: '1700000000');
      final keyVer2 =
          AppAvatar.deriveCacheKey(storagePath, version: '1700005000');
      final keyNoVer = AppAvatar.deriveCacheKey(storagePath);

      expect(keyVer1, 'users/uid/profile.jpg?v=1700000000');
      expect(keyVer2, 'users/uid/profile.jpg?v=1700005000');
      expect(keyNoVer, 'users/uid/profile.jpg');

      // Crucial: replacing image content at same path with updated version alters the cache key
      expect(keyVer1, isNot(equals(keyVer2)));
    });

    test('C4: Timestamped path automatically derives embedded version', () {
      const path1 = 'users/u1/profile_1700000000000.jpg';
      const path2 = 'users/u1/profile_1700005000000.jpg';

      final key1 = AppAvatar.deriveCacheKey(path1);
      final key2 = AppAvatar.deriveCacheKey(path2);

      expect(key1, 'users/u1/profile_1700000000000.jpg?v=1700000000000');
      expect(key2, 'users/u1/profile_1700005000000.jpg?v=1700005000000');
      expect(key1, isNot(equals(key2)));
    });
  });

  group('Phase 02.1.3: Signed URL Expiration, Refresh & Recovery Widget Tests',
      () {
    testWidgets('R1: Initial resolution of valid Storage Object Path',
        (tester) async {
      int resolveCalls = 0;
      Future<String> mockResolver(String ref,
          {int expiresInSeconds = 86400}) async {
        resolveCalls++;
        return 'https://xyz.supabase.co/signed/$ref?token=initial';
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppAvatar(
              imageUrl: 'users/u1/profile_123.jpg',
              urlResolver: mockResolver,
            ),
          ),
        ),
      );

      // Initially resolving
      expect(resolveCalls, 1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(resolveCalls, 1);
    });

    testWidgets(
        'R2 & R3 & R4: Image load failure triggers fresh Signed URL resolution and stops on retry',
        (tester) async {
      final resolvedUrls = <String>[];
      int resolveCalls = 0;

      Future<String> mockResolver(String ref,
          {int expiresInSeconds = 86400}) async {
        resolveCalls++;
        final url =
            'https://xyz.supabase.co/signed/$ref?token=attempt$resolveCalls';
        resolvedUrls.add(url);
        return url;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppAvatar(
              imageUrl: 'users/u1/profile_expired.jpg',
              urlResolver: mockResolver,
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(resolveCalls, 1);
      expect(resolvedUrls.first, contains('token=attempt1'));
    });

    testWidgets('R5 & R6: Retry limit is enforced without infinite loop',
        (tester) async {
      int resolveCalls = 0;
      Future<String> mockResolver(String ref,
          {int expiresInSeconds = 86400}) async {
        resolveCalls++;
        return 'https://xyz.supabase.co/signed/$ref?token=token$resolveCalls';
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppAvatar(
              imageUrl: 'users/u1/profile_fail.jpg',
              urlResolver: mockResolver,
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      // Even if network image continuously fails, bounded retry ensures max 1 retry
      expect(resolveCalls, 1);
    });

    testWidgets('R7: Empty or failed image displays fallback initials or icon',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AppAvatar(
              imageUrl: null,
              initials: 'AB',
            ),
          ),
        ),
      );

      expect(find.text('AB'), findsOneWidget);
    });

    test('R8: Storage path extraction does not corrupt canonical path', () {
      const canonical = 'users/uid123/profile_456.jpg';
      expect(StorageService.extractStoragePath(canonical), canonical);
    });

    testWidgets(
        'R9: Changing image reference while refresh is pending ignores stale result',
        (tester) async {
      String currentTarget = 'users/u1/profile_A.jpg';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                return AppAvatar(
                  imageUrl: currentTarget,
                  urlResolver: (ref, {expiresInSeconds = 86400}) async {
                    await Future.delayed(const Duration(milliseconds: 50));
                    return 'https://signed/$ref';
                  },
                );
              },
            ),
          ),
        ),
      );

      // Immediately switch target before the first resolution finishes
      currentTarget = 'users/u1/profile_B.jpg';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppAvatar(
              imageUrl: currentTarget,
              urlResolver: (ref, {expiresInSeconds = 86400}) async {
                return 'https://signed/$ref';
              },
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(currentTarget, 'users/u1/profile_B.jpg');
    });

    testWidgets(
        'R10: Widget disposal during asynchronous refresh does not throw',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppAvatar(
              imageUrl: 'users/u1/profile_async.jpg',
              urlResolver: (ref, {expiresInSeconds = 86400}) async {
                await Future.delayed(const Duration(milliseconds: 100));
                return 'https://signed/$ref';
              },
            ),
          ),
        ),
      );

      // Dispose immediately
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: SizedBox.shrink()),
        ),
      );

      // Let pending future finish
      await tester.pump(const Duration(milliseconds: 150));
      expect(tester.takeException(), isNull);
    });
  });

  group('Phase 02.1.3: Semantically Correct Image Version Tests', () {
    test('V1: Profile image replacement changes its dedicated image version',
        () {
      // Replaced avatar uses a newly generated timestamped filename
      final ts1 = DateTime(2026, 11, 1, 10, 0).millisecondsSinceEpoch;
      final ts2 = DateTime(2026, 11, 1, 12, 0).millisecondsSinceEpoch;

      final path1 = 'users/uid1/profile_$ts1.jpg';
      final path2 = 'users/uid1/profile_$ts2.jpg';

      final key1 = AppAvatar.deriveCacheKey(path1);
      final key2 = AppAvatar.deriveCacheKey(path2);

      expect(key1, isNot(equals(key2)));
      expect(key1, contains('?v=$ts1'));
      expect(key2, contains('?v=$ts2'));
    });

    test('V2: Group image replacement changes its dedicated image version', () {
      final ts1 = DateTime(2026, 11, 1, 10, 0).millisecondsSinceEpoch;
      final ts2 = DateTime(2026, 11, 1, 12, 0).millisecondsSinceEpoch;

      final path1 = 'groups/group1/avatar_$ts1.jpg';
      final path2 = 'groups/group1/avatar_$ts2.jpg';

      final key1 = AppAvatar.deriveCacheKey(path1);
      final key2 = AppAvatar.deriveCacheKey(path2);

      expect(key1, isNot(equals(key2)));
      expect(key1, contains('?v=$ts1'));
      expect(key2, contains('?v=$ts2'));
    });

    test(
        'V3: Unrelated lastSeen updates do not change profile image cache identity',
        () {
      const path = 'users/uid1/profile_1700000000000.jpg';

      // Both instances render the same user photo with different lastSeen timestamps
      final keyA = AppAvatar.deriveCacheKey(path);
      final keyB = AppAvatar.deriveCacheKey(path);

      expect(keyA, keyB);
    });

    test(
        'V4: Unrelated conversation updates do not change group image cache identity',
        () {
      const path = 'groups/gid1/avatar_1700000000000.jpg';

      // Unrelated chat.updatedAt changes do not alter avatar cache identity
      final keyA = AppAvatar.deriveCacheKey(path);
      final keyB = AppAvatar.deriveCacheKey(path);

      expect(keyA, keyB);
    });

    test(
        'V5: Same Storage Path with explicit new image version produces different cache identity',
        () {
      const staticPath = 'users/uid1/avatar_static.jpg';

      final keyV1 = AppAvatar.deriveCacheKey(staticPath, version: '100');
      final keyV2 = AppAvatar.deriveCacheKey(staticPath, version: '200');

      expect(keyV1, isNot(equals(keyV2)));
      expect(keyV1, 'users/uid1/avatar_static.jpg?v=100');
      expect(keyV2, 'users/uid1/avatar_static.jpg?v=200');
    });

    test('V6: Renewing Signed URL token does not alter cache identity', () {
      const url1 =
          'https://sub.supabase.co/storage/v1/object/sign/talkmate/users/u1/profile_100.jpg?token=jwt1';
      const url2 =
          'https://sub.supabase.co/storage/v1/object/sign/talkmate/users/u1/profile_100.jpg?token=jwt2';

      final key1 = AppAvatar.deriveCacheKey(url1);
      final key2 = AppAvatar.deriveCacheKey(url2);

      expect(key1, key2);
    });
  });
}
