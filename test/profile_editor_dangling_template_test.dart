import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timedart/data/database.dart';
import 'package:timedart/features/invoices/editor_common.dart';
import 'package:timedart/features/invoices/profile_editor.dart';

// #347 — a profile keeps its template_id when the template is soft-deleted (by
// design: templateById is unfiltered so old invoices still render), but the
// picker lists live templates only. Passing the dangling id as the dropdown's
// `value` tripped Flutter's "exactly one item with this value" assertion on the
// ZERO side, and the whole editor rendered as a red error box — leaving the
// profile impossible to edit or repair in-app.

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<InvoiceProfile> seedProfileOnDeletedTemplate() async {
    await db.into(db.templates).insert(TemplatesCompanion.insert(
          id: const Value('t-live'),
          name: 'Live',
          colorBackground: 0,
          colorSurface: 0,
          colorPrimary: 0,
          colorText: 0,
          colorAccent: 0,
          isDefault: const Value(true),
        ));
    await db.into(db.templates).insert(TemplatesCompanion.insert(
          id: const Value('t-dead'),
          name: 'Dead',
          colorBackground: 0,
          colorSurface: 0,
          colorPrimary: 0,
          colorText: 0,
          colorAccent: 0,
          deletedAt: Value(DateTime.now()),
        ));
    await db.into(db.profiles).insert(ProfilesCompanion.insert(
          id: const Value('p1'),
          name: 'Default',
          templateId: const Value('t-dead'),
        ));
    return db.profileById('p1');
  }

  Future<void> pumpEditor(WidgetTester tester, InvoiceProfile profile) async {
    // The template list arrives on a drift stream, which is real async and does
    // NOT run under testWidgets' fake clock — without runAsync the list stays
    // empty and the picker reads null for every profile, so the test would pass
    // whether or not the value is sanitised.
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ProfileEditor(
            db: db,
            initial: profile,
            startEditing: true,
            onDone: () {},
            onSessionReady: (_) {},
          ),
        ),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
  }

  /// The template picker's current value, read off the widget so the assertion
  /// doesn't depend on how the dropdown lays out. Region uses
  /// `EditorDropdown<InvoiceRegion>`, so the `<String>` one is the template.
  String? pickerValue(WidgetTester tester) =>
      tester.widget<EditorDropdown<String>>(
        find.byType(EditorDropdown<String>),
      ).value;

  testWidgets('editing a profile whose template was deleted does not throw',
      (tester) async {
    final profile = await seedProfileOnDeletedTemplate();

    await pumpEditor(tester, profile);

    expect(tester.takeException(), isNull);
    // The editor rendered rather than being replaced by the red error box.
    expect(find.byType(ProfileEditor), findsOneWidget);
    // Unset rather than dangling — that's what satisfies the assertion.
    expect(pickerValue(tester), isNull);
  });

  testWidgets('a live template reference is still selected', (tester) async {
    // Guards the over-correction: sanitising must not blank every selection.
    await seedProfileOnDeletedTemplate();
    await db.updateProfileById(
        'p1', const ProfilesCompanion(templateId: Value('t-live')));

    await pumpEditor(tester, await db.profileById('p1'));

    expect(tester.takeException(), isNull);
    expect(pickerValue(tester), 't-live');
  });
}
