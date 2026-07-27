import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/data/sync/delta/sync_service.dart';

// Poison-row quarantine (#318). Three layers:
//   • the error classifier — which push failures are PERMANENT (quarantine)
//     vs transient (keep retrying);
//   • the outbox DB seam — quarantine excludes a row from the push set, a
//     re-edit un-quarantines it, and the TOCTOU snapshot guard holds;
//   • pushWithQuarantine — a permanent batch rejection isolates the poison
//     row(s) per-row so the rest still push, while a transient error aborts.

void main() {
  group('isPermanentSyncError', () {
    PostgrestException pg(String? code) =>
        PostgrestException(message: 'boom', code: code);

    test('SQLSTATE class 22/23/42 are permanent', () {
      expect(isPermanentSyncError(pg('42501')), isTrue); // RLS row-security
      expect(isPermanentSyncError(pg('23502')), isTrue); // NOT NULL
      expect(isPermanentSyncError(pg('23505')), isTrue); // unique
      expect(isPermanentSyncError(pg('23503')), isTrue); // FK
      expect(isPermanentSyncError(pg('22P02')), isTrue); // invalid text repr
    });

    test('network / auth / 5xx / unknown codes are transient', () {
      expect(isPermanentSyncError(pg('08006')), isFalse); // connection failure
      expect(isPermanentSyncError(pg('PGRST301')), isFalse); // JWT expired
      expect(isPermanentSyncError(pg(null)), isFalse);
      expect(isPermanentSyncError(Exception('socket')), isFalse);
    });

    test('HTTP-status fallback codes are NOT mistaken for SQLSTATE classes', () {
      // postgrest sets code = '${response.statusCode}' when the error body
      // carries no Postgres code. A real SQLSTATE is 5 chars; these 3-digit
      // HTTP statuses share a class prefix but must stay transient — most
      // importantly 429 (rate-limited), which shares "42" with the RLS class.
      expect(isPermanentSyncError(pg('429')), isFalse); // too many requests
      expect(isPermanentSyncError(pg('423')), isFalse); // locked
      expect(isPermanentSyncError(pg('425')), isFalse); // too early
      expect(isPermanentSyncError(pg('422')), isFalse); // unprocessable
      expect(isPermanentSyncError(pg('409')), isFalse); // conflict (bare HTTP)
      expect(isPermanentSyncError(pg('500')), isFalse); // server error
    });

    test('describeSyncError includes the SQLSTATE and message', () {
      final s = describeSyncError(pg('42501'));
      expect(s, contains('42501'));
      expect(s, contains('boom'));
    });
  });

  group('outbox quarantine (DB seam)', () {
    late AppDatabase db;
    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      db.enableSyncOutbox = true;
    });
    tearDown(() => db.close());

    test('quarantined rows are excluded from the push set + counted', () async {
      await db.markDirtyForSync(kTableClients, ['c1', 'c2', 'c3']);
      expect((await db.outboxRowIds(kTableClients)).toSet(),
          {'c1', 'c2', 'c3'});
      expect(await db.quarantinedOutboxCount(), 0);

      await db.quarantineOutboxRow(kTableClients, 'c2', '42501 rls');

      expect((await db.outboxRowIds(kTableClients)).toSet(), {'c1', 'c3'});
      expect(await db.quarantinedOutboxCount(), 1);
      final rows = await db.quarantinedOutboxRows();
      expect(rows.single.table, kTableClients);
      expect(rows.single.rowId, 'c2');
      expect(rows.single.error, '42501 rls');
    });

    test('re-editing a quarantined row un-quarantines it (retry)', () async {
      await db.markDirtyForSync(kTableClients, ['c1']);
      await db.quarantineOutboxRow(kTableClients, 'c1', '42501');
      expect(await db.outboxRowIds(kTableClients), isEmpty);

      // A fresh edit enqueues it again — the fixed row gets another try.
      await db.markDirtyForSync(kTableClients, ['c1']);

      expect(await db.outboxRowIds(kTableClients), ['c1']);
      expect(await db.quarantinedOutboxCount(), 0);
    });

    test('queuedBefore guard: a row re-queued after the snapshot is NOT '
        'quarantined', () async {
      await db.markDirtyForSync(kTableClients, ['c1']);
      // Snapshot in the PAST → the row was queued after it, so the guard must
      // refuse to quarantine (mirrors a concurrent re-edit mid-pass).
      final past = DateTime.now().subtract(const Duration(hours: 1));
      await db.quarantineOutboxRow(kTableClients, 'c1', 'x', queuedBefore: past);
      expect(await db.outboxRowIds(kTableClients), ['c1']); // still pushable
      expect(await db.quarantinedOutboxCount(), 0);
    });
  });

  group('pushWithQuarantine (isolation)', () {
    late AppDatabase db;
    // A snapshot safely after every enqueue so the 1s-granular queuedBefore
    // guard always clears/quarantines (drift stores DateTime as unix seconds).
    final future = DateTime.now().add(const Duration(hours: 1));
    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      db.enableSyncOutbox = true;
    });
    tearDown(() => db.close());

    List<Map<String, dynamic>> wire(List<String> ids) =>
        [for (final id in ids) {'id': id}];

    test('permanent batch rejection isolates the poison row, pushes the rest',
        () async {
      final ids = ['c1', 'c2', 'c3'];
      await db.markDirtyForSync(kTableClients, ids);
      final pushedBatches = <List<String>>[];

      Future<void> fakePush(String t, List<Map<String, dynamic>> rows) async {
        pushedBatches.add([for (final r in rows) r['id'] as String]);
        if (rows.any((r) => r['id'] == 'c2')) {
          throw PostgrestException(message: 'rls', code: '42501');
        }
      }

      final res = await pushWithQuarantine(
          db, fakePush, kTableClients, ids, wire(ids), future);

      expect(res.pushed, 2);
      expect(res.quarantined, 1);
      // First a batch of all 3 (failed), then a per-row retry of each.
      expect(pushedBatches.first, ids);
      expect(pushedBatches.length, 4);
      // c1/c3 cleared, c2 parked → excluded from the push set.
      expect((await db.outboxRowIds(kTableClients)).toSet(), isEmpty);
      expect(await db.quarantinedOutboxCount(), 1);
      expect((await db.quarantinedOutboxRows()).single.rowId, 'c2');
    });

    test('clean batch clears the whole set, quarantines nothing', () async {
      final ids = ['c1', 'c2'];
      await db.markDirtyForSync(kTableClients, ids);
      var calls = 0;
      Future<void> ok(String t, List<Map<String, dynamic>> rows) async =>
          calls++;

      final res = await pushWithQuarantine(
          db, ok, kTableClients, ids, wire(ids), future);

      expect(res, (pushed: 2, quarantined: 0, rlsRejected: false));
      expect(calls, 1); // one batch, no per-row fallback
      expect(await db.outboxRowIds(kTableClients), isEmpty);
    });

    test('transient batch error rethrows and leaves everything queued',
        () async {
      final ids = ['c1', 'c2'];
      await db.markDirtyForSync(kTableClients, ids);
      Future<void> offline(String t, List<Map<String, dynamic>> rows) async {
        throw PostgrestException(message: 'conn', code: '08006');
      }

      await expectLater(
        pushWithQuarantine(db, offline, kTableClients, ids, wire(ids), future),
        throwsA(isA<PostgrestException>()),
      );
      // Nothing cleared, nothing quarantined — it retries next pass.
      expect((await db.outboxRowIds(kTableClients)).toSet(), {'c1', 'c2'});
      expect(await db.quarantinedOutboxCount(), 0);
    });

    test('transient error DURING per-row isolation aborts (rethrows)',
        () async {
      final ids = ['c1', 'c2', 'c3'];
      await db.markDirtyForSync(kTableClients, ids);
      Future<void> mixed(String t, List<Map<String, dynamic>> rows) async {
        // Batch (all 3) fails permanently; then per-row c1 ok, c2 goes offline.
        if (rows.length > 1) {
          throw PostgrestException(message: 'rls', code: '42501');
        }
        if (rows.single['id'] == 'c2') {
          throw PostgrestException(message: 'conn', code: '08006');
        }
      }

      await expectLater(
        pushWithQuarantine(db, mixed, kTableClients, ids, wire(ids), future),
        throwsA(isA<PostgrestException>()),
      );
      // c1 pushed+cleared before the transient abort; c2/c3 still queued, none
      // quarantined (the offline error is not a poison-row verdict).
      expect((await db.outboxRowIds(kTableClients)).toSet(), {'c2', 'c3'});
      expect(await db.quarantinedOutboxCount(), 0);
    });
  });
}
