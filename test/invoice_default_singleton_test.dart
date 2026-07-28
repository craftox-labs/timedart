import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/data/sync/delta/sync_queries.dart';
import 'package:timedart/features/onboarding/onboarding_controller.dart';

// #345 — `is_default` is a singleton invariant stored as a per-row boolean.
// setDefaultProfile/setDefaultTemplate uphold it in a transaction; the sync
// apply path upserts row-by-row and cannot. Every fresh install seeds its own
// default (ensureInvoiceDefaults) and pushes it, so a second default row reaches
// every other device — and under LWW a local demote is reverted by any later
// remote write to the other row.
//
// Two defences, both tested here:
//   • the READ tolerates duplicates and resolves the same row on every device;
//   • repairDefaultSingletons demotes the losers locally, without enqueueing.

void main() {
  late AppDatabase db;
  final early = DateTime.fromMillisecondsSinceEpoch(1000);
  final late_ = DateTime.fromMillisecondsSinceEpoch(9000);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    db.enableSyncOutbox = true;
  });
  tearDown(() => db.close());

  Future<void> insertProfile({
    required String id,
    required String name,
    required bool isDefault,
    required DateTime createdAt,
    DateTime? deletedAt,
  }) =>
      db.into(db.profiles).insert(ProfilesCompanion.insert(
            id: Value(id),
            name: name,
            isDefault: Value(isDefault),
            createdAt: Value(createdAt),
            deletedAt: Value(deletedAt),
          ));

  Future<void> insertTemplate({
    required String id,
    required bool isDefault,
    required DateTime createdAt,
  }) =>
      db.into(db.templates).insert(TemplatesCompanion.insert(
            id: Value(id),
            name: 'T-$id',
            colorBackground: 0,
            colorSurface: 0,
            colorPrimary: 0,
            colorText: 0,
            colorAccent: 0,
            isDefault: Value(isDefault),
            createdAt: Value(createdAt),
          ));

  group('duplicate defaults do not crash the read', () {
    test('defaultProfile returns the earliest-created of two defaults',
        () async {
      // The live shape that wedged onboarding: the user's own profile plus a
      // stock one seeded by another install and pulled in.
      await insertProfile(
          id: 'mine', name: 'TMOX', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'stock', name: 'Default', isDefault: true, createdAt: late_);

      final p = await db.defaultProfile();

      expect(p, isNotNull, reason: 'must not throw Too many elements');
      expect(p!.id, 'mine',
          reason: 'earliest createdAt wins — the seeded one is the intruder');
    });

    test('id breaks a createdAt tie, so every device agrees', () async {
      await insertProfile(
          id: 'bbb', name: 'B', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'aaa', name: 'A', isDefault: true, createdAt: early);
      expect((await db.defaultProfile())!.id, 'aaa');
    });

    test('a tombstoned default is not a candidate', () async {
      await insertProfile(
          id: 'dead',
          name: 'Dead',
          isDefault: true,
          createdAt: early,
          deletedAt: late_);
      await insertProfile(
          id: 'live', name: 'Live', isDefault: true, createdAt: late_);
      expect((await db.defaultProfile())!.id, 'live');
    });

    test('no default at all is still null, not an error', () async {
      await insertProfile(
          id: 'p1', name: 'P', isDefault: false, createdAt: early);
      expect(await db.defaultProfile(), isNull);
    });

    test('defaultTemplate tolerates duplicates the same way', () async {
      await insertTemplate(id: 'mine', isDefault: true, createdAt: early);
      await insertTemplate(id: 'stock', isDefault: true, createdAt: late_);
      expect((await db.defaultTemplate())!.id, 'mine');
    });

    test('applyOnboarding completes instead of wedging the welcome screen',
        () async {
      // The reported crash: applyOnboarding reads defaultProfile BEFORE setting
      // the completion flag, so the throw left onboarding_complete false and the
      // gate bounced back to Welcome on every attempt.
      await insertProfile(
          id: 'mine', name: 'TMOX', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'stock', name: 'Default', isDefault: true, createdAt: late_);

      await applyOnboarding(db, const OnboardingInputs(businessName: 'TMOX'));

      expect(await db.isOnboardingComplete(), isTrue);
    });
  });

  group('repairDefaultSingletons', () {
    test('demotes the losers and keeps the winner', () async {
      await insertProfile(
          id: 'mine', name: 'TMOX', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'stock', name: 'Default', isDefault: true, createdAt: late_);

      expect(await db.repairDefaultSingletons(), 1);

      final rows = await db.select(db.profiles).get();
      expect(rows.firstWhere((p) => p.id == 'mine').isDefault, isTrue);
      expect(rows.firstWhere((p) => p.id == 'stock').isDefault, isFalse);
    });

    test('does NOT enqueue the demotions', () async {
      // Enqueueing would have two devices pushing contradictory demotions at
      // each other. The repair is device-local by design.
      await insertProfile(
          id: 'mine', name: 'TMOX', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'stock', name: 'Default', isDefault: true, createdAt: late_);

      await db.repairDefaultSingletons();

      expect(await db.outboxRowIds('profiles'), isEmpty);
    });

    test('does NOT bump updatedAt, so the repair cannot win the next LWW',
        () async {
      await insertProfile(
          id: 'mine', name: 'TMOX', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'stock', name: 'Default', isDefault: true, createdAt: late_);
      await (db.update(db.profiles)..where((p) => p.id.equals('stock')))
          .write(ProfilesCompanion(updatedAt: Value(late_)));

      await db.repairDefaultSingletons();

      final stock =
          (await db.select(db.profiles).get()).firstWhere((p) => p.id == 'stock');
      expect(stock.updatedAt!.isAtSameMomentAs(late_), isTrue);
    });

    test('repairs templates as well as profiles', () async {
      await insertTemplate(id: 'mine', isDefault: true, createdAt: early);
      await insertTemplate(id: 'stock', isDefault: true, createdAt: late_);

      expect(await db.repairDefaultSingletons(), 1);

      final rows = await db.select(db.templates).get();
      expect(rows.firstWhere((t) => t.id == 'mine').isDefault, isTrue);
      expect(rows.firstWhere((t) => t.id == 'stock').isDefault, isFalse);
    });

    test('is a no-op when the invariant already holds', () async {
      await insertProfile(
          id: 'mine', name: 'TMOX', isDefault: true, createdAt: early);
      await insertProfile(
          id: 'other', name: 'Other', isDefault: false, createdAt: late_);
      expect(await db.repairDefaultSingletons(), 0);
    });

    test('converges: every device picks the same winner unprompted', () async {
      // Two devices holding the same replicated rows must agree without talking
      // to each other — that's what makes a no-enqueue repair safe.
      final other = AppDatabase(NativeDatabase.memory());
      addTearDown(other.close);
      for (final target in [db, other]) {
        await target.into(target.profiles).insert(ProfilesCompanion.insert(
            id: const Value('mine'),
            name: 'TMOX',
            isDefault: const Value(true),
            createdAt: Value(early)));
        await target.into(target.profiles).insert(ProfilesCompanion.insert(
            id: const Value('stock'),
            name: 'Default',
            isDefault: const Value(true),
            createdAt: Value(late_)));
        await target.repairDefaultSingletons();
      }
      expect((await db.defaultProfile())!.id,
          (await other.defaultProfile())!.id);
    });
  });
}
