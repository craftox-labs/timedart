import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timedart/data/backup.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/features/onboarding/onboarding_controller.dart';

// #324 — the ROOT CAUSE behind #345's duplicate defaults. Every fresh install
// seeds its own default template + profile at startup, before it knows whether
// it is starting a new account or joining one that already has branding.
// Adoption then claimed and pushed them, so the account ended up with two
// `is_default` rows; the #346 repair only demotes the loser locally, leaving the
// server to accumulate.
//
// The fix gives the seeded rows a provenance marker. While marked they are
// disposable scaffolding: adoption leaves them org-less (never pushed), and the
// pull path discards them once the account's own default branding arrives. Any
// real write retires the marker and the row becomes ordinary user data.

void main() {
  late AppDatabase db;
  final early = DateTime.fromMillisecondsSinceEpoch(1000);
  final late_ = DateTime.fromMillisecondsSinceEpoch(9000);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    db.enableSyncOutbox = true;
  });
  tearDown(() => db.close());

  /// A row arriving from another device on the pull path: already org-stamped,
  /// created before this device existed, and flagged default.
  Future<void> pullRemoteBranding({
    String templateId = 'remote-t',
    String profileId = 'remote-p',
    bool isDefault = true,
  }) async {
    await db.into(db.templates).insert(TemplatesCompanion.insert(
          id: Value(templateId),
          name: 'Remote',
          colorBackground: 0,
          colorSurface: 0,
          colorPrimary: 0,
          colorText: 0,
          colorAccent: 0,
          isDefault: Value(isDefault),
          createdAt: Value(early),
          orgId: const Value('org-1'),
        ));
    await db.into(db.profiles).insert(ProfilesCompanion.insert(
          id: Value(profileId),
          name: 'Remote Business',
          isDefault: Value(isDefault),
          createdAt: Value(early),
          templateId: Value(templateId),
          orgId: const Value('org-1'),
        ));
  }

  group('seed provenance', () {
    test('ensureInvoiceDefaults records both seeded ids', () async {
      await db.ensureInvoiceDefaults();

      final template = (await db.select(db.templates).get()).single;
      final profile = (await db.select(db.profiles).get()).single;
      expect(await db.seedTemplateId(), template.id);
      expect(await db.seedProfileId(), profile.id);
    });

    test('a pre-existing install is never marked (the idempotent no-op path)',
        () async {
      await pullRemoteBranding();
      await db.ensureInvoiceDefaults(); // no-op: a template already exists

      expect(await db.seedTemplateId(), isNull);
      expect(await db.seedProfileId(), isNull);
    });

    test('editing the seed retires its marker', () async {
      await db.ensureInvoiceDefaults();
      final seedId = (await db.seedProfileId())!;

      await db.updateProfileById(
          seedId, const ProfilesCompanion(businessName: Value('TMOX')));

      expect(await db.seedProfileId(), isNull,
          reason: 'a touched row is the user\'s data, not scaffolding');
    });

    test('clearing a field to null still counts as a write', () async {
      // The no-op guard keys on "every field absent", not "no visible change" —
      // an explicit null is a real edit. If it swallowed those, deliberately
      // clearing a field would leave the row marked as disposable.
      await db.ensureInvoiceDefaults();
      final seedId = (await db.seedProfileId())!;

      await db.updateProfileById(
          seedId, const ProfilesCompanion(email: Value(null)));

      expect(await db.seedProfileId(), isNull);
    });

    test('concurrent startup calls seed exactly once', () async {
      // Three call sites run at startup and AdaptiveShell does not await its
      // one; two interleaved calls could both pass the empty-templates guard,
      // seeding twice and leaving the markers on only the second pair.
      await Future.wait([
        db.ensureInvoiceDefaults(),
        db.ensureInvoiceDefaults(),
        db.ensureInvoiceDefaults(),
      ]);

      expect(await db.select(db.templates).get(), hasLength(1));
      expect(await db.select(db.profiles).get(), hasLength(1));
      expect(await db.seedTemplateId(),
          (await db.select(db.templates).get()).single.id);
      expect(await db.seedProfileId(),
          (await db.select(db.profiles).get()).single.id);
    });

    test('the marker retires even while sync is OFF', () async {
      // The dangerous case: an edit made before the user enables sync must still
      // count, or discardUnclaimedSeedDefaults would later delete real work.
      db.enableSyncOutbox = false;
      await db.ensureInvoiceDefaults();
      final seedId = (await db.seedTemplateId())!;

      await db.updateTemplateById(
          seedId, const TemplatesCompanion(name: Value('Mine')));

      expect(await db.seedTemplateId(), isNull);
    });

    test('being demoted to make room for another default is NOT authorship',
        () async {
      // setDefaultTemplate clears the previous default's flag as collateral. The
      // user chose the OTHER row; they never touched the stock one, so it stays
      // disposable — and it must not be enqueued either, since the server has no
      // copy of a row that was never pushed.
      await db.ensureInvoiceDefaults();
      final seedTemplate = (await db.seedTemplateId())!;
      await pullRemoteBranding(isDefault: false);

      await db.setDefaultTemplate('remote-t');

      expect(await db.seedTemplateId(), seedTemplate);
      expect(await db.outboxRowIds('templates'), ['remote-t'],
          reason: 'only the chosen row is pushed');
    });

    test('explicitly choosing the seed as default IS authorship', () async {
      await db.ensureInvoiceDefaults();
      final seedTemplate = (await db.seedTemplateId())!;
      await pullRemoteBranding();

      await db.setDefaultTemplate(seedTemplate);

      expect(await db.seedTemplateId(), isNull);
      expect(await db.outboxRowIds('templates'), contains(seedTemplate));
    });

    test('creating your own default profile does not push the stock rows',
        () async {
      // The ordinary second-device action: make your real profile, tick default,
      // never touch the stock rows. Both stock rows used to be retired and
      // pushed — the exact duplicate #324 exists to prevent.
      await db.ensureInvoiceDefaults();
      final seedProfile = (await db.seedProfileId())!;
      final seedTemplate = (await db.seedTemplateId())!;

      final mine = await db.insertProfile(ProfilesCompanion.insert(
          name: 'Mine', businessName: const Value('TMOX')));
      await db.setDefaultProfile(mine);
      await db.adoptAllTables('org-1');

      expect(await db.outboxRowIds('profiles'), [mine]);
      expect(await db.outboxRowIds('templates'), isEmpty);
      expect(await db.seedProfileId(), seedProfile);
      expect(await db.seedTemplateId(), seedTemplate);
    });

    test('promoting the seed profile carries its template along', () async {
      // The profile is about to be pushed and its templateId is a real FK, so
      // the template it points at must travel with it — otherwise a device
      // pulling the profile inserts a row referencing a template that was never
      // pushed and the pull fails outright.
      await db.ensureInvoiceDefaults();
      final seedProfile = (await db.seedProfileId())!;
      final seedTemplate = (await db.seedTemplateId())!;

      await db.updateProfileById(
          seedProfile, const ProfilesCompanion(businessName: Value('TMOX')));

      expect(await db.seedTemplateId(), isNull);
      expect(await db.outboxRowIds('templates'), [seedTemplate]);
      expect(await db.adoptAllTables('org-1'), 2);
      final template = (await db.select(db.templates).get()).single;
      expect(template.orgId, 'org-1',
          reason: 'both halves reach the account, so the FK resolves remotely');
    });

    test('promoting the seed template alone leaves the stock profile behind',
        () async {
      // One-way on purpose: a template arriving without the profile references
      // nothing, and pushing "Default / Your Business" is the junk row this
      // whole change exists to avoid.
      await db.ensureInvoiceDefaults();
      final seedProfile = (await db.seedProfileId())!;

      await db.updateTemplateById(
          (await db.seedTemplateId())!, const TemplatesCompanion(name: Value('Mine')));

      expect(await db.seedProfileId(), seedProfile);
      expect(await db.outboxRowIds('profiles'), isEmpty);
    });

    test('onboarding with nothing captured leaves the seed disposable',
        () async {
      // applyOnboarding writes to the default profile whether or not the user
      // filled anything in, so a skipped wizard must not read as authorship —
      // otherwise every fresh install promotes its own scaffolding and pushes it.
      await applyOnboarding(db, OnboardingInputs.empty);

      expect(await db.seedProfileId(), isNotNull);
      expect(await db.seedTemplateId(), isNotNull);
      expect(await db.outboxRowIds('profiles'), isEmpty);
      expect(await db.isOnboardingComplete(), isTrue);
    });

    test('onboarding that captures a business name promotes the seed', () async {
      await applyOnboarding(db, const OnboardingInputs(businessName: 'TMOX'));

      expect(await db.seedProfileId(), isNull);
      expect(await db.seedTemplateId(), isNull,
          reason: 'the profile it points at travels with it');
    });

    test('tombstoning the seed is NOT authorship', () async {
      await db.ensureInvoiceDefaults();
      final seedId = (await db.seedProfileId())!;

      await db.deleteProfile(seedId);

      expect(await db.seedProfileId(), seedId,
          reason: 'still scaffolding — just hidden');
      expect(await db.outboxRowIds('profiles'), isEmpty,
          reason: 'no tombstone for a row the server never had');
    });
  });

  group('adoption leaves an unclaimed seed alone', () {
    test('the seed is not stamped with the org and not enqueued', () async {
      await db.ensureInvoiceDefaults();

      expect(await db.adoptAllTables('org-1'), 0);

      final template = (await db.select(db.templates).get()).single;
      final profile = (await db.select(db.profiles).get()).single;
      expect(template.orgId, isNull);
      expect(profile.orgId, isNull);
      expect(await db.outboxRowIds('templates'), isEmpty);
      expect(await db.outboxRowIds('profiles'), isEmpty);
    });

    test('an edited seed IS adopted and pushed', () async {
      await db.ensureInvoiceDefaults();
      final seedProfile = (await db.seedProfileId())!;
      await db.updateProfileById(
          seedProfile, const ProfilesCompanion(businessName: Value('TMOX')));

      expect(await db.adoptOrphanProfiles('org-1'), 1);

      final profile = (await db.select(db.profiles).get()).single;
      expect(profile.orgId, 'org-1');
      expect(await db.outboxRowIds('profiles'), [seedProfile]);
    });

    test('a user-authored template alongside the seed is still adopted',
        () async {
      await db.ensureInvoiceDefaults();
      final mine = await db.insertTemplate(TemplatesCompanion.insert(
        name: 'Mine',
        colorBackground: 0,
        colorSurface: 0,
        colorPrimary: 0,
        colorText: 0,
        colorAccent: 0,
      ));

      expect(await db.adoptOrphanTemplates('org-1'), 1);

      final rows = await db.select(db.templates).get();
      expect(rows.firstWhere((t) => t.id == mine).orgId, 'org-1');
      expect(rows.firstWhere((t) => t.id != mine).orgId, isNull);
    });
  });

  group('discardUnclaimedSeedDefaults', () {
    test('hides both seed rows once the account supplies its own defaults',
        () async {
      await db.ensureInvoiceDefaults();
      await pullRemoteBranding();

      expect(await db.discardUnclaimedSeedDefaults(), 2);

      expect((await db.watchTemplates().first).map((t) => t.id), ['remote-t']);
      expect((await db.watchProfiles().first).map((p) => p.id), ['remote-p']);
      expect(await db.seedTemplateId(), isNull);
      expect(await db.seedProfileId(), isNull);
    });

    test('the tombstone stays local — no other device is told to delete its own',
        () async {
      await db.ensureInvoiceDefaults();
      await pullRemoteBranding();

      await db.discardUnclaimedSeedDefaults();

      expect(await db.outboxRowIds('profiles'), isEmpty);
      expect(await db.outboxRowIds('templates'), isEmpty);
    });

    test('the retired rows still resolve, so a held reference cannot throw',
        () async {
      // profileById/templateById are unfiltered by design and the invoice view
      // holds a one-shot profile snapshot; a hard delete would give those reads
      // their first way to throw (the #347 shape).
      await db.ensureInvoiceDefaults();
      final seedProfile = (await db.seedProfileId())!;
      final seedTemplate = (await db.seedTemplateId())!;
      await pullRemoteBranding();

      await db.discardUnclaimedSeedDefaults();

      expect((await db.profileById(seedProfile)).id, seedProfile);
      expect((await db.templateById(seedTemplate)).id, seedTemplate);
    });

    test('a retired seed no longer competes to be the default', () async {
      await db.ensureInvoiceDefaults();
      await pullRemoteBranding();

      await db.discardUnclaimedSeedDefaults();

      expect(await db.repairDefaultSingletons(), 0,
          reason: 'tombstones are not candidates, so nothing is left to repair');
    });

    test('a default always survives the discard', () async {
      await db.ensureInvoiceDefaults();
      await pullRemoteBranding();

      await db.discardUnclaimedSeedDefaults();

      expect((await db.defaultProfile())!.id, 'remote-p');
      expect((await db.defaultTemplate())!.id, 'remote-t');
    });

    test('keeps the seed when the account has branding but no default flagged',
        () async {
      // Without a surviving default the discard would leave defaultProfile()
      // null, so the seed is held back instead.
      await db.ensureInvoiceDefaults();
      await pullRemoteBranding(isDefault: false);

      expect(await db.discardUnclaimedSeedDefaults(), 0);
      expect(await db.seedProfileId(), isNotNull);
    });

    test('keeps an untouched seed while the account has no branding at all',
        () async {
      await db.ensureInvoiceDefaults();

      expect(await db.discardUnclaimedSeedDefaults(), 0);
      expect(await db.select(db.templates).get(), hasLength(1));
      expect(await db.select(db.profiles).get(), hasLength(1));
    });

    test('never touches an edited seed, nor the template it needs', () async {
      await db.ensureInvoiceDefaults();
      final seedProfile = (await db.seedProfileId())!;
      final seedTemplate = (await db.seedTemplateId())!;
      await db.updateProfileById(
          seedProfile, const ProfilesCompanion(businessName: Value('TMOX')));
      await pullRemoteBranding();

      expect(await db.discardUnclaimedSeedDefaults(), 0);

      expect((await db.watchProfiles().first).map((p) => p.id),
          containsAll([seedProfile, 'remote-p']));
      expect((await db.watchTemplates().first).map((t) => t.id),
          containsAll([seedTemplate, 'remote-t']));
    });

    test('holds the seed template back while a profile still references it',
        () async {
      // The user built their own profile on the stock template style, so the
      // template is in use even though nobody edited it. Hard-deleting it would
      // leave that profile pointing at nothing — the crash #347 fixed — and the
      // FK would refuse the delete outright.
      await db.ensureInvoiceDefaults();
      final seedTemplate = (await db.seedTemplateId())!;
      await db.insertProfile(ProfilesCompanion.insert(
          name: 'Mine', templateId: Value(seedTemplate)));
      await pullRemoteBranding();

      expect(await db.discardUnclaimedSeedDefaults(), 1,
          reason: 'the stock profile still goes; only the template is held');

      expect(await db.seedTemplateId(), seedTemplate);
      expect((await db.watchTemplates().first).map((t) => t.id),
          containsAll([seedTemplate, 'remote-t']));
    });

    test('a tombstoned reference does not hold the template back', () async {
      // The referencing profile is itself hidden, and the unfiltered reads still
      // resolve both halves for any past invoice — so there is nothing to keep
      // the stock style visible for.
      await db.ensureInvoiceDefaults();
      final seedTemplate = (await db.seedTemplateId())!;
      final mine = await db.insertProfile(ProfilesCompanion.insert(
          name: 'Mine', templateId: Value(seedTemplate)));
      await db.deleteProfile(mine);
      await pullRemoteBranding();

      await db.discardUnclaimedSeedDefaults();

      expect(await db.seedTemplateId(), isNull);
      expect((await db.watchTemplates().first).map((t) => t.id), ['remote-t']);
    });

    test('is idempotent across passes', () async {
      await db.ensureInvoiceDefaults();
      await pullRemoteBranding();

      expect(await db.discardUnclaimedSeedDefaults(), 2);
      expect(await db.discardUnclaimedSeedDefaults(), 0);
    });

    test('clears a marker left pointing at a row a restore removed', () async {
      await db.ensureInvoiceDefaults();
      final snapshot = await readBackupSnapshot(db);
      await pullRemoteBranding();
      // Restore a snapshot taken before the seed existed: the marked rows are
      // gone but the marker (device-local app_settings) can outlive them.
      await db.into(db.appSettings).insertOnConflictUpdate(
          AppSettingsCompanion(
              key: const Value('invoice_seed_profile_id'),
              value: const Value('vanished'),
              updatedAt: Value(late_)));

      await db.discardUnclaimedSeedDefaults();

      expect(await db.seedProfileId(), isNull);
      expect(snapshot.profiles, hasLength(1)); // sanity: the seed was captured
    });
  });
}
