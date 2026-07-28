import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/active_timer_wire.dart';
import 'package:timedart/data/sync/delta/auth_service.dart';
import 'package:timedart/data/sync/delta/client_wire.dart';
import 'package:timedart/data/sync/delta/delta_keys.dart';
import 'package:timedart/data/sync/delta/logo_storage.dart';
import 'package:timedart/data/sync/delta/merge.dart';
import 'package:timedart/data/sync/delta/profile_wire.dart';
import 'package:timedart/data/sync/delta/project_wire.dart';
import 'package:timedart/data/sync/delta/supabase_init.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/data/sync/delta/sync_transport.dart';
import 'package:timedart/data/sync/delta/task_wire.dart';
import 'package:timedart/data/sync/delta/template_wire.dart';
import 'package:timedart/data/sync/delta/time_entry_wire.dart';

// Phase 5 delta-sync (#294) — the orchestrator. Phase 5b takes it from one table
// to all four content tables, and swaps the 5a `updatedAt` push watermark for a
// real dirty-tracker (the `sync_outbox`, read via DeltaSyncQueries).
//
// A pass is push-then-pull. Push set = the outbox ids per table (cleared on
// ack). Pull advances a per-table `server_seq` cursor (device-local
// `app_settings`). Pull+apply runs parent-first (clients → projects → tasks →
// time_entries) so the local DB's foreign keys hold as children are inserted
// (the backend itself has no FKs by design). Sync is gated on entitlement
// (`orgs.plan != 'free'`): a free org never touches the network.

/// The free (local-only) plan value in `orgs.plan`; anything else is entitled.
const String kFreePlan = 'free';

/// Whether [error] is a *permanent* push rejection — one that will fail
/// identically no matter how many times the same row is re-pushed (#318). Only
/// these get a row quarantined; everything else is treated as transient and
/// left queued to retry.
///
/// Permanent = a Postgres error whose SQLSTATE is in class 22 (data exception,
/// e.g. bad type/encoding), 23 (integrity constraint — NOT NULL 23502, unique
/// 23505, FK 23503), or 42 (syntax/access rule — RLS row-security is 42501).
/// The default for anything else — network drops, timeouts, 5xx, JWT/auth
/// (`PGRST*`), unknown codes — is transient, so the conservative direction
/// holds: we never quarantine a row that might yet succeed, we only ever park
/// one we're sure the server keeps rejecting.
///
/// A real SQLSTATE is always exactly 5 characters (2-char class + 3-char
/// subclass). We require that length before trusting the class prefix, because
/// `PostgrestException.code` is NOT always a SQLSTATE: when the error body
/// carries no Postgres `code`, postgrest falls back to the HTTP status as a
/// string (see postgrest_builder.dart `code: '${response.statusCode}'`). A
/// 3-digit HTTP status like **429** (rate-limited — textbook transient) shares
/// the "42" prefix with SQLSTATE class 42, so a bare-prefix check would wrongly
/// quarantine a merely-throttled row. The `== 5` gate excludes every 3-digit
/// HTTP fallback while keeping genuine constraint/RLS SQLSTATEs (which do ride
/// in the Postgres error body). A permanent error that arrives as only an HTTP
/// status stays "transient" here — the safe direction (retried, never parked).
bool isPermanentSyncError(Object error) {
  if (error is PostgrestException) {
    final code = error.code;
    if (code == null || code.length != 5) return false;
    final cls = code.substring(0, 2);
    return cls == '22' || cls == '23' || cls == '42';
  }
  return false;
}

/// Whether [error] is specifically an RLS row-security rejection (SQLSTATE
/// 42501) — the server saying "this row's `org_id` isn't yours" (#340).
///
/// Narrower than [isPermanentSyncError] on purpose: a NOT-NULL or unique
/// violation is a *row* problem, but a 42501 on a row we just stamped with the
/// cached org is evidence the **cached org itself** may be wrong. See
/// [rehomeOnStaleOrg]. The exact-match on the full 5-char SQLSTATE also keeps
/// the HTTP-status fallback (`429` etc.) out, same as [isPermanentSyncError].
bool isRlsRejection(Object error) =>
    error is PostgrestException && error.code == '42501';

/// A compact one-line description of a push failure (SQLSTATE + message) for the
/// quarantine record shown in the Sync details dialog.
String describeSyncError(Object error) {
  if (error is PostgrestException) {
    final parts = [error.code, error.message]
        .where((s) => s != null && s.isNotEmpty)
        .join(' ');
    // Fall through to toString() if both code and message were empty, so a
    // quarantine record is never a blank string (the details dialog's
    // `?? 'rejected'` only fills in for null, not empty).
    if (parts.isNotEmpty) return parts;
  }
  return error.toString();
}

/// Pushes the rows for one table, isolating poison rows so a single
/// permanently-rejected row can't wedge the whole pass (#318). Returns how many
/// rows pushed and how many were quarantined this call.
///
/// Fast path: one batch upsert via [pushBatch], then clear the outbox. On a
/// *permanent* batch rejection (the whole upsert 400s on one bad row) it can't
/// tell which row is at fault, so it retries **row by row**: good rows clear,
/// permanently-rejected rows quarantine (dropped from the push set until
/// re-edited). A *transient* error — at batch or row level — rethrows so the
/// caller aborts the pass and leaves everything queued for the next retry (the
/// outbox is the durable record; nothing is lost).
///
/// Free function (not a method) purely so it's unit-testable without a live
/// Supabase client: the service's [SyncTransport]/auth resolve the Supabase
/// singleton eagerly, but this takes a plain [pushBatch] closure.
/// [rlsRejected] in the result reports whether any row was rejected with an RLS
/// 42501 — the stale-cached-org signal the caller uses to re-resolve and re-home
/// (#340).
Future<({int pushed, int quarantined, bool rlsRejected})> pushWithQuarantine(
  AppDatabase db,
  Future<void> Function(String table, List<Map<String, dynamic>> rows) pushBatch,
  String table,
  List<String> ids,
  List<Map<String, dynamic>> rows,
  DateTime snapshot,
) async {
  try {
    await pushBatch(table, rows);
    await db.clearOutbox(table, ids, queuedBefore: snapshot);
    return (pushed: rows.length, quarantined: 0, rlsRejected: false);
  } catch (e) {
    if (!isPermanentSyncError(e)) rethrow;
    var pushed = 0;
    var quarantined = 0;
    var rlsRejected = false;
    for (final row in rows) {
      final id = row['id'] as String;
      try {
        await pushBatch(table, [row]);
        await db.clearOutbox(table, [id], queuedBefore: snapshot);
        pushed++;
      } catch (rowError) {
        if (!isPermanentSyncError(rowError)) rethrow;
        if (isRlsRejection(rowError)) rlsRejected = true;
        await db.quarantineOutboxRow(table, id, describeSyncError(rowError),
            queuedBefore: snapshot);
        quarantined++;
      }
    }
    return (pushed: pushed, quarantined: quarantined, rlsRejected: rlsRejected);
  }
}

/// Recover from an RLS push rejection caused by a **stale cached `org_id`**
/// (#340): ask `memberships` what the account's org actually is, and if it
/// differs from the cache, replace the cache and re-home the rows stamped with
/// that stale org onto the real one so the caller can retry the push. Rows on
/// any *other* org are left alone — they aren't this account's to move (#317).
///
/// Why this exists. [DeltaAuthService.resolveOrgId] only re-queries when the
/// cache is *empty*, and adoption stamps whatever the cache says onto local rows.
/// If the cached org is wrong — it names an org this account isn't a member of —
/// the outcome without this function is a dead end the user cannot escape from
/// in-app: adoption stamps the wrong org, every push 42501s, #318 quarantines the
/// rows, and they stay quarantined ("N rows couldn't sync") because the next
/// pass's adoption sees them already *on* the cached org and so doesn't even
/// re-enqueue them. Any later edit un-quarantines that row and it is rejected
/// again, forever.
///
/// The 42501 is the only trustworthy signal available: the cache is correct on
/// every normal path (it's dropped on account change), so re-validating it
/// against the network on every pass would be a round-trip per pass to catch a
/// corner case. Re-validating only once the server has said "not yours" costs
/// nothing in the common case.
///
/// Returns the org rows were re-homed onto, or **null** when the cache already
/// matched `memberships` — then the 42501 had some other cause (a server policy
/// beyond org scoping), nothing is touched, and the quarantine stands.
///
/// Also **null** when the `memberships` lookup itself fails — a 42501 raised for
/// a reason unrelated to the cache (the membership row was deleted outright, so
/// [DeltaAuthService.fetchOrgId] throws) must not abort the whole pass. The
/// remaining work (the pull) is independent of the org cache, so an unresolvable
/// org degrades to "leave the cache alone, let the quarantine stand".
Future<String?> rehomeOnStaleOrg(
  AppDatabase db,
  Future<String> Function() fetchOrgId,
) async {
  final cached = await db.syncSetting(kSyncOrgId);
  final String actual;
  try {
    actual = await fetchOrgId();
  } catch (_) {
    return null;
  }
  if (actual == cached) return null;
  await db.setSyncSetting(kSyncOrgId, actual);
  // Re-stamps + re-enqueues, and re-enqueuing clears the quarantine
  // (markDirtyForSync), so the rows parked by the wrong-org push rejoin the push
  // set on the correct org. Scoped to rows on the disproved `cached` org, NOT to
  // every row that isn't `actual` — another account's rows on this device must
  // not be swept in (#317).
  await db.rehomeAllTables(cached, actual);
  return actual;
}

/// What one sync pass did — surfaced to the "Sync now" UI and logs. Counts are
/// aggregated across all four tables.
class SyncResult {
  /// Rows pushed to the server this pass.
  final int pushed;

  /// Rows received from the server this pass (before LWW).
  final int pulled;

  /// Rows that won LWW and were written locally.
  final int applied;

  /// Rows currently quarantined (permanently rejected — RLS/constraint) and so
  /// excluded from the push set until edited again (#318). A total across all
  /// tables, read at the end of the pass — non-zero means "N rows couldn't
  /// sync" and stays non-zero across passes until the offending rows are fixed.
  final int quarantined;

  /// Non-null when the pass did no work: why (e.g. `not entitled`).
  final String? skippedReason;

  /// True when the pass was skipped specifically because the org is on the free
  /// plan. A typed signal so the UI can show the paid-feature gate without
  /// matching on [skippedReason]'s prose (which is snackbar text, free to
  /// reword).
  final bool notEntitled;

  /// True when the pass was skipped because there's no account session (never
  /// falls back to anonymous). Typed so the UI can prompt sign-in.
  final bool needsSignIn;

  const SyncResult({
    this.pushed = 0,
    this.pulled = 0,
    this.applied = 0,
    this.quarantined = 0,
    this.skippedReason,
    this.notEntitled = false,
    this.needsSignIn = false,
  });

  const SyncResult.skipped(String reason)
      : pushed = 0,
        pulled = 0,
        applied = 0,
        quarantined = 0,
        skippedReason = reason,
        notEntitled = false,
        needsSignIn = false;

  /// The pass was skipped because no account is signed in — sync requires one.
  const SyncResult.notSignedIn()
      : pushed = 0,
        pulled = 0,
        applied = 0,
        quarantined = 0,
        skippedReason = 'not signed in',
        notEntitled = false,
        needsSignIn = true;

  /// The pass was skipped because the org isn't on a paid plan (free =
  /// local-only). Carries both the human message and the typed [notEntitled].
  const SyncResult.notEntitled()
      : pushed = 0,
        pulled = 0,
        applied = 0,
        quarantined = 0,
        skippedReason = 'not entitled (org plan = free)',
        notEntitled = true,
        needsSignIn = false;

  bool get didSync => skippedReason == null;

  @override
  String toString() => skippedReason != null
      ? 'SyncResult(skipped: $skippedReason)'
      : 'SyncResult(pushed: $pushed, pulled: $pulled, applied: $applied'
          '${quarantined > 0 ? ', quarantined: $quarantined' : ''})';
}

class DeltaSyncService {
  DeltaSyncService(
    this._db, {
    SupabaseClient? client,
    SyncTransport? transport,
    DeltaAuthService? auth,
    LogoStorage? logos,
  })  : _client = client ?? supabase,
        _transport = transport ?? SyncTransport(client: client),
        _auth = auth ?? DeltaAuthService(_db, client: client),
        _logos = logos ?? LogoStorage(client: client) {
    // Constructing the service means sync is active for this session, so make
    // sure content-table writes enqueue into the outbox (idempotent — in a
    // delta build it's already on from startup; this also flips it on for tests).
    _db.enableSyncOutbox = true;
  }

  final AppDatabase _db;
  final SupabaseClient _client;
  final SyncTransport _transport;
  final DeltaAuthService _auth;
  final LogoStorage _logos;

  /// The full pass: require an account session, resolve the org + claim local
  /// rows for it, gate on entitlement, then push and pull all four content
  /// tables. Never signs in anonymously — no account, no sync.
  Future<SyncResult> syncAll() async {
    if (!_auth.isAccountSignedIn) {
      return const SyncResult.notSignedIn();
    }
    // Gate on entitlement BEFORE adoption. Adoption re-stamps local rows'
    // org_id + updatedAt and enqueues them; doing that for a free (unentitled)
    // account would dirty local timestamps and grow the outbox for data that
    // will never push. A free account resolves its org for the plan check but
    // otherwise leaves local state untouched.
    if (!await _isEntitled()) {
      return const SyncResult.notEntitled();
    }
    await _auth.resolveOrgAndAdopt();

    // Push (order is cosmetic — the server has no FKs). Each table's outbox is
    // the push set; cleared on ack. A permanently-rejected row is quarantined
    // inside _push (so one poison row can't skip the rest of the push or the
    // pull); a transient error still propagates and aborts the pass.
    var (pushed: pushed, rlsRejected: rlsRejected) = await _pushAll();

    // An RLS rejection may mean the cached org_id is stale — the account isn't a
    // member of the org adoption just stamped on. Re-resolve from `memberships`
    // and, if it really was wrong, re-home onto the correct org and push once
    // more (#340). Exactly one retry: a second 42501 quarantines and stops, so
    // this can't spin. Without it those rows are stuck for good — adoption won't
    // re-enqueue rows already sitting on the (wrong) cached org.
    if (rlsRejected) {
      final rehomed = await rehomeOnStaleOrg(_db, _auth.fetchOrgId);
      if (rehomed != null) {
        pushed += (await _pushAll()).pushed;
      }
    }

    // Pull + apply parent-first so the local FK constraints hold on insert.
    var pulled = 0;
    var applied = 0;
    for (final entry in <(String, Future<bool> Function(Map<String, dynamic>))>[
      (kTableClients, _applyClient),
      (kTableProjects, _applyProject),
      (kTableTasks, _applyTask),
      (kTableTimeEntries, _applyTimeEntry),
      // templates before profiles: a profile's templateId FK-references one.
      (kTableTemplates, _applyTemplate),
      (kTableProfiles, _applyProfile),
      // Applied LAST: active_timers FK-references projects/tasks locally, so its
      // parents must be inserted first this pass (the backend has no FKs).
      (kTableActiveTimers, _applyActiveTimer),
    ]) {
      final (pulled: p, applied: a) = await _pull(entry.$1, entry.$2);
      pulled += p;
      applied += a;
    }

    // This device's own first-run default template/profile are disposable
    // scaffolding until touched (#324). If the account has just delivered its
    // own default branding, drop them — they were never pushed, so this is a
    // plain local delete. Runs BEFORE the repair below, which then usually has
    // nothing left to reconcile on a device joining an existing account.
    await _db.discardUnclaimedSeedDefaults();

    // A pulled row can carry `is_default` set, giving the device two defaults —
    // the local write path keeps that invariant, the apply path can't (#345).
    // Repair after the whole pull, not per row, so a batch that moves the flag
    // from one row to another isn't judged mid-flight.
    await _db.repairDefaultSingletons();

    // Read the standing quarantine total (not just this pass's new ones) so the
    // status stays "N rows couldn't sync" across passes until they're fixed.
    final quarantined = await _db.quarantinedOutboxCount();
    return SyncResult(
      pushed: pushed,
      pulled: pulled,
      applied: applied,
      quarantined: quarantined,
    );
  }

  /// Whether the account's org is on a paid plan. RLS scopes `orgs` to the
  /// caller's memberships, so `limit 1` is the personal org.
  Future<bool> _isEntitled() async {
    final rows = await _client.from('orgs').select('plan').limit(1);
    if (rows.isEmpty) return false;
    return rows.first['plan'] != kFreePlan;
  }

  // ── Push ────────────────────────────────────────────────────────────────
  // Read the table's outbox → fetch the current state of those rows (tombstones
  // included) → upsert → clear the outbox for exactly the ids read. A transient
  // failure throws before the clear, so nothing is lost — it re-pushes next
  // pass. A *permanent* rejection is isolated per-row and the offender(s)
  // quarantined (see [pushWithQuarantine], #318) so one poison row can't wedge
  // every future pass.

  /// Push every content table, aggregating the row count and whether any row was
  /// RLS-rejected. One list, so the push set can't silently miss a table.
  Future<({int pushed, bool rlsRejected})> _pushAll() async {
    var pushed = 0;
    var rlsRejected = false;
    for (final (table, buildWire)
        in <(String, Future<List<Map<String, dynamic>>> Function(List<String>))>[
      (kTableClients, _wireClients),
      (kTableProjects, _wireProjects),
      (kTableTasks, _wireTasks),
      (kTableTimeEntries, _wireTimeEntries),
      (kTableTemplates, _wireTemplates),
      (kTableProfiles, _wireProfiles),
      (kTableActiveTimers, _wireActiveTimers),
    ]) {
      final res = await _push(table, buildWire);
      pushed += res.pushed;
      rlsRejected |= res.rlsRejected;
    }
    return (pushed: pushed, rlsRejected: rlsRejected);
  }

  Future<({int pushed, int quarantined, bool rlsRejected})> _push(
    String table,
    Future<List<Map<String, dynamic>>> Function(List<String>) buildWire,
  ) async {
    // Snapshot the pass start BEFORE reading the outbox, so a concurrent edit
    // that re-queues one of these ids during the network round-trip (bumping its
    // queuedAt past the snapshot) is NOT cleared — it pushes next pass.
    final snapshot = DateTime.now();
    final ids = await _db.outboxRowIds(table);
    if (ids.isEmpty) return (pushed: 0, quarantined: 0, rlsRejected: false);
    final rows = await buildWire(ids);
    if (rows.isEmpty) return (pushed: 0, quarantined: 0, rlsRejected: false);
    return pushWithQuarantine(
        _db, _transport.pushRows, table, ids, rows, snapshot);
  }

  Future<List<Map<String, dynamic>>> _wireClients(List<String> ids) async =>
      [for (final c in await _db.clientsByIds(ids)) clientToWire(c)];

  Future<List<Map<String, dynamic>>> _wireProjects(List<String> ids) async =>
      [for (final p in await _db.projectsByIds(ids)) projectToWire(p)];

  Future<List<Map<String, dynamic>>> _wireTasks(List<String> ids) async =>
      [for (final t in await _db.tasksByIds(ids)) taskToWire(t)];

  Future<List<Map<String, dynamic>>> _wireTimeEntries(List<String> ids) async =>
      [for (final e in await _db.timeEntriesByIds(ids)) timeEntryToWire(e)];

  Future<List<Map<String, dynamic>>> _wireActiveTimers(List<String> ids) async =>
      [for (final t in await _db.activeTimersByIds(ids)) activeTimerToWire(t)];

  Future<List<Map<String, dynamic>>> _wireTemplates(List<String> ids) async =>
      [for (final t in await _db.templatesByIds(ids)) templateToWire(t)];

  // Profiles carry a logo BLOB that can't ride a text row. For each queued
  // profile with local logo bytes, upload them to Storage (idempotent, keyed by
  // a content hash), persist the resulting object path locally WITHOUT bumping
  // the clock or re-enqueuing (setLocalLogoPath), and put the path on the wire
  // row so the OTHER device can fetch-on-miss. A profile with no logo pushes
  // logo_path = null. If the org isn't resolved yet (shouldn't happen post-
  // adoption) the logo upload is skipped defensively; the row still pushes.
  Future<List<Map<String, dynamic>>> _wireProfiles(List<String> ids) async {
    final rows = <Map<String, dynamic>>[];
    for (final p in await _db.profilesByIds(ids)) {
      final bytes = p.logo;
      final orgId = p.orgId;
      if (bytes != null && bytes.isNotEmpty && orgId != null) {
        final path = logoObjectPath(orgId, p.id, bytes, p.logoMime);
        if (p.logoPath != path) {
          try {
            await _logos.upload(path, bytes, p.logoMime);
            await _db.setLocalLogoPath(p.id, path);
          } catch (_) {
            // Storage failed (e.g. the `logos` bucket isn't created yet, or a
            // transient error). Do NOT let it wedge the whole pass — keep this
            // profile queued (re-enqueue so it survives the outbox clear, which
            // only drops rows queued BEFORE the pass snapshot) and skip pushing
            // it this pass; other tables + the pull still run, and the logo
            // uploads on a later pass. Without this, a user with a logo and no
            // bucket would deadlock ALL sync (adoption enqueues every profile).
            await _db.markDirtyForSync(kTableProfiles, [p.id]);
            continue;
          }
        }
        rows.add({...profileToWire(p), 'logo_path': path});
      } else {
        // No local logo → force logo_path/logo_mime null on the wire AND clear
        // any stale local path. Otherwise a REMOVAL never propagates: the row
        // would keep advertising the old Storage object and other devices would
        // re-download it (resurrecting the deleted logo). logoPath is sync-
        // internal (no UI writes it), so the push path owns keeping it correct.
        if (p.logoPath != null) await _db.setLocalLogoPath(p.id, null);
        rows.add({...profileToWire(p), 'logo_path': null, 'logo_mime': null});
      }
    }
    return rows;
  }

  // ── Pull ────────────────────────────────────────────────────────────────
  // Rows past the cursor, applied under LWW, cursor advanced to the last
  // server_seq seen (whether applied or skipped — both are processed).

  Future<({int pulled, int applied})> _pull(
    String table,
    Future<bool> Function(Map<String, dynamic>) applyIfNewer,
  ) async {
    final cursor = await _readCursor(table);
    final rows = await _transport.pullSince(table, cursor);
    if (rows.isEmpty) return (pulled: 0, applied: 0);

    var applied = 0;
    var maxSeq = cursor;
    for (final raw in rows) {
      if (await applyIfNewer(raw)) applied++;
      final seq = (raw['server_seq'] as num?)?.toInt();
      if (seq != null && seq > maxSeq) maxSeq = seq;
    }
    if (maxSeq > cursor) {
      await _db.setSyncSetting(syncCursorKey(table), '$maxSeq');
    }
    return (pulled: rows.length, applied: applied);
  }

  // Per-table LWW-apply: decode → find local match (tombstones included) →
  // apply via the fromRemote path iff the remote clock wins. Returns whether it
  // applied (for the count).

  Future<bool> _applyClient(Map<String, dynamic> raw) async {
    final r = RemoteClient.fromWire(raw);
    final local = await _db.clientByIdIncludingDeleted(r.id);
    if (decideClientMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteClient(r);
    return true;
  }

  Future<bool> _applyProject(Map<String, dynamic> raw) async {
    final r = RemoteProject.fromWire(raw);
    final local = await _db.projectByIdIncludingDeleted(r.id);
    if (decideProjectMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteProject(r);
    return true;
  }

  Future<bool> _applyTask(Map<String, dynamic> raw) async {
    final r = RemoteTask.fromWire(raw);
    final local = await _db.taskByIdIncludingDeleted(r.id);
    if (decideTaskMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteTask(r);
    return true;
  }

  Future<bool> _applyTimeEntry(Map<String, dynamic> raw) async {
    final r = RemoteTimeEntry.fromWire(raw);
    final local = await _db.timeEntryByIdIncludingDeleted(r.id);
    if (decideTimeEntryMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteTimeEntry(r);
    return true;
  }

  Future<bool> _applyActiveTimer(Map<String, dynamic> raw) async {
    final r = RemoteActiveTimer.fromWire(raw);
    final local = await _db.activeTimerByIdIncludingDeleted(r.id);
    if (decideActiveTimerMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteActiveTimer(r);
    return true;
  }

  Future<bool> _applyTemplate(Map<String, dynamic> raw) async {
    final r = RemoteTemplate.fromWire(raw);
    final local = await _db.templateByIdIncludingDeleted(r.id);
    if (decideTemplateMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteTemplate(r);
    return true;
  }

  Future<bool> _applyProfile(Map<String, dynamic> raw) async {
    final r = RemoteProfile.fromWire(raw);
    final local = await _db.profileByIdIncludingDeleted(r.id);
    if (decideProfileMergeFor(local, r) != MergeAction.apply) return false;
    await _db.applyRemoteProfile(r);
    await _reconcileLogo(r);
    return true;
  }

  /// Bring the local logo BLOB in line with a just-applied remote profile:
  /// fetch-on-miss when the row points at a Storage object we don't already hold
  /// (bytes absent, or their content hash doesn't match the remote path), and
  /// clear it when the remote has no logo. Never enqueues / re-clocks (the logo
  /// helpers are raw writes). A Storage failure is swallowed to a rethrow-free
  /// no-op so a transient logo miss doesn't wedge the whole pass — the next pass
  /// retries (the path is still on the row).
  Future<void> _reconcileLogo(RemoteProfile r) async {
    final orgId = r.orgId;
    final local = await _db.profileByIdIncludingDeleted(r.id);
    if (r.logoPath == null) {
      if (local?.logo != null) await _db.clearLocalLogo(r.id);
      return;
    }
    final localBytes = local?.logo;
    final alreadyHave = localBytes != null &&
        localBytes.isNotEmpty &&
        orgId != null &&
        logoObjectPath(orgId, r.id, localBytes, local!.logoMime) == r.logoPath;
    if (alreadyHave) return;
    try {
      final bytes = await _logos.download(r.logoPath!);
      await _db.setLocalLogoBytes(r.id, bytes, r.logoMime);
    } catch (_) {
      // Leave logoPath on the row; a later pass retries the download.
    }
  }

  Future<int> _readCursor(String table) async {
    final raw = await _db.syncSetting(syncCursorKey(table));
    return int.tryParse(raw ?? '') ?? 0;
  }
}
