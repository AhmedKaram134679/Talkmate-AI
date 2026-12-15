import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_user_repository.dart';
import 'package:talkmate_ai/data/repositories/supabase/supabase_user_repository.dart';

void main() {
  group('OP-12 Calling Safe-Profile Read-Path Cutover Tests', () {
    test('zero direct .from(profiles) reads remain in calling code', () {
      final callingDirs = [
        Directory('lib/core/communication'),
        Directory('lib/services/call'),
      ];
      final directPattern = RegExp(r'''\.from\(\s*['"]profiles['"]\s*\)''');
      final violations = <String>[];

      for (final dir in callingDirs) {
        if (!dir.existsSync()) continue;
        for (final entity in dir.listSync(recursive: true)) {
          if (entity is File && entity.path.endsWith('.dart')) {
            final content = entity.readAsStringSync();
            if (directPattern.hasMatch(content)) {
              violations.add(entity.path);
            }
          }
        }
      }

      expect(
        violations,
        isEmpty,
        reason: 'Calling code must use get_safe_profiles RPC, not direct profiles queries',
      );
    });

    test('communication_controller and call_manager invoke getSafeProfiles', () {
      final comm = File('lib/core/communication/communication_controller.dart')
          .readAsStringSync();
      final callMgr =
          File('lib/services/call/call_manager.dart').readAsStringSync();

      expect(comm.contains('getSafeProfiles('), isTrue);
      expect(callMgr.contains('getSafeProfiles('), isTrue);
    });

    test('safe profile row mapping resolves caller display fields and handles empty/missing safely', () async {
      final mapped = SupabaseUserRepository.mapSafeProfileRow({
        'id': 'user-caller-1',
        'username': 'alice_dev',
        'full_name': 'Alice Dev',
        'avatar_url': 'https://example.com/alice.png',
        'is_online': true,
      });

      expect(mapped.id, 'user-caller-1');
      expect(mapped.displayName, 'Alice Dev');
      expect(mapped.photoUrl, 'https://example.com/alice.png');

      final mockRepo = MockUserRepository.instance;
      expect(await mockRepo.getSafeProfilesMap([]), isEmpty);
      expect(await mockRepo.getSafeProfilesMap(['missing-id']), isEmpty);
    });
  });
}
