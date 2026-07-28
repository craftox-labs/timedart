import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/profile_wire.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/data/sync/delta/sync_service.dart';

// #350 — the pull used to issue one unbounded `select()` per table and trust the
// response to be complete. PostgREST caps it (Supabase "Max rows", 1000 by
// default), so a device pulling real history received one page and reported a
// clean pass. Worse: the cap is per table but the local FKs are cross-table, so
// a project could arrive while its client sat beyond the clients page —
// `applyRemote*` is a bare insert under `PRAGMA foreign_keys = ON`, so it threw,
// aborted the pass, and (the cursor never advancing past it) failed identically
// forever.
//
// pullAll now pages every table to exhaustion, resolves each row's FK parents
// against everything about to land, and applies the whole delta in one
// transaction. A row whose parent is genuinely absent is held back rather than
// throwing, and the cursor stays behind it so a later pass re-offers it.

void main() {
  late AppDatabase db;
  final t0 = DateTime.fromMillisecondsSinceEpoch(1000);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    db.enableSyncOutbox = true;
  });
  tearDown(() => db.close());

  Map<String, dynamic> clientRow(String id, int seq) => {
        'id': id,
        'org_id': 'org-1',
        'name': 'C-$id',
        'contact_name': null,
        'email': null,
        'phone': null,
        'address': null,
        'abn': null,
        'default_rate': 0,
        'archived_at': null,
        'created_at': t0.millisecondsSinceEpoch,
        'updated_at': t0.millisecondsSinceEpoch,
        'deleted_at': null,
        'server_seq': seq,
      };

  Map<String, dynamic> projectRow(String id, String clientId, int seq) => {
        'id': id,
        'org_id': 'org-1',
        'client_id': clientId,
        'code': null,
        'title': 'P-$id',
        'rate': null,
        'status': 'active',
        'archived_at': null,
        'created_at': t0.millisecondsSinceEpoch,
        'updated_at': t0.millisecondsSinceEpoch,
        'deleted_at': null,
        'server_seq': seq,
      };

  Map<String, dynamic> taskRow(String id, String projectId, int seq) => {
        'id': id,
        'org_id': 'org-1',
        'project_id': projectId,
        'title': 'T-$id',
        'rate': null,
        'created_at': t0.millisecondsSinceEpoch,
        'updated_at': t0.millisecondsSinceEpoch,
        'deleted_at': null,
        'server_seq': seq,
      };

  /// A fake server: a fixed row set per table, served in pages the way PostgREST
  /// would (cursor-ordered, capped at the requested limit). Records every call
  /// so a test can assert the pull really paged rather than asking once.
  ({
    PullPage fetch,
    List<({String table, int cursor, int limit})> calls,
  }) fakeServer(Map<String, List<Map<String, dynamic>>> tables) {
    final calls = <({String table, int cursor, int limit})>[];
    Future<List<Map<String, dynamic>>> fetch(
        String table, int cursor, int limit) async {
      calls.add((table: table, cursor: cursor, limit: limit));
      final rows = (tables[table] ?? const [])
          .where((r) => (r['server_seq'] as int) > cursor)
          .toList()
        ..sort((a, b) =>
            (a['server_seq'] as int).compareTo(b['server_seq'] as int));
      return rows.take(limit).toList();
    }

    return (fetch: fetch, calls: calls);
  }

  Future<int> cursorFor(String table) async =>
      int.tryParse(await db.syncSetting(syncCursorKey(table)) ?? '') ?? 0;

  group('paging', () {
    test('pulls every page in one pass, not just the first', () async {
      // More rows than a single page holds — the exact case that silently
      // truncated before.
      final rows = [
        for (var i = 1; i <= kPullPageSize * 2 + 7; i++) clientRow('c$i', i),
      ];
      final server = fakeServer({kTableClients: rows});

      final r = await pullAll(db, server.fetch);

      expect(r.pulled, rows.length);
      expect(r.applied, rows.length);
      expect(await db.select(db.clients).get(), hasLength(rows.length));
      expect(await cursorFor(kTableClients), rows.length);
    });

    test('asks for pages until an EMPTY one says the delta is exhausted',
        () async {
      // Termination is an empty page, not a short one: a short page only means
      // "the end" while kPullPageSize stays under the server's own cap, and that
      // cap is a dashboard setting this code can't see. Trusting it would
      // reintroduce silent truncation for anyone who lowered it.
      final rows = [
        for (var i = 1; i <= kPullPageSize + 1; i++) clientRow('c$i', i),
      ];
      final server = fakeServer({kTableClients: rows});

      await pullAll(db, server.fetch);

      final clientCalls =
          server.calls.where((c) => c.table == kTableClients).toList();
      expect(clientCalls, hasLength(3));
      expect(clientCalls.first.cursor, 0);
      expect(clientCalls[1].cursor, kPullPageSize,
          reason: 'the second page resumes from the first page\'s last seq');
      expect(clientCalls.last.cursor, kPullPageSize + 1,
          reason: 'and a third confirms there is nothing left');
      expect(clientCalls.every((c) => c.limit == kPullPageSize), isTrue);
    });

    test('keeps paging even when every page is shorter than requested',
        () async {
      // A server capping below kPullPageSize returns short pages throughout;
      // the old short-page break would have stopped after the first one and
      // under-delivered without any signal.
      var served = 0;
      Future<List<Map<String, dynamic>>> cappedFetch(
          String table, int cursor, int limit) async {
        if (table != kTableClients) return [];
        final rows = [
          for (var i = 1; i <= 7; i++) clientRow('c$i', i),
        ].where((r) => (r['server_seq'] as int) > cursor).toList()
          ..sort((a, b) =>
              (a['server_seq'] as int).compareTo(b['server_seq'] as int));
        served++;
        return rows.take(2).toList(); // server cap of 2, far below the limit
      }

      final r = await pullAll(db, cappedFetch);

      expect(r.applied, 7, reason: 'all seven rows land in this one pass');
      expect(served, greaterThan(3));
    });

    test('an exactly-full single page still terminates', () async {
      final rows = [
        for (var i = 1; i <= kPullPageSize; i++) clientRow('c$i', i),
      ];
      final server = fakeServer({kTableClients: rows});

      final r = await pullAll(db, server.fetch);

      expect(r.applied, kPullPageSize);
      // Page 1 is full so a second request is required to learn there's no more.
      expect(server.calls.where((c) => c.table == kTableClients), hasLength(2));
    });

    test('a child whose parent is beyond the parent page still applies',
        () async {
      // The permanent-wedge shape: with per-table caps and apply-as-you-page,
      // this project's client had not been pulled yet → FK violation → the pass
      // failed identically forever.
      final clients = [
        for (var i = 1; i <= kPullPageSize + 50; i++) clientRow('c$i', i),
      ];
      final lastClient = 'c${kPullPageSize + 50}';
      final server = fakeServer({
        kTableClients: clients,
        kTableProjects: [projectRow('p1', lastClient, 1)],
      });

      final r = await pullAll(db, server.fetch);

      expect(r.awaitingParent, 0);
      expect((await db.select(db.projects).get()).single.clientId, lastClient);
    });
  });

  group('a row edited by another device mid-pull', () {
    test('only its newest version is applied, and it must resolve on its own',
        () async {
      // Pages are fetched at different times. If another device repoints p1 at a
      // new client between page 1 and a later page, the trigger re-stamps p1 with
      // a higher seq, so BOTH versions arrive. Keying acceptance by bare id would
      // let the old version's satisfiable client authorise applying the new
      // version, whose client is absent — an FK violation that fails the pass.
      var call = 0;
      Future<List<Map<String, dynamic>>> racingFetch(
          String table, int cursor, int limit) async {
        if (table != kTableProjects) return [];
        call++;
        if (call == 1) return [projectRow('p1', 'c-known', 10)];
        if (call == 2) return [projectRow('p1', 'c-brand-new', 20)];
        return [];
      }

      final clientId = await db.addClient(name: 'Known', defaultRate: 0);
      Future<List<Map<String, dynamic>>> fetch(
              String table, int cursor, int limit) =>
          table == kTableProjects
              ? racingFetch(table, cursor, limit).then((rows) => [
                    for (final r in rows)
                      r['client_id'] == 'c-known'
                          ? {...r, 'client_id': clientId}
                          : r,
                  ])
              : Future.value([]);

      final r = await pullAll(db, fetch);

      expect(r.awaitingParent, 1,
          reason: 'one row — the newest version — held, not two counted');
      expect(await db.select(db.projects).get(), isEmpty,
          reason: 'the stale version must not be applied in its place either');
      expect(await cursorFor(kTableProjects), lessThan(20));
    });

    test('applies the newest version when it does resolve', () async {
      final clientId = await db.addClient(name: 'Known', defaultRate: 0);
      var call = 0;
      Future<List<Map<String, dynamic>>> fetch(
          String table, int cursor, int limit) async {
        if (table != kTableProjects) return [];
        call++;
        if (call == 1) {
          return [
            {...projectRow('p1', clientId, 10), 'title': 'old'},
          ];
        }
        if (call == 2) {
          return [
            {...projectRow('p1', clientId, 20), 'title': 'new'},
          ];
        }
        return [];
      }

      await pullAll(db, fetch);

      expect((await db.select(db.projects).get()).single.title, 'new');
      expect(await cursorFor(kTableProjects), 20);
    });
  });

  group('failure isolation between tables', () {
    test('a poison row in a later table keeps earlier tables applied', () async {
      // One transaction for the whole delta would roll back clients too and
      // leave every cursor unmoved, so a single undecodable row would kill the
      // pull for ALL tables, permanently.
      // The poison row must be RESOLVABLE to reach the decoder at all — parent
      // resolution runs first, so an unresolvable row is skipped before decode.
      final clientId = await db.addClient(name: 'Local', defaultRate: 0);
      final projectId = await db.addProject(clientId: clientId, title: 'P');
      final server = fakeServer({
        kTableClients: [clientRow('c1', 1)],
        // `title` is decoded as a non-null String — this row throws in fromWire.
        kTableTasks: [
          {...taskRow('t1', projectId, 5), 'title': null},
        ],
      });

      await expectLater(pullAll(db, server.fetch), throwsA(anything));

      expect((await db.select(db.clients).get()).map((c) => c.id), contains('c1'),
          reason: 'the clients table committed before the bad row was reached');
      expect(await cursorFor(kTableClients), 1,
          reason: 'so the next pass resumes instead of restarting');
    });
  });

  group('rows whose parent is genuinely absent', () {
    test('are held back instead of throwing', () async {
      // Reachable in normal operation: #318 quarantines a rejected client push
      // on one device while its projects push fine, so other devices pull
      // children with no parent.
      final server = fakeServer({
        kTableClients: [clientRow('c1', 1)],
        kTableProjects: [
          projectRow('p1', 'c1', 2),
          projectRow('p2', 'missing', 3),
        ],
      });

      final r = await pullAll(db, server.fetch);

      expect(r.awaitingParent, 1);
      expect((await db.select(db.projects).get()).map((p) => p.id), ['p1']);
    });

    test('hold the cursor below them so a later pass re-offers them', () async {
      final server = fakeServer({
        kTableProjects: [projectRow('p1', 'missing', 7)],
        kTableClients: [clientRow('c1', 1)],
      });

      await pullAll(db, server.fetch);

      expect(await cursorFor(kTableProjects), lessThan(7),
          reason: 'never advances past the held row');
    });

    test('land on a later pass once the parent exists', () async {
      final server = fakeServer({
        kTableProjects: [projectRow('p1', 'c-late', 5)],
      });
      expect((await pullAll(db, server.fetch)).awaitingParent, 1);

      // The parent finally arrives (its push cleared on the other device).
      final server2 = fakeServer({
        kTableClients: [clientRow('c-late', 9)],
        kTableProjects: [projectRow('p1', 'c-late', 5)],
      });
      final r = await pullAll(db, server2.fetch);

      expect(r.awaitingParent, 0);
      expect((await db.select(db.projects).get()).single.id, 'p1');
      expect(await cursorFor(kTableProjects), 5);
    });

    test('a held parent holds its own children too', () async {
      // The chain must collapse: an unresolvable project makes its tasks
      // unresolvable, rather than letting a task through to violate the FK.
      final server = fakeServer({
        kTableProjects: [projectRow('p1', 'missing', 1)],
        kTableTasks: [taskRow('t1', 'p1', 2)],
      });

      final r = await pullAll(db, server.fetch);

      expect(r.awaitingParent, 2);
      expect(await db.select(db.tasks).get(), isEmpty);
    });

    test('a parent already held locally counts as resolved', () async {
      final clientId = await db.addClient(name: 'Local', defaultRate: 0);
      final server = fakeServer({
        kTableProjects: [projectRow('p1', clientId, 3)],
      });

      final r = await pullAll(db, server.fetch);

      expect(r.awaitingParent, 0);
      expect((await db.select(db.projects).get()).single.clientId, clientId);
    });

    test('a null nullable FK is satisfiable as-is', () async {
      final clientId = await db.addClient(name: 'Local', defaultRate: 0);
      final projectId = await db.addProject(clientId: clientId, title: 'P');
      final server = fakeServer({
        kTableTimeEntries: [
          {
            'id': 'e1',
            'org_id': 'org-1',
            'project_id': projectId,
            'task_id': null, // nullable — nothing to resolve
            'description': null,
            'started_at': t0.millisecondsSinceEpoch,
            'ended_at': t0.millisecondsSinceEpoch,
            'seconds': 60,
            'rate': null,
            'created_at': t0.millisecondsSinceEpoch,
            'updated_at': t0.millisecondsSinceEpoch,
            'deleted_at': null,
            'server_seq': 4,
          },
        ],
      });

      final r = await pullAll(db, server.fetch);

      expect(r.awaitingParent, 0);
      expect(await db.select(db.timeEntries).get(), hasLength(1));
    });
  });

  group('cursors', () {
    test('advance per table, independently', () async {
      final server = fakeServer({
        kTableClients: [clientRow('c1', 4)],
        kTableProjects: [projectRow('p1', 'c1', 9)],
      });

      await pullAll(db, server.fetch);

      expect(await cursorFor(kTableClients), 4);
      expect(await cursorFor(kTableProjects), 9);
      expect(await cursorFor(kTableTasks), 0, reason: 'no rows, no movement');
    });

    test('an empty delta is a no-op', () async {
      final server = fakeServer({});

      final r = await pullAll(db, server.fetch);

      expect((r.pulled, r.applied, r.awaitingParent), (0, 0, 0));
      expect(await cursorFor(kTableClients), 0);
    });

    test('re-pulling an already-applied row is a no-op under LWW', () async {
      // Why an over-conservative cursor is only ever wasted work.
      final server = fakeServer({kTableClients: [clientRow('c1', 1)]});
      expect((await pullAll(db, server.fetch)).applied, 1);

      await db.setSyncSetting(syncCursorKey(kTableClients), '0');
      final r = await pullAll(db, server.fetch);

      expect(r.pulled, 1);
      expect(r.applied, 0, reason: 'same clock — the remote does not win');
      expect(await db.select(db.clients).get(), hasLength(1));
    });
  });

  group('logo reconciliation', () {
    test('runs after the transaction, once per applied profile', () async {
      // It downloads from Storage; holding the delta's transaction open across
      // network I/O is what moving it out of the apply avoids.
      final reconciled = <String>[];
      final server = fakeServer({
        kTableProfiles: [
          {
            'id': 'pr1',
            'org_id': 'org-1',
            'name': 'Mine',
            'business_name': 'B',
            'logo_path': null,
            'logo_mime': null,
            'email': null,
            'phone': null,
            'website': null,
            'address': null,
            'abn': null,
            'payee_name': null,
            'bank_name': null,
            'bank_bsb': null,
            'bank_account': null,
            'swift': null,
            'payment_link': null,
            'currency': 'USD',
            'tax_label': null,
            'tax_rate': null,
            'is_default': 1,
            'template_id': null,
            'region': 'au',
            'iban': null,
            'sort_code': null,
            'routing_number': null,
            'institution_number': null,
            'transit_number': null,
            'payid': null,
            'show_bank': 1,
            'show_payment_link': 1,
            'show_tax': 1,
            'show_rate_column': 1,
            'show_time_column': 1,
            'reverse_charge': 0,
            'created_at': t0.millisecondsSinceEpoch,
            'updated_at': t0.millisecondsSinceEpoch,
            'deleted_at': null,
            'server_seq': 2,
          },
        ],
      });

      await pullAll(
        db,
        server.fetch,
        reconcileLogo: (RemoteProfile r) async => reconciled.add(r.id),
      );

      expect(reconciled, ['pr1']);
      expect(await db.select(db.profiles).get(), hasLength(1));
    });
  });
}
