import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genshin_progress_planner/data/database/app_database.dart';
import 'package:genshin_progress_planner/data/database/database_provider.dart';
import 'package:genshin_progress_planner/features/builds/data/build_repository.dart';
import 'package:genshin_progress_planner/features/catalog/data/genshin_api_catalog.dart'
    show moraId;
import 'package:genshin_progress_planner/features/catalog/data/genshin_api_source.dart';
import 'package:genshin_progress_planner/features/catalog/domain/catalog.dart';
import 'package:genshin_progress_planner/features/inventory/inventory_import.dart';
import 'package:genshin_progress_planner/features/inventory/inventory_import_dialog.dart';

// Real data from the archive cached by tool/build_offline_catalog.py.
void main() {
  final zip = File(
    '.catalog-cache/genshin-api-62af3592e7ef4498d90e68e7967096c5aabc8f33.zip',
  );
  final skip = zip.existsSync() ? false : 'sin caché local de genshin-api';
  final spanish = jsonDecode(
    File('assets/catalog/nombres-es.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  Map<String, String> part(String key) =>
      (spanish[key] as Map<String, dynamic>).cast<String, String>();
  late final CatalogBundle bundle = catalogFromArchive(
    zip.readAsBytesSync(),
    UpstreamRevision(
      '62af3592e7ef4498d90e68e7967096c5aabc8f33',
      DateTime.utc(2026, 11, 15, 18, 40),
    ),
    spanishNames: part('names'),
    genders: part('genders'),
  );
  String id(String name) => bundle.records.firstWhere((r) => r.name == name).id;

  test('The prompt lists every material with its color', () {
    final prompt = inventoryPrompt(bundle);
    expect(prompt, contains(importFormat));
    expect(prompt, contains('- Filosofía de la contienda (morado)'));
    expect(prompt, contains('- Enseñanzas de la contienda (verde)'));
    expect(prompt, contains('Ingenio del héroe'));
    expect(prompt, contains('- Mora'));
    expect(prompt, contains('LISTO'));
  }, skip: skip);

  test('Reads the JSON the AI sends back, fences and all', () {
    const answer = '''
Aquí tienes:
```json
{
  "formato": "genshin-progress-planner/inventario",
  "materiales": [
    {"nombre": "Filosofía de la contienda", "cantidad": 12},
    {"nombre": "guia de la contienda (azul)", "cantidad": "46", "dudoso": true},
    {"nombre": "Ingenio del héroe", "cantidad": 90},
    {"nombre": "Mora", "cantidad": "1.374.381"},
    {"nombre": "Filosofía de la contienda", "cantidad": 10},
    {"nombre": "Espada del Halcón", "cantidad": 1}
  ]
}
```''';
    final read = readInventoryImport(answer, bundle);
    expect(read.counts[id('Filosofía de la contienda')], 12);
    expect(read.counts[id('Guía de la contienda')], 46);
    expect(read.counts['material:104003'], 90);
    expect(read.counts[moraId], 1374381);
    expect(read.doubtful, {id('Guía de la contienda')});
    expect(read.unknown, ['Espada del Halcón']);
  }, skip: skip);

  test('Plain lines work too, and empty text explains what to paste', () {
    final read = readInventoryImport(
      'Corona de la sabiduría: 10\n- Mora x 5000\n',
      bundle,
    );
    expect(read.counts[id('Corona de la sabiduría')], 10);
    expect(read.counts[moraId], 5000);
    expect(
      () => readInventoryImport('hola', bundle),
      throwsA(isA<InventoryImportException>()),
    );
  }, skip: skip);

  testWidgets('Paste, review and save only what changes', (tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    final repo = container.read(buildRepositoryProvider);
    final crown = id('Corona de la sabiduría');
    final philosophy = id('Filosofía de la contienda');
    await tester.runAsync(() => repo.setOwned({crown: 10, philosophy: 7}));

    Map<String, int>? saved;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async => saved = await showDialog(
                  context: context,
                  builder: (_) => InventoryImportDialog(bundle: bundle),
                ),
                child: const Text('abrir'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('import-text')),
      '{"materiales": [{"nombre": "Corona de la sabiduría", "cantidad": 10},'
      ' {"nombre": "Filosofía de la contienda", "cantidad": 12, "dudoso": true}]}',
    );
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('import-review')));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    expect(find.text('7 → 12 · revisa'), findsOneWidget);
    expect(find.text('Ya tenías 10'), findsOneWidget);
    expect(find.text('Guardar 1 cambio'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('import-save')));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    expect(saved, {philosophy: 12});
    final inventory = await tester.runAsync(repo.inventory);
    expect(inventory!.materials[philosophy], 12);
    expect(inventory.materials[crown], 10);
  }, skip: skip != false);
}
