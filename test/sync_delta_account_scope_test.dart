import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/auth_service.dart';
import 'package:timedart/data/sync/delta/delta_exceptions.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/data/sync/delta/sync_service.dart';

// Account-scoped adoption (#317). The device is single-STORE but not necessarily
// single-ORG: sign-out keeps local data (local is the source of truth), so rows
// stamped to a previous account's org can outlive the session that made them.
//
// Old contract: adoption claimed every row not on the signing-in org, so the
// next account to sign in swallowed the previous one's data and pushed it.
// New contract, three parts:
//   • adoption claims ONLY org-less rows;
//   • the #340 stale-org recovery may still move rows, but only off the one org
//     it has just disproved — never "everything that isn't mine";
//   • rows on another org are dequeued rather than pushed-and-quarantined.
//
// Plus the multi-org guard: with no "current org" concept, two memberships is a
// refusal, not an arbitrary pick.

void main() {
  late AppDatabase db;
  final t0 = DateTime.utc(2026, 1, 1);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    db.enableSyncOutbox = true;
  });
  tearDown(() => db.close());

  Future<void> insertClient({
    required String id,
    String? orgId,
    DateTime? updatedAt,
  }) =>
      db.into(db.clients).insert(ClientsCompanion.insert(
            id: Value(id),
            name: 'C-$id',
            defaultRate: 100,
            orgId: Value(orgId),
            createdAt: Value(t0),
            updatedAt: Value(updatedAt ?? t0),
          ));

  group('adoption leaves another account\'s rows alone', () {
    test('a signed-out user\'s rows are not claimed by the next account',
        () async {
      // A worked on this device and signed out; their rows keep org A.
      await insertClient(id: 'a1', orgId: 'org-a');
      // B has local-only work from before signing in.
      await insertClient(id: 'b1', orgId: null);

      final claimed = await db.adoptAllTables('org-b');

      expect(claimed, 1, reason: 'only the org-less row');
      expect((await db.clientByIdIncludingDeleted('a1'))!.orgId, 'org-a');
      expect((await db.clientByIdIncludingDeleted('b1'))!.orgId, 'org-b');
      // A's row is not queued, so B's push can never carry it to B's org.
      expect(await db.outboxRowIds(kTableClients), ['b1']);
    });

    test('signing back into the SAME account is unaffected', () async {
      await insertClient(id: 'a1', orgId: 'org-a');
      expect(await db.adoptAllTables('org-a'), 0);
      expect((await db.clientByIdIncludingDeleted('a1'))!.orgId, 'org-a');
    });
  });

  group('rehomeAllTables is scoped to the disproved org', () {
    test('moves rows off the stale org and no others', () async {
      await insertClient(id: 'stale1', orgId: 'org-stale');
      await insertClient(id: 'other1', orgId: 'org-other');
      await insertClient(id: 'null1', orgId: null);

      final moved = await db.rehomeAllTables('org-stale', 'org-real');

      expect(moved, 1);
      expect((await db.clientByIdIncludingDeleted('stale1'))!.orgId, 'org-real');
      // The whole point of #317: a third org is not collateral damage.
      expect((await db.clientByIdIncludingDeleted('other1'))!.orgId, 'org-other');
      // Nor are org-less rows — those are adoption's business, not recovery's.
      expect((await db.clientByIdIncludingDeleted('null1'))!.orgId, null);
      expect(await db.outboxRowIds(kTableClients), ['stale1']);
    });

    test('a never-resolved (null) cache degrades to plain adoption', () async {
      await insertClient(id: 'null1', orgId: null);
      await insertClient(id: 'other1', orgId: 'org-other');

      expect(await db.rehomeAllTables(null, 'org-real'), 1);

      expect((await db.clientByIdIncludingDeleted('null1'))!.orgId, 'org-real');
      expect((await db.clientByIdIncludingDeleted('other1'))!.orgId, 'org-other');
    });

    test('stale == actual is a no-op', () async {
      await insertClient(id: 'a1', orgId: 'org-real', updatedAt: t0);
      expect(await db.rehomeAllTables('org-real', 'org-real'), 0);
      expect((await db.clientByIdIncludingDeleted('a1'))!.updatedAt!
          .isAtSameMomentAs(t0), isTrue);
      expect(await db.outboxRowIds(kTableClients), isEmpty);
    });

    test('the #340 recovery still works end to end through the narrow path',
        () async {
      // The #340 dead end, replayed with the #317-narrowed adoption in place:
      // the row is stamped with a stale cached org and parked, and recovery must
      // still get it home. This is the regression that a blanket "adopt only
      // null-org rows" change would have caused.
      await insertClient(id: 'c1', orgId: null);
      await db.setSyncSetting(kSyncOrgId, 'org-stale');
      await db.adoptAllTables('org-stale');
      await db.quarantineOutboxRow(kTableClients, 'c1', '42501 rls');
      expect(await db.outboxRowIds(kTableClients), isEmpty);

      final rehomed = await rehomeOnStaleOrg(db, () async => 'org-real');

      expect(rehomed, 'org-real');
      expect((await db.clientByIdIncludingDeleted('c1'))!.orgId, 'org-real');
      expect(await db.outboxRowIds(kTableClients), ['c1']);
      expect(await db.quarantinedOutboxCount(), 0);
    });
  });

  group('pruneOutboxForOtherOrgs', () {
    test('dequeues another org\'s rows, keeps this org\'s and org-less ones',
        () async {
      await insertClient(id: 'mine', orgId: 'org-b');
      await insertClient(id: 'theirs', orgId: 'org-a');
      await insertClient(id: 'unclaimed', orgId: null);
      await db.markDirtyForSync(kTableClients, ['mine', 'theirs', 'unclaimed']);

      final dropped = await db.pruneOutboxForOtherOrgs('org-b');

      expect(dropped, 1);
      expect(await db.outboxRowIds(kTableClients),
          unorderedEquals(['mine', 'unclaimed']));
      // Dequeued, not deleted — the row itself is untouched local data.
      expect((await db.clientByIdIncludingDeleted('theirs'))!.orgId, 'org-a');
    });

    test('clears a previous account\'s quarantine noise', () async {
      // A's row was pushed under A, rejected, parked. B signs in: B must not
      // inherit "1 row couldn't sync" for data that isn't theirs.
      await insertClient(id: 'theirs', orgId: 'org-a');
      await db.markDirtyForSync(kTableClients, ['theirs']);
      await db.quarantineOutboxRow(kTableClients, 'theirs', '42501 rls');
      expect(await db.quarantinedOutboxCount(), 1);

      await db.pruneOutboxForOtherOrgs('org-b');

      expect(await db.quarantinedOutboxCount(), 0);
    });

    test('handles more off-org rows than SQLite has bind variables', () async {
      // Regression: the first cut materialised the off-org ids and bound one
      // variable each, which throws "too many SQL variables" past 32766. This
      // runs every sync pass over whatever the device holds — the caller never
      // gets to size the input — so it has to be a subquery, not an IN list.
      const n = 40000;
      await db.batch((b) => b.insertAll(db.clients, [
            for (var i = 0; i < n; i++)
              ClientsCompanion.insert(
                  id: Value('c$i'),
                  name: 'C$i',
                  defaultRate: 100,
                  orgId: const Value('org-a')),
          ]));
      await db.markDirtyForSync(
          kTableClients, [for (var i = 0; i < n; i++) 'c$i']);

      expect(await db.pruneOutboxForOtherOrgs('org-b'), n);
      expect(await db.outboxRowIds(kTableClients), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('is a no-op when everything is on the active org', () async {
      await insertClient(id: 'mine', orgId: 'org-b');
      await db.markDirtyForSync(kTableClients, ['mine']);
      expect(await db.pruneOutboxForOtherOrgs('org-b'), 0);
      expect(await db.outboxRowIds(kTableClients), ['mine']);
    });
  });

  group('orgIdFromMemberships — the multi-org guard', () {
    test('one membership resolves', () {
      expect(orgIdFromMemberships([
        {'org_id': 'org-a'}
      ]), 'org-a');
    });

    test('no membership is the not-established-yet error', () {
      expect(() => orgIdFromMemberships([]), throwsA(isA<DeltaSyncException>()));
    });

    test('two memberships refuse rather than pick one arbitrarily', () {
      // The old `limit(1)` with no ORDER BY would return either row, and that
      // pick becomes the org stamped on every local row — nondeterministically,
      // pass to pass. Refusing is the honest answer until there's an explicit
      // active-org choice.
      expect(
        () => orgIdFromMemberships([
          {'org_id': 'org-a'},
          {'org_id': 'org-b'},
        ]),
        throwsA(isA<DeltaSyncException>().having(
            (e) => e.message, 'message', contains('more than one'))),
      );
    });
  });
}
