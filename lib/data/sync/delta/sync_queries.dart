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

  // ── Adoption / re-home (sign-in) ─────────────────────────────────────────────
  // Claim local rows for [orgId]: stamp it onto every row that isn't already on
  // it — both rows with NO org (used the app locally before subscribing) AND
  // rows stamped to a DIFFERENT org (switched accounts, or used anon sync then
  // signed into a real account). Bumps `updatedAt` and enqueues each so the data
  // joins the signed-in account on the next push. This is the endgame contract:
  // whatever account you sign into, your local data becomes that account's data
  // and syncs — a local-only user who subscribes keeps their work, with zero
  // migration. Without the "different org" arm, cross-org rows push under an org
  // the account isn't a member of and RLS rejects the whole pass (42501).
  // Non-destructive — only `org_id`/`updatedAt` change. Reads the ids FIRST (so
  // they can be enqueued), then updates, then marks them dirty. Returns the
  // number of rows claimed. (Safe under the personal-org-of-one model: a device
  // holds one user's data. Revisit the "different org" arm if teams ever put
  // multiple orgs' rows in one local store.)

  Future<int> adoptOrphanClients(String orgId) => _adoptOrphans(
      clients, clients.id, clients.orgId, orgId,
      (o, now) => ClientsCompanion(orgId: Value(o), updatedAt: Value(now)));

  Future<int> adoptOrphanProjects(String orgId) => _adoptOrphans(
      projects, projects.id, projects.orgId, orgId,
      (o, now) => ProjectsCompanion(orgId: Value(o), updatedAt: Value(now)));

  Future<int> adoptOrphanTasks(String orgId) => _adoptOrphans(
      tasks, tasks.id, tasks.orgId, orgId,
      (o, now) => TasksCompanion(orgId: Value(o), updatedAt: Value(now)));

  Future<int> adoptOrphanTimeEntries(String orgId) => _adoptOrphans(
      timeEntries, timeEntries.id, timeEntries.orgId, orgId,
      (o, now) => TimeEntriesCompanion(orgId: Value(o), updatedAt: Value(now)));

  Future<int> adoptOrphanActiveTimers(String orgId) => _adoptOrphans(
      activeTimers, activeTimers.id, activeTimers.orgId, orgId,
      (o, now) => ActiveTimersCompanion(orgId: Value(o), updatedAt: Value(now)));

  Future<int> adoptOrphanTemplates(String orgId) => _adoptOrphans(
      templates, templates.id, templates.orgId, orgId,
      (o, now) => TemplatesCompanion(orgId: Value(o), updatedAt: Value(now)));

  Future<int> adoptOrphanProfiles(String orgId) => _adoptOrphans(
      profiles, profiles.id, profiles.orgId, orgId,
      (o, now) => ProfilesCompanion(orgId: Value(o), updatedAt: Value(now)));

  /// Adopt every content table onto [orgId] in one call. Named once so the
  /// sign-in path ([DeltaAuthService.resolveOrgAndAdopt]) and the stale-org
  /// recovery path ([rehomeOnStaleOrg], #340) can never drift apart — a table
  /// missing from one of two hand-written lists would be a silent sync hole.
  /// Returns the total rows claimed.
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

  /// Shared adoption body. [companionFor] builds the table's companion from the
  /// (orgId, now) pair — the one per-table bit the generic can't express.
  Future<int> _adoptOrphans<T extends Table, R>(
    TableInfo<T, R> table,
    GeneratedColumn<String> idCol,
    GeneratedColumn<String> orgCol,
    String orgId,
    Insertable<R> Function(String orgId, DateTime now) companionFor,
  ) =>
      transaction(() async {
        // Rows not already on this org: no org at all, or a different org.
        final notOnOrg = orgCol.isNull() | orgCol.equals(orgId).not();
        final ids = await (selectOnly(table)
              ..addColumns([idCol])
              ..where(notOnOrg))
            .map((r) => r.read(idCol)!)
            .get();
        if (ids.isEmpty) return 0;
        await (update(table)..where((_) => notOnOrg))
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
