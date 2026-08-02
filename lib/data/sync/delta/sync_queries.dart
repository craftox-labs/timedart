import 'package:drift/drift.dart';

import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/active_timer_wire.dart';
import 'package:timedart/data/sync/delta/client_wire.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/profile_wire.dart';
import 'package:timedart/data/sync/delta/project_wire.dart';
import 'package:timedart/data/sync/delta/task_wire.dart';
import 'package:timedart/data/sync/delta/template_wire.dart';
import 'package:timedart/data/sync/delta/time_entry_wire.dart';

// Phase 5 delta-sync (#294) — the database seam for sync, kept OUT of the giant
// database.dart as an extension so all delta code stays under
// lib/data/sync/delta/. These are the DB operations sync needs that the normal
// CRUD surface doesn't expose, now spanning all four content tables (5b):
//
//   • outboxRowIds / clearOutbox — the dirty-tracker read/ack. The push set is
//                       the ids queued in `sync_outbox` for a table (marked at
//                       the write choke-point via AppDatabase.markDirtyForSync);
//                       cleared on push-ack. Replaces 5a's `updatedAt` watermark.
//   • {clients,projects,tasks,timeEntries}ByIds — fetch the CURRENT state (incl.
//                       tombstones) of the queued rows to build the push payload.
//   • xByIdIncludingDeleted — the local match for a pulled id, tombstones
//                       included, for the LWW comparison.
//   • applyRemoteX — the `fromRemote` write path: upsert a pulled row WITHOUT
//                       re-stamping `updatedAt` (echo-free) AND without enqueuing
//                       into the outbox (the structural echo guard). The normal
//                       CRUD always bumps updatedAt + enqueues.
//   • adoptOrphanX — stamp org_id on offline-created rows at first sign-in,
//                       bumping updatedAt and enqueuing them so they push.
//   • rehomeAllTables — the narrow counterpart used only by the stale-org
//                       recovery (#340): move rows off one specific known-wrong
//                       org, never "any org that isn't mine" (#317).

extension DeltaSyncQueries on AppDatabase {
  // ── Outbox (dirty-tracker) ─────────────────────────────────────────────────

  /// The row ids queued for [table] in the outbox — the push set for this table.
  /// Quarantined rows (permanently rejected, see [quarantineOutboxRow]) are
  /// excluded: they'd fail identically every pass, so re-pushing them only
  /// wedges sync. They rejoin the push set when edited again (which clears the
  /// quarantine via [AppDatabase.markDirtyForSync]).
  Future<List<String>> outboxRowIds(String table) => (selectOnly(syncOutbox)
        ..addColumns([syncOutbox.rowId])
        ..where(syncOutbox.targetTable.equals(table) &
            syncOutbox.quarantinedAt.isNull()))
      .map((r) => r.read(syncOutbox.rowId)!)
      .get();

  /// Quarantine a permanently-rejected outbox row (#318): it stays in the
  /// outbox but is excluded from [outboxRowIds], so one poison row can't wedge
  /// every pass. Records the failure time + [error] (for the details dialog).
  ///
  /// [queuedBefore] guards the same TOCTOU race as [clearOutbox]: only
  /// quarantine a row still queued as of the pass snapshot. A concurrent
  /// re-edit during the network round-trip re-enqueues the row with a fresh
  /// `queuedAt` (and clears any quarantine); without the guard we'd wrongly
  /// re-quarantine that newer, unpushed state. Omit it to quarantine
  /// unconditionally (tests).
  Future<void> quarantineOutboxRow(
    String table,
    String id,
    String error, {
    DateTime? queuedBefore,
  }) async {
    await (update(syncOutbox)
          ..where((o) {
            final base = o.targetTable.equals(table) & o.rowId.equals(id);
            return queuedBefore == null
                ? base
                : base & o.queuedAt.isSmallerThanValue(queuedBefore);
          }))
        .write(SyncOutboxCompanion(
      quarantinedAt: Value(DateTime.now()),
      lastError: Value(error),
    ));
  }

  /// How many rows are currently quarantined (stuck) across all tables —
  /// surfaced to the maintainer as "N rows couldn't sync".
  Future<int> quarantinedOutboxCount() async =>
      (await (selectOnly(syncOutbox)
                ..addColumns([syncOutbox.rowId])
                ..where(syncOutbox.quarantinedAt.isNotNull()))
              .get())
          .length;

  /// The quarantined rows `(table, rowId, error)`, oldest first, for the Sync
  /// details dialog.
  Future<List<({String table, String rowId, String? error})>>
      quarantinedOutboxRows() async {
    final rows = await (select(syncOutbox)
          ..where((o) => o.quarantinedAt.isNotNull())
          ..orderBy([(o) => OrderingTerm(expression: o.quarantinedAt)]))
        .get();
    return [
      for (final r in rows)
        (table: r.targetTable, rowId: r.rowId, error: r.lastError),
    ];
  }

  /// Clear the outbox entries for [table]/[ids] after a successful push. Partial
  /// failure just leaves the rest queued for the next pass.
  ///
  /// [queuedBefore] guards a TOCTOU race: `_push` reads the ids, then awaits the
  /// network, and a *concurrent local edit* during that await re-enqueues one of
  /// those ids (bumping its `queuedAt`) — its new state hasn't been pushed. By
  /// clearing only rows whose `queuedAt` is strictly before the pass's snapshot,
  /// such a re-queued row survives the clear and pushes next pass, instead of
  /// being silently dropped. Omit it to clear unconditionally (tests).
  Future<void> clearOutbox(
    String table,
    Iterable<String> ids, {
    DateTime? queuedBefore,
  }) async {
    final list = ids.toList();
    if (list.isEmpty) return;
    await (delete(syncOutbox)
          ..where((o) {
            final base = o.targetTable.equals(table) & o.rowId.isIn(list);
            return queuedBefore == null
                ? base
                : base & o.queuedAt.isSmallerThanValue(queuedBefore);
          }))
        .go();
  }

  // ── Push reads: current state of queued rows (tombstones included) ──────────

  Future<List<Client>> clientsByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(clients)..where((c) => c.id.isIn(list))).get();
  }

  Future<List<Project>> projectsByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(projects)..where((p) => p.id.isIn(list))).get();
  }

  Future<List<Task>> tasksByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(tasks)..where((t) => t.id.isIn(list))).get();
  }

  Future<List<TimeEntry>> timeEntriesByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(timeEntries)..where((e) => e.id.isIn(list))).get();
  }

  Future<List<ActiveTimer>> activeTimersByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(activeTimers)..where((t) => t.id.isIn(list))).get();
  }

  Future<List<InvoiceTemplate>> templatesByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(templates)..where((t) => t.id.isIn(list))).get();
  }

  Future<List<InvoiceProfile>> profilesByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return Future.value(const []);
    return (select(profiles)..where((p) => p.id.isIn(list))).get();
  }

  // ── Pull: local match for LWW (tombstones NOT filtered) ─────────────────────
  // Unlike the app's getters these do NOT filter `deletedAt IS NULL` — LWW must
  // compare against a locally-deleted row too, so a remote un-delete (or a
  // staler remote delete) resolves correctly.

  Future<Client?> clientByIdIncludingDeleted(String id) =>
      (select(clients)..where((c) => c.id.equals(id))).getSingleOrNull();

  Future<Project?> projectByIdIncludingDeleted(String id) =>
      (select(projects)..where((p) => p.id.equals(id))).getSingleOrNull();

  Future<Task?> taskByIdIncludingDeleted(String id) =>
      (select(tasks)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<TimeEntry?> timeEntryByIdIncludingDeleted(String id) =>
      (select(timeEntries)..where((e) => e.id.equals(id))).getSingleOrNull();

  Future<ActiveTimer?> activeTimerByIdIncludingDeleted(String id) =>
      (select(activeTimers)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<InvoiceTemplate?> templateByIdIncludingDeleted(String id) =>
      (select(templates)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<InvoiceProfile?> profileByIdIncludingDeleted(String id) =>
      (select(profiles)..where((p) => p.id.equals(id))).getSingleOrNull();

  // ── Apply (fromRemote): full-row upsert keyed by `id`, remote clock verbatim ─
  // Idempotent (upsert by PK) and echo-free (equal `updatedAt` round-trips to a
  // LWW no-op). Crucially these do NOT enqueue into the outbox — that is the
  // structural echo guard. Callers gate on decide*MergeFor first; these write.

  Future<void> applyRemoteClient(RemoteClient remote) =>
      into(clients).insertOnConflictUpdate(remote.toCompanion());

  Future<void> applyRemoteProject(RemoteProject remote) =>
      into(projects).insertOnConflictUpdate(remote.toCompanion());

  Future<void> applyRemoteTask(RemoteTask remote) =>
      into(tasks).insertOnConflictUpdate(remote.toCompanion());

  Future<void> applyRemoteTimeEntry(RemoteTimeEntry remote) =>
      into(timeEntries).insertOnConflictUpdate(remote.toCompanion());

  Future<void> applyRemoteActiveTimer(RemoteActiveTimer remote) =>
      into(activeTimers).insertOnConflictUpdate(remote.toCompanion());

  Future<void> applyRemoteTemplate(RemoteTemplate remote) =>
      into(templates).insertOnConflictUpdate(remote.toCompanion());

  // NB: RemoteProfile.toCompanion() omits the `logo` BLOB (Value.absent) — so
  // this never clobbers a local logo; the bytes reconcile via Storage (#320).
  Future<void> applyRemoteProfile(RemoteProfile remote) =>
      into(profiles).insertOnConflictUpdate(remote.toCompanion());

  // ── Logo replication helpers (#320) — NON-enqueuing, NON-clocked writes ────
  // These reconcile the local logo BLOB/path with Storage during a sync pass.
  // They must NOT bump `updatedAt` (would restart LWW) and must NOT enqueue
  // (would echo) — like the `fromRemote` apply path. They touch only the
  // logo-carrying columns.

  /// Persist the Storage [path] a just-uploaded local logo now lives at (or
  /// null to clear a stale path when the logo was removed), without bumping the
  /// clock or enqueuing (push-side, after upload/removal).
  Future<void> setLocalLogoPath(String profileId, String? path) =>
      (update(profiles)..where((p) => p.id.equals(profileId)))
          .write(ProfilesCompanion(logoPath: Value(path)));

  /// Write logo [bytes] (and [mime]) fetched from Storage into the local BLOB,
  /// without bumping the clock or enqueuing (pull-side, fetch-on-miss).
  Future<void> setLocalLogoBytes(
    String profileId,
    Uint8List bytes,
    String? mime,
  ) =>
      (update(profiles)..where((p) => p.id.equals(profileId))).write(
        ProfilesCompanion(logo: Value(bytes), logoMime: Value(mime)),
      );

  /// Clear the local logo BLOB (remote says there's no logo now), without
  /// bumping the clock or enqueuing.
  Future<void> clearLocalLogo(String profileId) =>
      (update(profiles)..where((p) => p.id.equals(profileId))).write(
        const ProfilesCompanion(
          logo: Value<Uint8List?>(null),
          logoMime: Value<String?>(null),
        ),
      );

  // ── Adoption (sign-in) ───────────────────────────────────────────────────────
  // Claim local rows for [orgId]: stamp it onto rows that have NO org — created
  // before the user ever signed in (used the app locally before subscribing).
  // Bumps `updatedAt` and enqueues each so the data joins the signed-in account
  // on the next push. This is the endgame contract: your local-only work becomes
  // your account's data and syncs, with zero migration.
  //
  // Deliberately does NOT touch rows already stamped to a DIFFERENT real org
  // (#317). Adoption used to claim those too, so that whatever account you
  // signed into swallowed everything on the device. That was right while an
  // anon→real-account upgrade could leave cross-org rows behind, but anonymous
  // sessions are gone ([DeltaAuthService.signOut] never falls back to one), so
  // the only way a different-org row exists now is that it belongs to someone
  // else's account (or to another org of yours). Re-homing it would push one
  // account's data into another. Those rows stay put, local and unpushed.
  //
  // The one legitimate need to move rows OFF a wrong org — the stale cached
  // org_id of #340 — is served by [rehomeAllTables], which targets that one
  // known-wrong org by id instead of "anything that isn't mine".
  //
  // Non-destructive — only `org_id`/`updatedAt` change. Reads the ids FIRST (so
  // they can be enqueued), then updates, then marks them dirty. Returns the
  // number of rows claimed.

  /// Content adoption also skips the still-unclaimed first-run example graph
  /// (#351) — the client/projects/tasks/entries [AppDatabase.seedFirstRunExampleData]
  /// mints before the device knows whether it is starting an account or
  /// joining one. See [AppDatabase.exampleSeedGraph].
  Future<int> adoptOrphanClients(String orgId) async => _adoptOrphans(
      clients, clients.id, clients.orgId, orgId,
      (o, now) => ClientsCompanion(orgId: Value(o), updatedAt: Value(now)),
      exceptIds: (await exampleSeedGraph())[clients.actualTableName]);

  Future<int> adoptOrphanProjects(String orgId) async => _adoptOrphans(
      projects, projects.id, projects.orgId, orgId,
      (o, now) => ProjectsCompanion(orgId: Value(o), updatedAt: Value(now)),
      exceptIds: (await exampleSeedGraph())[projects.actualTableName]);

  Future<int> adoptOrphanTasks(String orgId) async => _adoptOrphans(
      tasks, tasks.id, tasks.orgId, orgId,
      (o, now) => TasksCompanion(orgId: Value(o), updatedAt: Value(now)),
      exceptIds: (await exampleSeedGraph())[tasks.actualTableName]);

  Future<int> adoptOrphanTimeEntries(String orgId) async => _adoptOrphans(
      timeEntries, timeEntries.id, timeEntries.orgId, orgId,
      (o, now) => TimeEntriesCompanion(orgId: Value(o), updatedAt: Value(now)),
      exceptIds: (await exampleSeedGraph())[timeEntries.actualTableName]);

  Future<int> adoptOrphanActiveTimers(String orgId) => _adoptOrphans(
      activeTimers, activeTimers.id, activeTimers.orgId, orgId,
      (o, now) => ActiveTimersCompanion(orgId: Value(o), updatedAt: Value(now)));

  /// Branding adoption skips the still-unclaimed first-run seed (#324): every
  /// fresh install mints an identical default template + profile before it knows
  /// whether it is starting an account or joining one, so claiming them here is
  /// what pushed a second `is_default` row at an existing account. An untouched
  /// seed stays org-less and local; editing it retires the marker and it is
  /// adopted like anything else. See [AppDatabase.seedTemplateId].
  Future<int> adoptOrphanTemplates(String orgId) async {
    final seed = await seedTemplateId();
    return _adoptOrphans(
        templates, templates.id, templates.orgId, orgId,
        (o, now) => TemplatesCompanion(orgId: Value(o), updatedAt: Value(now)),
        exceptIds: seed == null ? null : {seed});
  }

  Future<int> adoptOrphanProfiles(String orgId) async {
    final seed = await seedProfileId();
    return _adoptOrphans(
        profiles, profiles.id, profiles.orgId, orgId,
        (o, now) => ProfilesCompanion(orgId: Value(o), updatedAt: Value(now)),
        exceptIds: seed == null ? null : {seed});
  }

  /// Adopt every content table onto [orgId] in one call — the sign-in path
  /// ([DeltaAuthService.resolveOrgAndAdopt]). The 7-table list lives here once so
  /// no caller can hand-write a shorter one: a table missing from the list would
  /// be a silent sync hole. Returns the total rows claimed.
  Future<int> adoptAllTables(String orgId) async {
    var claimed = 0;
    claimed += await adoptOrphanClients(orgId);
    claimed += await adoptOrphanProjects(orgId);
    claimed += await adoptOrphanTasks(orgId);
    claimed += await adoptOrphanTimeEntries(orgId);
    claimed += await adoptOrphanActiveTimers(orgId); // #300
    claimed += await adoptOrphanTemplates(orgId); // #320
    claimed += await adoptOrphanProfiles(orgId); // #320
    return claimed;
  }

  /// Move every content row sitting on [staleOrg] onto [actualOrg] — the #340
  /// stale-cached-org recovery, and the ONLY path allowed to take a row off an
  /// org it is already stamped with.
  ///
  /// Scoped to the one org the caller has just disproved (the cache value the
  /// server rejected), never "every row that isn't [actualOrg]". On a device that
  /// also holds another account's rows — or another org of the same user's — the
  /// broad form would sweep those into the signing-in account (#317). Rows on any
  /// third org are untouched here by construction.
  ///
  /// A null/empty [staleOrg] means the cache had never been resolved, so there is
  /// no wrong stamp to undo — the rows needing a home are the org-less ones, and
  /// this degrades to plain [adoptAllTables]. Returns the total rows moved.
  Future<int> rehomeAllTables(String? staleOrg, String actualOrg) async {
    if (staleOrg == null || staleOrg.isEmpty) return adoptAllTables(actualOrg);
    if (staleOrg == actualOrg) return 0;
    var moved = 0;
    moved += await _rehome(
        clients,
        clients.id,
        clients.orgId,
        staleOrg,
        actualOrg,
        (o, now) => ClientsCompanion(orgId: Value(o), updatedAt: Value(now)));
    moved += await _rehome(
        projects,
        projects.id,
        projects.orgId,
        staleOrg,
        actualOrg,
        (o, now) => ProjectsCompanion(orgId: Value(o), updatedAt: Value(now)));
    moved += await _rehome(tasks, tasks.id, tasks.orgId, staleOrg, actualOrg,
        (o, now) => TasksCompanion(orgId: Value(o), updatedAt: Value(now)));
    moved += await _rehome(
        timeEntries,
        timeEntries.id,
        timeEntries.orgId,
        staleOrg,
        actualOrg,
        (o, now) =>
            TimeEntriesCompanion(orgId: Value(o), updatedAt: Value(now)));
    moved += await _rehome(
        activeTimers,
        activeTimers.id,
        activeTimers.orgId,
        staleOrg,
        actualOrg,
        (o, now) =>
            ActiveTimersCompanion(orgId: Value(o), updatedAt: Value(now)));
    moved += await _rehome(
        templates,
        templates.id,
        templates.orgId,
        staleOrg,
        actualOrg,
        (o, now) => TemplatesCompanion(orgId: Value(o), updatedAt: Value(now)));
    moved += await _rehome(
        profiles,
        profiles.id,
        profiles.orgId,
        staleOrg,
        actualOrg,
        (o, now) => ProfilesCompanion(orgId: Value(o), updatedAt: Value(now)));
    return moved;
  }

  /// Drop outbox entries for rows stamped to a real org other than [activeOrg].
  ///
  /// Adoption no longer claims those rows (#317), but they can still be sitting
  /// in the outbox from the previous account's session — sign-out clears the
  /// identity cache, not the dirty-tracker ([clearSyncIdentityState]). Left
  /// queued, the next account pushes them, RLS rejects each one (42501), and #318
  /// parks them: the new user sees "N rows couldn't sync" for data that is not
  /// theirs and that they have no way to fix.
  ///
  /// Org-conditional on purpose, not a blanket wipe: signing back into the SAME
  /// account must keep that account's pending pushes. Only rows whose org is
  /// non-null AND different from [activeOrg] are dequeued. The rows themselves
  /// are untouched — they stay local, just not queued. Returns the entries
  /// dropped.
  ///
  /// KNOWN GAP (#344): dequeuing is one-way. If account A had unpushed edits, B
  /// signs in (dropping them from the queue) and A signs back in, adoption won't
  /// re-enqueue them — adoption only claims org-less rows — so A's edits stay
  /// local and silently never sync. Accepted: only reachable on a shared device,
  /// and the alternative before #317 was converging via a cross-account leak.
  /// The fix when shared devices matter is a push-time org filter instead of a
  /// prune, so entries survive the round-trip; see #344.
  Future<int> pruneOutboxForOtherOrgs(String activeOrg) async {
    var dropped = 0;
    dropped += await _pruneTable(
        kTableClients, clients, clients.id, clients.orgId, activeOrg);
    dropped += await _pruneTable(
        kTableProjects, projects, projects.id, projects.orgId, activeOrg);
    dropped +=
        await _pruneTable(kTableTasks, tasks, tasks.id, tasks.orgId, activeOrg);
    dropped += await _pruneTable(kTableTimeEntries, timeEntries,
        timeEntries.id, timeEntries.orgId, activeOrg);
    dropped += await _pruneTable(kTableActiveTimers, activeTimers,
        activeTimers.id, activeTimers.orgId, activeOrg);
    dropped += await _pruneTable(
        kTableTemplates, templates, templates.id, templates.orgId, activeOrg);
    dropped += await _pruneTable(
        kTableProfiles, profiles, profiles.id, profiles.orgId, activeOrg);
    return dropped;
  }

  /// Dequeue one table's off-org rows.
  ///
  /// The off-org ids go in as a SUBQUERY, not as a materialised `IN (?, ?, …)`
  /// list. Binding one variable per row caps out at SQLite's
  /// `SQLITE_MAX_VARIABLE_NUMBER` (32766) and throws "too many SQL variables" —
  /// measured: fine at 5k rows, throws at 40k. This runs every sync pass, so the
  /// input is whatever the device holds, not something the caller sizes. Two
  /// bound variables now, regardless of row count.
  Future<int> _pruneTable<T extends Table, R>(
    String name,
    TableInfo<T, R> table,
    GeneratedColumn<String> idCol,
    GeneratedColumn<String> orgCol,
    String activeOrg,
  ) {
    final offOrg = selectOnly(table)
      ..addColumns([idCol])
      ..where(orgCol.isNotNull() & orgCol.equals(activeOrg).not());
    return (delete(syncOutbox)
          ..where(
              (o) => o.targetTable.equals(name) & o.rowId.isInQuery(offOrg)))
        .go();
  }

  /// Shared re-home body — same shape as [_adoptOrphans] but matching one exact
  /// org rather than "no org".
  Future<int> _rehome<T extends Table, R>(
    TableInfo<T, R> table,
    GeneratedColumn<String> idCol,
    GeneratedColumn<String> orgCol,
    String staleOrg,
    String actualOrg,
    Insertable<R> Function(String orgId, DateTime now) companionFor,
  ) =>
      transaction(() async {
        final onStale = orgCol.equals(staleOrg);
        final ids = await (selectOnly(table)
              ..addColumns([idCol])
              ..where(onStale))
            .map((r) => r.read(idCol)!)
            .get();
        if (ids.isEmpty) return 0;
        await (update(table)..where((_) => onStale))
            .write(companionFor(actualOrg, DateTime.now()));
        await markDirtyForSync(table.actualTableName, ids);
        return ids.length;
      });

  /// Shared adoption body. [companionFor] builds the table's companion from the
  /// (orgId, now) pair — the one per-table bit the generic can't express.
  /// [exceptId], when given, is held back from the claim: the branding tables
  /// pass their unclaimed first-run seed id (#324).
  Future<int> _adoptOrphans<T extends Table, R>(
    TableInfo<T, R> table,
    GeneratedColumn<String> idCol,
    GeneratedColumn<String> orgCol,
    String orgId,
    Insertable<R> Function(String orgId, DateTime now) companionFor, {
    Set<String>? exceptIds,
  }) =>
      transaction(() async {
        // Org-less rows only. A row already stamped to a different real org
        // belongs to another account (or another org of this user's) and is left
        // alone — see the section comment and [rehomeAllTables] (#317).
        final orgLess = (exceptIds == null || exceptIds.isEmpty)
            ? orgCol.isNull()
            : orgCol.isNull() & idCol.isIn(exceptIds).not();
        final ids = await (selectOnly(table)
              ..addColumns([idCol])
              ..where(orgLess))
            .map((r) => r.read(idCol)!)
            .get();
        if (ids.isEmpty) return 0;
        await (update(table)..where((_) => orgLess))
            .write(companionFor(orgId, DateTime.now()));
        await markDirtyForSync(table.actualTableName, ids);
        return ids.length;
      });

  // ── Sync-local key/value (device-local `app_settings`, never synced) ──
  // Own accessors rather than database.dart's private _getSetting/_setSetting,
  // so the whole delta layer stays in lib/data/sync/delta/.

  /// Read a `sync.`-namespaced setting, or null if unset.
  Future<String?> syncSetting(String key) async =>
      (await (select(appSettings)..where((s) => s.key.equals(key)))
              .getSingleOrNull())
          ?.value;

  /// Upsert a `sync.`-namespaced setting.
  Future<void> setSyncSetting(String key, String value) =>
      into(appSettings).insertOnConflictUpdate(
        AppSettingsCompanion(
          key: Value(key),
          value: Value(value),
          updatedAt: Value(DateTime.now()),
        ),
      );

  /// Whether [table] holds a row with [id] — tombstones included, since a
  /// tombstoned parent still satisfies a foreign key.
  ///
  /// Used by the pull's parent resolution (#350) to tell "this row's FK parent is
  /// already here" from "it isn't, and isn't arriving in this delta either".
  Future<bool> rowExistsForSync(String table, String id) async {
    final target = <String, TableInfo<Table, dynamic>>{
      kTableClients: clients,
      kTableProjects: projects,
      kTableTasks: tasks,
      kTableTimeEntries: timeEntries,
      kTableActiveTimers: activeTimers,
      kTableTemplates: templates,
      kTableProfiles: profiles,
    }[table];
    if (target == null) throw ArgumentError('not a synced table: $table');
    final idCol = target.columnsByName['id']! as GeneratedColumn<String>;
    final rows = await (selectOnly(target)
          ..addColumns([idCol])
          ..where(idCol.equals(id))
          ..limit(1))
        .get();
    return rows.isNotEmpty;
  }

  /// Demote every `is_default` row that isn't the deterministic winner, for both
  /// profiles and templates (#345). Returns the rows demoted.
  ///
  /// `is_default` is a singleton invariant stored as a per-row boolean.
  /// [AppDatabase.setDefaultProfile] and its template twin uphold it in a
  /// transaction, but the pull path upserts row-by-row and cannot — so a device
  /// that seeds its own defaults (every fresh install does, via
  /// [AppDatabase.ensureInvoiceDefaults]) pushes a second `is_default` row that
  /// everyone else pulls. Under LWW a local demote is then silently reverted by
  /// any later remote write to the other row, which is what makes "set mine as
  /// default" appear not to stick.
  ///
  /// The winner is the earliest `createdAt` (`id` as tiebreak), matching
  /// [AppDatabase.defaultProfile] / [AppDatabase.defaultTemplate]. It favours the
  /// original profile over one seeded later by a fresh install — the actual
  /// failure mode — and it is computed from replicated fields, so every device
  /// picks the same row unprompted.
  ///
  /// Deliberately does NOT enqueue the demotions and does NOT bump `updatedAt`.
  /// This is a device-local repair, not an assertion of truth: enqueueing would
  /// have two devices pushing contradictory demotions at each other, and a
  /// bumped `updatedAt` would win the next LWW comparison and propagate the
  /// repair as if the user had chosen it. An explicit `setDefault*` still writes
  /// the real intent and replicates normally — and once it has, this is a no-op.
  Future<int> repairDefaultSingletons() => transaction(() async {
        var demoted = 0;
        demoted += await _demoteNonWinners(
          profiles,
          profiles.id,
          profiles.isDefault,
          profiles.createdAt,
          profiles.deletedAt,
          (ids) => (update(profiles)..where((p) => p.id.isIn(ids)))
              .write(const ProfilesCompanion(isDefault: Value(false))),
        );
        demoted += await _demoteNonWinners(
          templates,
          templates.id,
          templates.isDefault,
          templates.createdAt,
          templates.deletedAt,
          (ids) => (update(templates)..where((t) => t.id.isIn(ids)))
              .write(const TemplatesCompanion(isDefault: Value(false))),
        );
        return demoted;
      });

  /// Shared body for [repairDefaultSingletons]: find the live `is_default` rows,
  /// keep the first by (`createdAt`, `id`), demote the rest.
  Future<int> _demoteNonWinners<T extends Table, R>(
    TableInfo<T, R> table,
    GeneratedColumn<String> idCol,
    GeneratedColumn<bool> defaultCol,
    GeneratedColumn<DateTime> createdCol,
    GeneratedColumn<DateTime> deletedCol,
    Future<int> Function(List<String> ids) demote,
  ) async {
    final ids = await (selectOnly(table)
          ..addColumns([idCol])
          ..where(defaultCol.equals(true) & deletedCol.isNull())
          ..orderBy([
            OrderingTerm.asc(createdCol),
            OrderingTerm.asc(idCol),
          ]))
        .map((r) => r.read(idCol)!)
        .get();
    if (ids.length < 2) return 0;
    final losers = ids.sublist(1);
    await demote(losers);
    return losers.length;
  }

  /// Drop the identity-scoped sync state: the cached `org_id` and every table's
  /// pull cursor. Called on any account change (email sign-in, sign-out) — the
  /// next pass then re-resolves the org from `memberships` and re-pulls from
  /// seq 0. Without this a new account would inherit the previous org's cached
  /// id and its high-water cursor, so it would push under the wrong org and skip
  /// its own lower-seq rows. Leaves `kSyncEnabled` (a device opt-in, not
  /// identity) and local content rows (no wipe on sign-out) untouched.
  Future<void> clearSyncIdentityState() => transaction(() async {
        for (final key in [
          kSyncOrgId,
          syncCursorKey(kTableClients),
          syncCursorKey(kTableProjects),
          syncCursorKey(kTableTasks),
          syncCursorKey(kTableTimeEntries),
          syncCursorKey(kTableActiveTimers),
          syncCursorKey(kTableTemplates),
          syncCursorKey(kTableProfiles),
        ]) {
          await (delete(appSettings)..where((s) => s.key.equals(key))).go();
        }
      });
}
