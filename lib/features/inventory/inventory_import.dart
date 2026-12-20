import 'dart:convert';

import '../catalog/data/genshin_api_catalog.dart' show moraId;
import '../catalog/domain/catalog.dart';
import '../progression/domain/inventory_plan.dart';

/// Categories asked for, in the order the game's bag shows them.
const importCategories = [
  'Material de EXP',
  'Lingote de arma',
  'Especialidad local',
  'Material de jefe',
  'Gema de ascensión',
  'Botín común',
  'Libro de talento',
  'Material de jefe semanal',
  'Material de ascensión de arma',
];

const _colors = {1: 'gris', 2: 'verde', 3: 'azul', 4: 'morado', 5: 'dorado'};

/// Format name the AI is asked to put in its answer.
const importFormat = 'genshin-progress-planner/inventario';

/// Lowercase, no accents, no punctuation: how names are compared.
String normalizeName(String text) {
  const from = 'áàäâéèëêíìïîóòöôúùüûñç';
  const to = 'aaaaeeeeiiiioooouuuunc';
  final buffer = StringBuffer();
  for (final ch in text.toLowerCase().split('')) {
    final i = from.indexOf(ch);
    final c = i < 0 ? ch : to[i];
    buffer.write(RegExp(r'[a-z0-9]').hasMatch(c) ? c : ' ');
  }
  return buffer.toString().trim().replaceAll(RegExp(r'\s+'), ' ');
}

/// Every item the import knows, by id, with the name the AI must use.
Map<String, String> importableItems(CatalogBundle bundle) {
  final items = <String, String>{
    for (final r in bundle.records)
      if (r.material != null && importCategories.contains(r.material!.category))
        r.id: r.name,
  };
  // EXP books and ores keep the names the app shows for them.
  for (final e in [...characterExpItems, ...weaponExpItems]) {
    items[e.id] = e.label;
  }
  items[moraId] = 'Mora';
  return items;
}

/// Instructions to paste in another AI (Gemini, ChatGPT, Claude…) before
/// sending it screenshots of the in-game bag.
String inventoryPrompt(CatalogBundle bundle) {
  final byId = {for (final r in bundle.records) r.id: r};
  final items = importableItems(bundle);
  final groups = <String, List<String>>{};
  for (final e in items.entries) {
    final record = byId[e.key];
    final category = e.key == moraId
        ? 'Moneda'
        : record?.material?.category ?? 'Material de EXP';
    final color = _colors[record?.rarity];
    groups
        .putIfAbsent(category, () => [])
        .add(color == null ? e.value : '${e.value} ($color)');
  }
  final order = ['Moneda', ...importCategories];
  final list = StringBuffer();
  for (final category in order) {
    final names = groups[category];
    if (names == null) continue;
    names.sort();
    list.writeln('$category:');
    for (final n in names) {
      list.writeln('- $n');
    }
    list.writeln();
  }
  return '''
Vas a leer capturas del inventario (la Mochila) de Genshin Impact y a pasar a una lista cuántos materiales tengo.

Cómo funciona:
- Te voy a mandar capturas de las pestañas "Materiales de mejora de personaje" y "Materiales de mejora de arma", y quizá otras. Pueden llegar en varios mensajes.
- Mientras te mando capturas responde solo "Recibido". Cuando escriba LISTO, entrégame el archivo JSON de abajo.

Cómo leer cada captura:
1. Cada casilla es un ícono con un número abajo: ese número es la cantidad que tengo.
2. Reconoce el ícono por su dibujo y por el color del fondo (gris, verde, azul, morado o dorado), y ponle EXACTAMENTE uno de los nombres de la lista de abajo, sin el color entre paréntesis.
3. Muchos materiales son el mismo dibujo en varios colores (libros de talento, gemas, botín de enemigos, materiales de arma): el color dice cuál es. Míralo con cuidado.
4. Si no estás seguro de cuál es, pon el nombre más probable y añade "dudoso": true.
5. Si una casilla no está en la lista (artefactos, armas, comida, piedras de forja, objetos de misión, etc.), ignórala.
6. Si el mismo material sale en dos capturas, ponlo una sola vez.
7. La Mora sale arriba en la Mochila; si se ve, inclúyela.
8. Las cantidades van como números enteros, sin puntos ni comas.

Entrégame el resultado como un archivo descargable llamado inventario.json con este contenido. Si no puedes crear archivos, responde SOLO con el JSON en un bloque de código, sin explicaciones antes ni después:
{
  "formato": "$importFormat",
  "materiales": [
    {"nombre": "Filosofía de la contienda", "cantidad": 12},
    {"nombre": "Guía de la contienda", "cantidad": 46, "dudoso": true}
  ]
}

Nombres válidos, por categoría (entre paréntesis, el color de su fondo):

$list''';
}

/// What an AI answer says the player owns.
class InventoryImport {
  const InventoryImport(this.counts, this.doubtful, this.unknown);

  /// Units owned, by item id.
  final Map<String, int> counts;

  /// Items the AI marked as not sure.
  final Set<String> doubtful;

  /// Names in the answer that match no item, as written.
  final List<String> unknown;
}

class InventoryImportException implements Exception {
  const InventoryImportException(this.message);
  final String message;
  @override
  String toString() => message;
}

int? _amount(Object? value) {
  if (value is int) return value < 0 ? null : value;
  if (value is double) return value < 0 ? null : value.round();
  if (value is String) {
    final digits = value.replaceAll(RegExp(r'[^0-9]'), '');
    return digits.isEmpty ? null : int.tryParse(digits);
  }
  return null;
}

/// Reads the AI's answer: the JSON asked for (inside ``` fences or not),
/// a plain {"name": count} object, or lines like "Name: 12".
InventoryImport readInventoryImport(String text, CatalogBundle bundle) {
  final items = importableItems(bundle);
  final byName = <String, String>{
    for (final e in items.entries) normalizeName(e.value): e.key,
  };
  // The catalog names of EXP items also count.
  for (final r in bundle.records) {
    if (items.containsKey(r.id)) byName[normalizeName(r.name)] = r.id;
  }

  final entries = <(String, int, bool)>[];
  final start = text.indexOf('{');
  final end = text.lastIndexOf('}');
  Object? json;
  if (start >= 0 && end > start) {
    try {
      json = jsonDecode(text.substring(start, end + 1));
    } on FormatException {
      json = null;
    }
  }
  if (json is Map) {
    final list = json['materiales'] ?? json['materials'] ?? json['items'];
    if (list is List) {
      for (final item in list.whereType<Map>()) {
        final name = item['nombre'] ?? item['name'];
        final count = _amount(
          item['cantidad'] ?? item['count'] ?? item['quantity'],
        );
        if (name is String && count != null) {
          entries.add((name, count, item['dudoso'] == true));
        }
      }
    } else {
      json.forEach((key, value) {
        final count = _amount(value);
        if (key is String && count != null) entries.add((key, count, false));
      });
    }
  } else {
    final line = RegExp(r'^\s*[-*•]?\s*(.+?)\s*[:=x×-]\s*([\d.,\s]+)\s*$');
    for (final l in const LineSplitter().convert(text)) {
      final m = line.firstMatch(l);
      final count = m == null ? null : _amount(m.group(2));
      if (m != null && count != null) entries.add((m.group(1)!, count, false));
    }
  }
  if (entries.isEmpty) {
    throw const InventoryImportException(
      'No encontré materiales en el texto. Pega la respuesta completa de la '
      'IA (el JSON que empieza con { y termina con }).',
    );
  }

  final counts = <String, int>{};
  final doubtful = <String>{};
  final unknown = <String>[];
  for (final (name, count, unsure) in entries) {
    // "Guía de la contienda (verde)": the color is not part of the name.
    final clean = name.replaceAll(RegExp(r'\([^)]*\)'), '');
    final id = byName[normalizeName(clean)];
    if (id == null) {
      if (!unknown.contains(name)) unknown.add(name);
      continue;
    }
    // Seen in two screenshots: the same stack, keep the larger number.
    final before = counts[id];
    counts[id] = before == null || count > before ? count : before;
    if (unsure) doubtful.add(id);
  }
  return InventoryImport(counts, doubtful, unknown);
}
