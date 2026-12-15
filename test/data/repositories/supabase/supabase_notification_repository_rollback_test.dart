import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_notification_repository.dart';

void main() {
  group('Stage B.1.2.5 Phase 2 — rollbackToSnapshot RPC Integration', () {
    late String repoSource;
    late String rollbackMethodBody;

    setUpAll(() {
      final file = File(
        'lib/data/repositories/supabase/supabase_notification_repository.dart',
      );
      expect(file.existsSync(), isTrue);
      repoSource = file.readAsStringSync();

      final start = repoSource.indexOf(
        'Future<void> rollbackToSnapshot(String userId, String snapshotId)',
      );
      expect(start, greaterThan(-1));
      final end = repoSource.indexOf(
        'Future<List<GovernanceAudit>> getGovernanceAudit',
        start,
      );
      expect(end, greaterThan(start));
      rollbackMethodBody = repoSource.substring(start, end);
    });

    test('invokes rollback_ai_weight_snapshot RPC exactly once with p_snapshot_id', () {
      final rpcMatches = RegExp(r'_client\.rpc\s*\(')
          .allMatches(rollbackMethodBody)
          .length;
      expect(rpcMatches, 1);
      expect(rollbackMethodBody, contains("'rollback_ai_weight_snapshot'"));
      expect(rollbackMethodBody, contains("'p_snapshot_id': snapshotId"));
    });

    test('contains no direct notification_ai_settings update or ai_governance_audit insert', () {
      expect(
        rollbackMethodBody,
        isNot(contains("from('notification_ai_settings')")),
      );
      expect(
        rollbackMethodBody,
        isNot(contains("from('ai_governance_audit')")),
      );
      expect(rollbackMethodBody, isNot(contains('.update(')));
      expect(rollbackMethodBody, isNot(contains('.insert(')));
    });

    test('does not pass user_id or p_user_id override to RPC', () {
      expect(rollbackMethodBody, isNot(contains("'user_id'")));
      expect(rollbackMethodBody, isNot(contains("'p_user_id'")));
    });

    test('no production direct insert into ai_governance_audit remains in repository', () {
      expect(
        RegExp(r"from\('ai_governance_audit'\)\s*\.insert\(")
            .hasMatch(repoSource),
        isFalse,
      );
    });

    test('MockNotificationRepository remains compatible with INotificationRepository contract', () async {
      final mockRepo = MockNotificationRepository.instance;
      const userId = '11111111-1111-4111-8111-111111111101';
      const snapshotId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

      await mockRepo.rollbackToSnapshot(userId, snapshotId);

      final settings = await mockRepo.getAiSettings(userId);
      expect(settings.weightVersionId, snapshotId);
      expect(settings.stabilityScore, 1.0);

      final audits = await mockRepo.getGovernanceAudit(userId);
      expect(audits, isNotEmpty);
      expect(audits.first.actionType, 'manual_rollback');
    });
  });
}
