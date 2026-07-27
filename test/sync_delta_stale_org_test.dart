import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/client_wire.dart';
import 'package:timedart/data/sync/delta/delta_exceptions.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/data/sync/delta/sync_service.dart';

// Stale cached org_id (#340). The cache in `app_settings` (`kSyncOrgId`) is only
// re-queried when EMPTY, and adoption stamps whatever it says onto local rows.
// When it names an org the account isn't a member of, every push RLS-rejects
// (42501) and #318 parks the rows — and the next pass's adoption won't even
// re-enqueue them, because they're already *on* the cached org. That's a dead
// end with no in-app recovery. The fix makes a 42501 the signal to re-resolve
// from `memberships` and re-home, then retry the push once.
//
// Three layers, mirroring the #318 tests:
//   • isRlsRejection — 42501 and only 42501;
//   • pushWithQuarantine — reports the RLS signal up to the caller;
//   • rehomeOnStaleOrg — replaces the cache, re-homes, un-quarantines; and is a
//     no-op when the cache was right all along.

void main() {
  PostgrestException pg(String? code) =>
      PostgrestException(message: 'boom', code: code);

  group('isRlsRejection', () {
    test('only SQLSTATE 42501 is an RLS rejection', () {
      expect(isRlsRejection(pg('42501')), isTrue);
      // Permanent, but a row problem — not evidence the org cache is wrong.
      expect(isRlsRejection(pg('23502')), isFalse); // NOT NULL
      expect(isRlsRejection(pg('23505')), isFalse); // unique
      expect(isRlsRejection(pg('42P01')), isFalse); // undefined table
      expect(isRlsRejection(pg('429')), isFalse); // HTTP fallback, not SQLSTATE
      expect(isRlsRejection(pg(null)), isFalse);
      expect(isRlsRejection(Exception('socket')), isFalse);
    });
  });

  group('pushWithQuarantine reports the RLS signal', () {
    late AppDatabase db;
    final future = DateTime.now().add(const Duration(hours: 1));
    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      db.enableSyncOutbox = true;
    });
    tearDown(() => db.close());

    List<Map<String, dynamic>> wire(List<String> ids) =>
        [for (final id in ids) {'id': id}];

    test('a 42501 rejection sets rlsRejected', () async {
      final ids = ['c1'];
      await db.markDirtyForSync(kTableClients, ids);
      Future<void> rls(String t, List<Map<String, dynamic>> rows) async =>
          throw pg('42501');

      final res = await pushWithQuarantine(
          db, rls, kTableClients, ids, wire(ids), future);

      expect(res.quarantined, 1);
      expect(res.rlsRejected, isTrue);
    });

    test('a non-RLS permanent rejection leaves rlsRejected false', () async {
      final ids = ['c1'];
      await db.markDirtyForSync(kTableClients, ids);
      Future<void> notNull(String t, List<Map<String, dynamic>> rows) async =>
          throw pg('23502');

      final res = await pushWithQuarantine(
          db, notNull, kTableClients, ids, wire(ids), future);

      expect(res.quarantined, 1);
      expect(res.rlsRejected, isFalse);
    });

    test('a clean push leaves rlsRejected false', () async {
      final ids = ['c1'];
      await db.markDirtyForSync(kTableClients, ids);
      Future<void> ok(String t, List<Map<String, dynamic>> rows) async {}

      final res =
          await pushWithQuarantine(db, ok, kTableClients, ids, wire(ids), future);

      expect(res, (pushed: 1, quarantined: 0, rlsRejected: false));
    });
  });

  group('rehomeOnStaleOrg', () {
    late AppDatabase db;
    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      db.enableSyncOutbox = true;
    });
    tearDown(() => db.close());

    test('a wrong cache is replaced, rows re-homed, quarantine cleared',
        () async {
      final clientId = await db.addClient(name: 'Acme', defaultRate: 100);
      // The bug's starting state: the cache names an org the account isn't a
      // member of, adoption stamped it on, the push 42501'd and parked the row.
      await db.setSyncSetting(kSyncOrgId, 'org-wrong');
      await db.adoptAllTables('org-wrong');
      await db.quarantineOutboxRow(kTableClients, clientId, '42501 rls');
      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect(await db.quarantinedOutboxCount(), 1);

      final rehomed =
          await rehomeOnStaleOrg(db, () async => 'org-real');

      expect(rehomed, 'org-real');
      expect(await db.syncSetting(kSyncOrgId), 'org-real');
      // The row is on the real org AND back in the push set — the retry can
      // actually succeed, which is the whole point.
      final client = await db.clientByIdIncludingDeleted(clientId);
      expect(client!.orgId, 'org-real');
      expect(await db.outboxRowIds(kTableClients), [clientId]);
      expect(await db.quarantinedOutboxCount(), 0);
    });

    test('a correct cache is left alone and the quarantine stands', () async {
      final clientId = await db.addClient(name: 'Acme', defaultRate: 100);
      await db.setSyncSetting(kSyncOrgId, 'org-real');
      await db.adoptAllTables('org-real');
      // A 42501 that was NOT about the org (some other server policy): the row
      // stays parked rather than being pointlessly re-pushed every pass.
      await db.quarantineOutboxRow(kTableClients, clientId, '42501 rls');

      final rehomed = await rehomeOnStaleOrg(db, () async => 'org-real');

      expect(rehomed, isNull);
      expect(await db.syncSetting(kSyncOrgId), 'org-real');
      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect(await db.quarantinedOutboxCount(), 1);
    });

    test('an unresolvable org is a no-op, not a thrown pass', () async {
      final clientId = await db.addClient(name: 'Acme', defaultRate: 100);
      await db.setSyncSetting(kSyncOrgId, 'org-real');
      await db.adoptAllTables('org-real');
      await db.quarantineOutboxRow(kTableClients, clientId, '42501 rls');

      // The 42501 had nothing to do with the cache: the membership row itself is
      // gone, so fetchOrgId throws. That must not escape — syncAll would skip
      // the pull for every table on a pass whose push problem is unrelated.
      final rehomed = await rehomeOnStaleOrg(
          db, () async => throw const DeltaSyncException('no membership row'));

      expect(rehomed, isNull);
      expect(await db.syncSetting(kSyncOrgId), 'org-real');
      expect((await db.clientByIdIncludingDeleted(clientId))!.orgId, 'org-real');
      expect(await db.quarantinedOutboxCount(), 1);
    });

    test('an empty cache is filled in (never resolved before)', () async {
      await db.addClient(name: 'Acme', defaultRate: 100);
      expect(await db.syncSetting(kSyncOrgId), isNull);

      expect(await rehomeOnStaleOrg(db, () async => 'org-real'), 'org-real');
      expect(await db.syncSetting(kSyncOrgId), 'org-real');
    });
  });

  group('the #340 loop, end to end', () {
    late AppDatabase db;
    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      db.enableSyncOutbox = true;
    });
    tearDown(() => db.close());

    // A server that enforces the real RLS rule: a row whose org_id isn't the
    // account's org is rejected 42501. Records every org_id it saw.
    const realOrg = 'org-real';
    final seenOrgs = <String?>[];
    Future<void> rlsPush(String t, List<Map<String, dynamic>> rows) async {
      for (final r in rows) {
        seenOrgs.add(r['org_id'] as String?);
        if (r['org_id'] != realOrg) {
          throw PostgrestException(message: 'new row violates RLS', code: '42501');
        }
      }
    }

    Future<({int pushed, int quarantined, bool rlsRejected})> push() async {
      final snapshot = DateTime.now().add(const Duration(hours: 1));
      final ids = await db.outboxRowIds(kTableClients);
      if (ids.isEmpty) {
        return (pushed: 0, quarantined: 0, rlsRejected: false);
      }
      final rows = [
        for (final c in await db.clientsByIds(ids)) clientToWire(c),
      ];
      return pushWithQuarantine(
          db, rlsPush, kTableClients, ids, rows, snapshot);
    }

    test('a stale cache self-heals instead of parking the row forever',
        () async {
      seenOrgs.clear();
      final clientId = await db.addClient(name: 'Acme', defaultRate: 100);
      await db.setSyncSetting(kSyncOrgId, 'org-stale');

      // Pass 1, pre-fix behaviour: adopt onto the stale org, push, get parked.
      await db.adoptAllTables('org-stale');
      final first = await push();
      expect(first.quarantined, 1);
      expect(first.rlsRejected, isTrue);

      // The dead end this issue is about: WITHOUT recovery, the next pass's
      // adoption is a no-op (the row already sits on the cached org), so the
      // row never even rejoins the push set — it is stuck for good.
      await db.adoptAllTables('org-stale');
      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect((await push()).pushed, 0);
      expect(await db.quarantinedOutboxCount(), 1);

      // With recovery: the 42501 triggers a re-resolve, the row is re-homed onto
      // the real org, and the retry push succeeds.
      final rehomed = await rehomeOnStaleOrg(db, () async => realOrg);
      expect(rehomed, realOrg);
      final retry = await push();

      expect(retry.pushed, 1);
      expect(retry.quarantined, 0);
      expect(retry.rlsRejected, isFalse);
      expect(await db.quarantinedOutboxCount(), 0);
      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect((await db.clientByIdIncludingDeleted(clientId))!.orgId, realOrg);
      expect(seenOrgs, ['org-stale', 'org-stale', realOrg]);
    });

    test('a second 42501 after re-homing stops (no spin)', () async {
      seenOrgs.clear();
      await db.addClient(name: 'Acme', defaultRate: 100);
      await db.setSyncSetting(kSyncOrgId, 'org-stale');
      await db.adoptAllTables('org-stale');
      expect((await push()).rlsRejected, isTrue);

      // memberships still hands back an org the server rejects (a genuinely
      // broken membership, not a stale cache). One retry, then it parks: the
      // cache now matches, so a further rehomeOnStaleOrg is a no-op and the
      // recovery cannot loop.
      await rehomeOnStaleOrg(db, () async => 'org-also-wrong');
      final retry = await push();
      expect(retry.quarantined, 1);
      expect(retry.rlsRejected, isTrue);

      expect(await rehomeOnStaleOrg(db, () async => 'org-also-wrong'), isNull);
      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect(await db.quarantinedOutboxCount(), 1);
    });
  });
}
