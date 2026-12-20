import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../builds/data/build_repository.dart';
import '../builds/domain/build.dart';
import '../builds/presentation/build_page.dart' show formatNumber, materialIcon;
import '../catalog/data/genshin_api_catalog.dart' show moraId;
import '../catalog/domain/catalog.dart';
import '../progression/domain/inventory_plan.dart';
import 'inventory_import.dart';

/// Units of [id] in [inventory] (EXP books, ores and Mora included).
int ownedCount(Inventory inventory, String id) {
  final b = characterExpItems.indexWhere((e) => e.id == id);
  if (b >= 0) return inventory.characterBooks[b];
  final o = weaponExpItems.indexWhere((e) => e.id == id);
  if (o >= 0) return inventory.weaponOres[o];
  if (id == moraId) return inventory.mora;
  return inventory.materials[id] ?? 0;
}

/// Pastes another AI's reading of the in-game bag, shows what changes and
/// saves it. Pops with the counts saved, or null.
class InventoryImportDialog extends ConsumerStatefulWidget {
  const InventoryImportDialog({required this.bundle, super.key});
  final CatalogBundle bundle;

  @override
  ConsumerState<InventoryImportDialog> createState() =>
      _InventoryImportDialogState();
}

class _InventoryImportDialogState extends ConsumerState<InventoryImportDialog> {
  final text = TextEditingController();
  InventoryImport? result;
  Inventory? current;
  final skipped = <String>{};
  String? error, notice;
  bool busy = false;

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  Future<void> _copyPrompt() async {
    await Clipboard.setData(
      ClipboardData(text: inventoryPrompt(widget.bundle)),
    );
    if (mounted) {
      setState(
        () => notice = 'Instrucciones copiadas. Pégalas en la IA y luego mándale tus capturas.',
      );
    }
  }

  /// Opens the inventario.json the AI gave and reviews it right away.
  Future<void> _openFile() async {
    try {
      final file = await FilePicker.pickFile(
        dialogTitle: 'Abre el inventario.json de la IA',
        type: FileType.custom,
        allowedExtensions: const ['json', 'txt'],
      );
      if (file == null || !mounted) return;
      final content = utf8.decode(
        await file.readAsBytes(),
        allowMalformed: true,
      );
      if (!mounted) return;
      setState(() => text.text = content);
      await _review();
    } catch (_) {
      if (mounted) setState(() => error = 'No se pudo abrir el archivo.');
    }
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text case final t? when t.trim().isNotEmpty) {
      setState(() => text.text = t);
    }
  }

  Future<void> _review() async {
    setState(() {
      error = null;
      busy = true;
    });
    try {
      final read = readInventoryImport(text.text, widget.bundle);
      final inventory = await ref.read(buildRepositoryProvider).inventory();
      if (!mounted) return;
      setState(() {
        result = read;
        current = inventory;
        skipped.clear();
      });
    } on InventoryImportException catch (e) {
      setState(() => error = e.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Map<String, int> get _changes => {
    for (final e in result!.counts.entries)
      if (!skipped.contains(e.key) && ownedCount(current!, e.key) != e.value)
        e.key: e.value,
  };

  Future<void> _save() async {
    final changes = _changes;
    setState(() => busy = true);
    try {
      final repo = ref.read(buildRepositoryProvider);
      await repo.setOwned(changes);
      await repo.log(
        'Inventario importado: ${changes.length} '
        'material${changes.length == 1 ? '' : 'es'} actualizado'
        '${changes.length == 1 ? '' : 's'}.',
      );
      ref.invalidate(inventoryProvider);
      ref.invalidate(historyProvider);
      if (mounted) Navigator.pop(context, changes);
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          error = 'No se pudo guardar el inventario.';
        });
      }
    }
  }

  Widget _pasteStep(ThemeData theme) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(
        '1. Copia las instrucciones y pégalas en una IA (Gemini, ChatGPT, '
        'Claude…).\n'
        '2. Mándale las capturas de tu Mochila: materiales de mejora de '
        'personaje y de arma. Cuando termines, escribe LISTO.\n'
        '3. Abre aquí el inventario.json que te dé. Si solo te dio el '
        'texto, cópialo y pégalo abajo.',
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            key: const ValueKey('import-copy-prompt'),
            onPressed: _copyPrompt,
            icon: const Icon(Icons.copy_outlined),
            label: const Text('Copiar instrucciones para la IA'),
          ),
          FilledButton.tonalIcon(
            key: const ValueKey('import-open-file'),
            onPressed: busy ? null : _openFile,
            icon: const Icon(Icons.file_open_outlined),
            label: const Text('Abrir archivo .json'),
          ),
        ],
      ),
      if (notice != null) ...[
        const SizedBox(height: 8),
        Text(notice!, style: TextStyle(color: theme.colorScheme.primary)),
      ],
      const SizedBox(height: 16),
      TextField(
        key: const ValueKey('import-text'),
        controller: text,
        minLines: 6,
        maxLines: 12,
        style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
        decoration: InputDecoration(
          labelText: 'Respuesta de la IA',
          hintText: '{ "formato": "$importFormat", "materiales": [ … ] }',
          alignLabelWithHint: true,
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            tooltip: 'Pegar',
            icon: const Icon(Icons.content_paste),
            onPressed: _paste,
          ),
        ),
        onChanged: (_) => setState(() => error = null),
      ),
    ],
  );

  Widget _reviewStep(ThemeData theme) {
    final r = result!;
    final byId = {for (final x in widget.bundle.records) x.id: x};
    final names = importableItems(widget.bundle);
    final ids = r.counts.keys.toList()
      ..sort((a, b) {
        // Doubtful first, then changed, then the rest by name.
        int rank(String id) => r.doubtful.contains(id)
            ? 0
            : ownedCount(current!, id) != r.counts[id]
            ? 1
            : 2;
        final c = rank(a).compareTo(rank(b));
        return c != 0 ? c : names[a]!.compareTo(names[b]!);
      });
    final same = ids
        .where((id) => ownedCount(current!, id) == r.counts[id])
        .length;
    final amber = Colors.amber.shade700;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'La IA leyó ${ids.length} materiales: ${_changes.length} cambian'
          '${same > 0 ? ' y $same ya estaban igual' : ''}. '
          'Quita la marca de lo que no quieras cambiar.',
        ),
        if (r.doubtful.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Los marcados en amarillo la IA no los tenía claros: revísalos.',
              style: TextStyle(color: amber),
            ),
          ),
        if (r.unknown.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'No reconocí y no se guardan: ${r.unknown.join(', ')}.',
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        const SizedBox(height: 8),
        for (final id in ids)
          Builder(
            builder: (context) {
              final before = ownedCount(current!, id);
              final after = r.counts[id]!;
              final unsure = r.doubtful.contains(id);
              final changed = before != after;
              return CheckboxListTile(
                key: ValueKey('import-row-$id'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: changed && !skipped.contains(id),
                onChanged: changed
                    ? (on) => setState(
                        () => on == true ? skipped.remove(id) : skipped.add(id),
                      )
                    : null,
                secondary: materialIcon(byId[id]?.image),
                title: Text(
                  names[id]!,
                  style: unsure ? TextStyle(color: amber) : null,
                ),
                subtitle: Text(
                  changed
                      ? '${formatNumber(before)} → ${formatNumber(after)}'
                            '${unsure ? ' · revisa' : ''}'
                      : 'Ya tenías ${formatNumber(after)}',
                ),
              );
            },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final reviewing = result != null;
    return AlertDialog(
      title: const Text('Importar inventario'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (reviewing) _reviewStep(theme) else _pasteStep(theme),
              if (error != null) ...[
                const SizedBox(height: 12),
                Text(error!, style: TextStyle(color: theme.colorScheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy
              ? null
              : reviewing
              ? () => setState(() => result = null)
              : () => Navigator.pop(context),
          child: Text(reviewing ? 'Atrás' : 'Cancelar'),
        ),
        if (reviewing)
          FilledButton(
            key: const ValueKey('import-save'),
            onPressed: busy || _changes.isEmpty ? null : _save,
            child: Text(
              _changes.isEmpty
                  ? 'Nada que cambiar'
                  : 'Guardar ${_changes.length} cambio'
                        '${_changes.length == 1 ? '' : 's'}',
            ),
          )
        else
          FilledButton(
            key: const ValueKey('import-review'),
            onPressed: busy || text.text.trim().isEmpty ? null : _review,
            child: const Text('Revisar'),
          ),
      ],
    );
  }
}
