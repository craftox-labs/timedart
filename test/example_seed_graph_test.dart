import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';

// #351 — sibling of #324's branding seed markers, for the first-run example
// content graph (Example Client + 2 projects + 5 tasks + 8 entries). Every
// fresh install mints it before it knows whether it is starting a new account
// or joining one that already has real content, so adopting and pushing it
// gave every device that ever joined the account its own copy of the demo.
//
// Unlike the branding seed this is a GRAPH linked by real FKs, so the marker
// must retire and enqueue as a unit: promoting a lone touched row while its
// parent stayed marked would push a child whose parent no device has ever
// received.

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    db.enableSyncOutbox = true;
  });
  tearDown(() => db.close());

  /// A row arriving from another device on the pull path: already org-stamped,
  /// created before this device existed — evidence the account holds its own
  /// real content, distinct from anything in the local example graph.
  Future<void> pullRemoteClient({String id = 'remote-client'}) => db
      .into(db.clients)
      .insert(ClientsCompanion.insert(
        id: Value(id),
        name: 'Remote Client',
        defaultRate: 50,
        orgId: const Value('org-1'),
      ));

  group('seed provenance', () {
    test('seedFirstRunExampleData records the whole graph', () async {
      await db.seedFirstRunExampleData();

      final clients = await db.select(db.clients).get();
      final projects = await db.select(db.projects).get();
      final tasks = await db.select(db.tasks).get();
      final entries = await db.select(db.timeEntries).get();
      expect(clients, hasLength(1));
      expect(projects, hasLength(2));
      expect(tasks, hasLength(5));
      expect(entries, hasLength(8));

      final graph = await db.exampleSeedGraph();
      expect(graph[kTableClients], clients.map((c) => c.id).toSet());
      expect(graph[kTableProjects], projects.map((p) => p.id).toSet());
      expect(graph[kTableTasks], tasks.map((t) => t.id).toSet());
      expect(graph[kTableTimeEntries], entries.map((e) => e.id).toSet());
    });

    test('a pre-existing install is never marked (the idempotent no-op path)',
        () async {
      await db.addClient(name: 'Mine', defaultRate: 90);
      await db.seedFirstRunExampleData(); // no-op: the DB isn't empty

      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue);
    });

    test('the seeded graph is never enqueued', () async {
      await db.seedFirstRunExampleData();

      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect(await db.outboxRowIds(kTableProjects), isEmpty);
      expect(await db.outboxRowIds(kTableTasks), isEmpty);
      expect(await db.outboxRowIds(kTableTimeEntries), isEmpty);
    });
  });

  group('adoption skips the unclaimed graph', () {
    test('adoptAllTables leaves every graph row org-less', () async {
      await db.seedFirstRunExampleData();

      final claimed = await db.adoptAllTables('org-1');

      expect(claimed, 0);
      for (final c in await db.select(db.clients).get()) {
        expect(c.orgId, isNull);
      }
      for (final p in await db.select(db.projects).get()) {
        expect(p.orgId, isNull);
      }
      for (final t in await db.select(db.tasks).get()) {
        expect(t.orgId, isNull);
      }
      for (final e in await db.select(db.timeEntries).get()) {
        expect(e.orgId, isNull);
      }
    });

    test('a genuinely local row (not in the graph) is still adopted',
        () async {
      await db.seedFirstRunExampleData();
      final mine = await db.addClient(name: 'Mine', defaultRate: 90);

      final claimed = await db.adoptOrphanClients('org-1');

      expect(claimed, 1);
      final row =
          await (db.select(db.clients)..where((c) => c.id.equals(mine)))
              .getSingle();
      expect(row.orgId, 'org-1');
    });
  });

  group('touching any row retires and enqueues the whole graph', () {
    test('editing one example entry promotes every row in the graph',
        () async {
      await db.seedFirstRunExampleData();
      final entries = await db.select(db.timeEntries).get();
      final touched = entries.first;

      await db.updateEntry(
        id: touched.id,
        projectId: touched.projectId,
        taskId: touched.taskId!,
        description: 'Edited by hand',
        startedAt: touched.startedAt,
        endedAt: touched.endedAt,
        seconds: touched.seconds,
      );

      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue,
          reason: 'the graph marker is retired as one unit');

      final clientIds =
          (await db.select(db.clients).get()).map((c) => c.id).toSet();
      final projectIds =
          (await db.select(db.projects).get()).map((p) => p.id).toSet();
      final taskIds =
          (await db.select(db.tasks).get()).map((t) => t.id).toSet();
      final entryIds =
          entries.map((e) => e.id).toSet(); // all 8, not just the one edited

      expect((await db.outboxRowIds(kTableClients)).toSet(), clientIds);
      expect((await db.outboxRowIds(kTableProjects)).toSet(), projectIds);
      expect((await db.outboxRowIds(kTableTasks)).toSet(), taskIds);
      expect((await db.outboxRowIds(kTableTimeEntries)).toSet(), entryIds);
    });

    test('promoted rows adopt normally afterwards', () async {
      await db.seedFirstRunExampleData();
      final entries = await db.select(db.timeEntries).get();
      final touched = entries.first;
      await db.updateEntry(
        id: touched.id,
        projectId: touched.projectId,
        taskId: touched.taskId!,
        description: 'Mine now',
        startedAt: touched.startedAt,
        endedAt: touched.endedAt,
        seconds: touched.seconds,
      );

      final claimed = await db.adoptAllTables('org-1');

      expect(claimed, 1 + 2 + 5 + 8);
    });

    test('an unrelated write does not touch the graph', () async {
      await db.seedFirstRunExampleData();

      final mine = await db.addClient(name: 'Mine', defaultRate: 90);

      final graph = await db.exampleSeedGraph();
      expect(graph[kTableClients], hasLength(1));
      expect(graph[kTableProjects], hasLength(2));
      expect(graph[kTableTasks], hasLength(5));
      expect(graph[kTableTimeEntries], hasLength(8));
      // Only the genuinely new row pushes — the graph itself stays unenqueued.
      expect(await db.outboxRowIds(kTableClients), [mine]);
    });

    test(
        'a genuinely new task under a still-marked seed project promotes the '
        'whole graph', () async {
      // A real, authored task filed under "Example Project" is not itself in
      // the graph, so checking only the touched row's own id would miss this:
      // the task would push fine while its parent project stayed marked and
      // unpushed, leaving an FK no other device could ever resolve.
      await db.seedFirstRunExampleData();
      final projectA = (await db.select(db.projects).get())
          .firstWhere((p) => p.title == 'Example Project')
          .id;

      final newTask = await db.addTask(projectId: projectA, title: 'Mine');

      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue,
          reason: 'the parent touch promotes the whole graph');
      expect(await db.outboxRowIds(kTableProjects), contains(projectA));
      expect(await db.outboxRowIds(kTableTasks), contains(newTask));
    });

    test(
        'a genuinely new entry under a still-marked seed project+task '
        'promotes the whole graph', () async {
      await db.seedFirstRunExampleData();
      final projects = await db.select(db.projects).get();
      final projectA = projects.firstWhere((p) => p.title == 'Example Project').id;
      final taskA = (await db.select(db.tasks).get())
          .firstWhere((t) => t.projectId == projectA)
          .id;

      await db.addEntry(
        projectId: projectA,
        taskId: taskA,
        startedAt: DateTime(2026, 1, 1),
        endedAt: DateTime(2026, 1, 1, 1),
        seconds: 3600,
      );

      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue);
      expect(await db.outboxRowIds(kTableProjects), contains(projectA));
      expect(await db.outboxRowIds(kTableTasks), contains(taskA));
    });

    test('moving a real project onto a still-marked seed client promotes it',
        () async {
      await db.seedFirstRunExampleData();
      final seedClientId =
          (await db.select(db.clients).get()).single.id;
      final myClient = await db.addClient(name: 'Mine', defaultRate: 90);
      final myProject = await db.addProject(clientId: myClient, title: 'P');
      // Fold the graph's own clean-slate outbox aside so the assertion below
      // is about the move, not the prior writes.
      await db.clearOutbox(kTableClients, [myClient]);
      await db.clearOutbox(kTableProjects, [myProject]);

      await db.updateProject(
        id: myProject,
        clientId: seedClientId,
        title: 'P',
      );

      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue);
      expect(await db.outboxRowIds(kTableClients), contains(seedClientId));
    });
  });

  group('discardUnclaimedExampleSeedGraph', () {
    test('tombstones the whole graph once the account delivers real content',
        () async {
      await db.seedFirstRunExampleData();
      await pullRemoteClient();

      final removed = await db.discardUnclaimedExampleSeedGraph();

      expect(removed, 1 + 2 + 5 + 8);
      for (final c in await db.select(db.clients).get()) {
        if (c.id == 'remote-client') continue;
        expect(c.deletedAt, isNotNull);
      }
      for (final p in await db.select(db.projects).get()) {
        expect(p.deletedAt, isNotNull);
      }
      for (final t in await db.select(db.tasks).get()) {
        expect(t.deletedAt, isNotNull);
      }
      for (final e in await db.select(db.timeEntries).get()) {
        expect(e.deletedAt, isNotNull);
      }
      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue);
      // A plain local delete — never pushed, so nothing is enqueued.
      expect(await db.outboxRowIds(kTableClients), isEmpty);
      expect(await db.outboxRowIds(kTableTimeEntries), isEmpty);
    });

    test('keeps the graph while it is the only content on the account',
        () async {
      await db.seedFirstRunExampleData();

      final removed = await db.discardUnclaimedExampleSeedGraph();

      expect(removed, 0);
      for (final c in await db.select(db.clients).get()) {
        expect(c.deletedAt, isNull);
      }
      final graph = await db.exampleSeedGraph();
      expect(graph[kTableClients], hasLength(1));
    });

    test('counts only rows a restore left behind, not the whole marker',
        () async {
      await db.seedFirstRunExampleData();
      await pullRemoteClient();
      final realClientId = (await db.select(db.clients).get())
          .firstWhere((c) => c.id != 'remote-client')
          .id;
      // Simulate a restore that replaced the content tables with a snapshot
      // taken before the seed existed: the marker (device-local app_settings)
      // now names a client id that no longer exists alongside the real one.
      await db.into(db.appSettings).insertOnConflictUpdate(
            AppSettingsCompanion(
              key: const Value('example_seed_client_ids'),
              value: Value('$realClientId,vanished-client'),
              updatedAt: Value(DateTime.now()),
            ),
          );

      final removed = await db.discardUnclaimedExampleSeedGraph();

      // 1 client (the real one) + 2 projects + 5 tasks + 8 entries — NOT 2
      // clients, which an unconditional `ids.length` would have reported.
      expect(removed, 1 + 2 + 5 + 8);
      final graph = await db.exampleSeedGraph();
      expect(graph.values.every((ids) => ids.isEmpty), isTrue);
    });

    test('is a no-op once the graph has already been promoted', () async {
      await db.seedFirstRunExampleData();
      final entries = await db.select(db.timeEntries).get();
      final touched = entries.first;
      await db.updateEntry(
        id: touched.id,
        projectId: touched.projectId,
        taskId: touched.taskId!,
        description: 'Mine now',
        startedAt: touched.startedAt,
        endedAt: touched.endedAt,
        seconds: touched.seconds,
      );
      await pullRemoteClient();

      final removed = await db.discardUnclaimedExampleSeedGraph();

      expect(removed, 0);
      for (final c in await db.select(db.clients).get()) {
        if (c.id == 'remote-client') continue;
        expect(c.deletedAt, isNull, reason: 'already real user data now');
      }
    });
  });
}
