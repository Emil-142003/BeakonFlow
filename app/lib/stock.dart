import 'package:flutter/material.dart';

import 'api.dart';
import 'screens.dart';
import 'strings.dart';

String supplyName(BuildContext context, String key) =>
    tr(context, supplies.firstWhere((s) => s.$1 == key, orElse: () => (key, key, 0, (int p) => 0)).$2);

String itemsText(BuildContext context, Map items) =>
    items.entries.map((e) => '${supplyName(context, e.key)} ${e.value}').join(' · ');

/// Why a camp has its urgency score: the points from each factor.
class UrgencyReasons extends StatelessWidget {
  final Map camp;
  const UrgencyReasons(this.camp, {super.key});

  static const _names = {'supplies': 'Supplies left', 'population': 'People', 'road': 'Road', 'resupply': 'Time since resupply'};

  String _detail(BuildContext context, String factor) => switch (factor) {
    'supplies' => '${camp['days_left']} ${tr(context, 'days')}',
    'population' => '${camp['population']}',
    'road' => tr(context, const ['Blocked', 'Difficult', 'Open'][camp['road']]),
    _ => '${camp['hours_since_resupply']} ${tr(context, 'h')}',
  };

  @override
  Widget build(BuildContext context) => Column(children: [
    for (final r in (camp['reasons'] as List?) ?? const [])
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          Expanded(flex: 5, child: Text('${tr(context, _names[r['factor']] ?? r['factor'])}: ${_detail(context, r['factor'])}', style: Theme.of(context).textTheme.bodySmall)),
          Expanded(flex: 4, child: LinearProgressIndicator(value: (r['points'] as num) / (r['max'] as num), minHeight: 6, borderRadius: BorderRadius.circular(3))),
          SizedBox(width: 56, child: Text('${(r['points'] as num).round()} / ${r['max']}', textAlign: TextAlign.end, style: Theme.of(context).textTheme.bodySmall)),
        ]),
      ),
  ]);
}

/// Number boxes for every supply. Returns only the items that [keep] accepts, or null if cancelled.
Future<Map<String, int>?> askQuantities(BuildContext context, {required String title, String? help, Map current = const {}, bool changedOnly = false, List<Widget> Function(StateSetter)? top}) async {
  final boxes = {for (final s in supplies) s.$1: TextEditingController(text: changedOnly ? '${current[s.$1] ?? 0}' : '')};
  String? error;
  return showDialog<Map<String, int>>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (_, set) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (help != null) Text(help, style: Theme.of(context).textTheme.bodySmall),
            ...?top?.call(set),
            for (final s in supplies)
              TextField(controller: boxes[s.$1], keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr(context, s.$2))),
            if (error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(tr(context, 'Cancel'))),
          FilledButton(
            onPressed: () {
              final out = <String, int>{};
              for (final e in boxes.entries) {
                final text = e.value.text.trim();
                if (text.isEmpty) continue;
                final n = int.tryParse(text);
                if (n == null || n < 0 || n > 100000) return set(() => error = tr(context, 'Enter a valid number'));
                if (changedOnly ? n != (current[e.key] ?? 0) : n > 0) out[e.key] = n;
              }
              if (out.isEmpty && !changedOnly) return set(() => error = tr(context, 'Enter at least one quantity'));
              Navigator.pop(dialog, out);
            },
            child: Text(tr(context, 'Save')),
          ),
        ],
      ),
    ),
  );
}

/// Shows the depots that could serve this order, best first. Returns true if the volunteer wants to send it.
Future<bool> showDepotChoice(BuildContext context, List depots) async =>
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * .75),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Text(tr(context, 'Recommended depot and route'), style: Theme.of(context).textTheme.titleLarge)),
            Flexible(
              child: ListView(shrinkWrap: true, padding: const EdgeInsets.all(12), children: [
                if (depots.isEmpty) Text(tr(context, 'No depot in this district yet.')),
                for (final d in depots)
                  Card(
                    color: d['recommended'] == true ? Colors.green.withOpacity(.12) : null,
                    child: ListTile(
                      leading: Icon(d['recommended'] == true ? Icons.verified : Icons.warehouse_outlined, color: d['recommended'] == true ? Colors.green : null),
                      title: Text(d['name']),
                      subtitle: Text([
                        '${d['km']} km · ${d['minutes']} ${tr(context, 'min')} ${tr(context, d['by_road'] == true ? 'by road' : 'estimated')}',
                        if ((d['missing'] as Map).isEmpty && (d['why'] ?? '') == '') tr(context, 'Has everything you need'),
                        if ((d['missing'] as Map).isNotEmpty) '${tr(context, 'Can send')} ${d['percent']}%. ${tr(context, 'Short of')}: ${itemsText(context, d['missing'])}',
                        if ((d['why'] ?? '') != '') tr(context, '${d['why']}'),
                      ].join('\n')),
                      isThreeLine: true,
                    ),
                  ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(onPressed: depots.isEmpty || depots.first['percent'] == 0 && (depots.first['can_send'] as Map).values.every((v) => v == 0) ? null : () => Navigator.pop(sheet, true), child: Text(tr(context, 'Send request'))),
              ),
            ),
          ]),
        ),
      ),
    ) ??
    false;

/// All relief stock of one district in one place: incoming, available and distributed.
class InventoryView extends StatefulWidget {
  final String path;
  final bool canAdd; // the district's own admin records what arrives
  const InventoryView(this.path, {this.canAdd = false, super.key});
  @override
  State<InventoryView> createState() => _InventoryState();
}

class _InventoryState extends State<InventoryView> {
  late Future f = Api.get(widget.path);

  Future<void> _reload() async {
    setState(() { f = Api.get(widget.path); });
    await f.catchError((_) {});
  }

  Future<void> _incoming(List depots) async {
    var depot = depots.first['id'] as String;
    final source = TextEditingController();
    final id = Api.newId();
    final items = await askQuantities(
      context,
      title: tr(context, 'Record supplies that arrived'),
      top: (set) => [
        DropdownButtonFormField<String>(
          value: depot,
          isExpanded: true,
          decoration: InputDecoration(labelText: tr(context, 'Depot')),
          items: [for (final d in depots) DropdownMenuItem(value: d['id'] as String, child: Text(d['name']))],
          onChanged: (v) => set(() => depot = v!),
        ),
        TextField(controller: source, maxLength: 80, decoration: InputDecoration(labelText: tr(context, 'Sent by (for example, Civil Supplies)'))),
      ],
    );
    if (items == null || !mounted) return;
    try {
      await Api.post('/admin/depots/$depot/incoming', {'client_id': id, 'items': items, 'source': source.text.trim()});
      if (mounted) say(context, tr(context, 'Stock updated'));
      await _reload();
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } catch (_) {
      if (mounted) say(context, tr(context, 'Could not connect. Please try again.'));
    }
  }

  static const _kinds = {
    'incoming': ('Arrived at', Icons.south_west, Colors.green),
    'dispatched': ('Sent from', Icons.local_shipping, Colors.orange),
    'delivered': ('Delivered to', Icons.check_circle, Colors.blue),
    'donation': ('Donation received at', Icons.volunteer_activism, Colors.purple),
    'count': ('Counted at', Icons.fact_check, Colors.grey),
    'correction': ('Corrected at', Icons.edit, Colors.grey),
  };

  Widget _number(String label, Object value, [Color? color]) => Expanded(
    child: Column(children: [
      Text('$value', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: color)),
      Text(tr(context, label), textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
    ]),
  );

  @override
  Widget build(BuildContext context) => RefreshIndicator(
    onRefresh: _reload,
    child: FutureBuilder(
      future: f,
      builder: (_, s) {
        if (s.hasError) return ListView(padding: const EdgeInsets.all(24), children: [Text('${s.error}')]);
        if (!s.hasData) return const Center(child: CircularProgressIndicator());
        final d = s.data as Map, depots = d['depots'] as List;
        return ListView(padding: const EdgeInsets.all(12), children: [
          if (widget.canAdd && depots.isNotEmpty)
            FilledButton.icon(onPressed: () => _incoming(depots), icon: const Icon(Icons.add), label: Text(tr(context, 'Record supplies that arrived'))),
          const SizedBox(height: 8),
          for (final i in d['items'] as List)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Expanded(child: Text(supplyName(context, i['item']), style: Theme.of(context).textTheme.titleMedium)),
                    if (i['short_by'] > 0) Text('${tr(context, 'Low stock: short by')} ${i['short_by']}', style: const TextStyle(color: Colors.red, fontWeight: FontWeight.bold)),
                  ]),
                  const SizedBox(height: 8),
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    _number('Arrived', i['incoming']),
                    _number('In depots', i['available'], i['short_by'] > 0 ? Colors.red : null),
                    _number('On the way', i['on_the_way']),
                    _number('Distributed', i['distributed']),
                  ]),
                  const SizedBox(height: 6),
                  Text(
                    '${tr(context, 'In camps now')} ${i['in_camps']} · ${tr(context, 'Donated')} ${i['donated']}${i['donations_coming'] > 0 ? ' (${i['donations_coming']} ${tr(context, 'more promised')})' : ''}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ]),
              ),
            ),
          Padding(padding: const EdgeInsets.only(top: 12, bottom: 4), child: Text(tr(context, 'Stock by place'), style: const TextStyle(fontWeight: FontWeight.bold))),
          for (final p in [...depots, ...d['camps'] as List])
            ListTile(
              dense: true,
              leading: Icon(p.containsKey('short') ? Icons.holiday_village : Icons.warehouse),
              title: Text(p['name']),
              subtitle: Text((p['stock'] as Map).values.every((v) => v == 0) ? tr(context, 'Nothing recorded') : itemsText(context, Map.of(p['stock'])..removeWhere((_, v) => v == 0))),
            ),
          Padding(padding: const EdgeInsets.only(top: 12, bottom: 4), child: Text(tr(context, 'Stock record'), style: const TextStyle(fontWeight: FontWeight.bold))),
          if ((d['moves'] as List).isEmpty) Text(tr(context, 'Nothing recorded')),
          for (final m in d['moves'] as List)
            Builder(builder: (_) {
              final k = _kinds[m['kind']] ?? ('', Icons.inventory_2, Colors.grey);
              final t = DateTime.tryParse('${m['created']}')?.toLocal();
              return ListTile(
                dense: true,
                leading: Icon(k.$2, color: k.$3),
                title: Text('${tr(context, k.$1)} ${m['place']}'),
                subtitle: Text('${itemsText(context, m['items'])}\n${m['source']}${t == null ? '' : ' · ${t.day}/${t.month} ${TimeOfDay.fromDateTime(t).format(context)}'}'),
                isThreeLine: true,
              );
            }),
        ]);
      },
    ),
  );
}

String _percent(num n) => n < 1 ? '< 1%' : '${n.round()}%';

/// Date and time on this phone's clock, from the server's text.
String localTime(BuildContext context, String text) {
  final t = DateTime.tryParse(text)?.toLocal();
  return t == null ? '-' : '${t.day}/${t.month}/${t.year} ${TimeOfDay.fromDateTime(t).format(context)}';
}

/// The AI's chance of heavy rain, next to what is usual for the month.
class AiForecastCard extends StatelessWidget {
  final Map? ai;
  const AiForecastCard(this.ai, {super.key});
  @override
  Widget build(BuildContext context) {
    final a = ai;
    if (a == null) return const SizedBox();
    final color = {'High': Colors.red, 'Moderate': Colors.orange}[a['risk']] ?? Colors.green;
    return Card(
      child: ListTile(
        leading: Icon(Icons.auto_graph, color: color),
        title: Text('${tr(context, 'AI heavy rain risk')}: ${tr(context, a['risk'])}', style: TextStyle(color: color, fontWeight: FontWeight.bold)),
        subtitle: Text(
          '${_percent(a['chance_percent'])} ${tr(context, 'chance of')} ${a['heavy_rain_mm']} mm ${tr(context, 'or more in a day, within')} ${a['days_ahead']} ${tr(context, 'days')}\n'
          '${tr(context, 'Usual for this month')}: ${_percent(a['usual_percent'])} · ${tr(context, 'Rain in the last 7 days')}: ${a['rain_last_7_days_mm']} mm\n'
          '${tr(context, 'An estimate from past weather. Official warnings always come first.')}',
        ),
        isThreeLine: true,
      ),
    );
  }
}
