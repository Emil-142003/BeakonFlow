import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'screens.dart';
import 'strings.dart';
import 'tracking.dart' show osmCredit, osmTiles;

/// District admin: approve new drivers and block or restore existing ones.
class DriversScreen extends StatefulWidget {
  final String district;
  const DriversScreen(this.district, {super.key});
  @override
  State<DriversScreen> createState() => _DriversState();
}

class _DriversState extends State<DriversScreen> {
  late Future<List> f = load();
  bool busy = false;

  Future<List> load() async => await Api.get('/admin/drivers') as List;

  void reload() {
    final next = load();
    setState(() { f = next; });
  }

  Future<void> decide(Map d, bool approved) async {
    if (!approved && !await _confirm(context, '${tr(context, 'Block this driver?')} ${d['name']}', tr(context, 'They cannot take orders until you approve them again.'), tr(context, 'Block'))) return;
    setState(() => busy = true);
    try {
      await Api.patch('/admin/drivers/${d['uid']}', {'approved': approved});
    } catch (e) {
      if (mounted) _fail(context, e);
    }
    if (!mounted) return;
    busy = false;
    reload();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, 'Drivers')), actions: [IconButton(icon: const Icon(Icons.refresh), onPressed: reload)]),
        body: FutureBuilder<List>(
          future: f,
          builder: (_, s) {
            if (s.hasError) return Center(child: Text('${s.error}'));
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            if (s.data!.isEmpty) return Center(child: Text(tr(context, 'No drivers have signed up in this district yet.')));
            return ListView(padding: const EdgeInsets.all(12), children: [
              for (final d in s.data!)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        Expanded(child: Text('${d['name']}', style: Theme.of(context).textTheme.titleMedium)),
                        Text(
                          tr(context, const {'pending': 'Waiting for approval', 'blocked': 'Blocked'}[d['approval']] ?? (d['on_duty'] == true ? 'On duty' : 'Approved')),
                          style: TextStyle(fontWeight: FontWeight.bold, color: {'pending': Colors.orange, 'blocked': Colors.red}[d['approval']] ?? Colors.green),
                        ),
                      ]),
                      Text('${tr(context, '${d['vehicle']}')} · ${d['phone']}'),
                      const SizedBox(height: 8),
                      Wrap(spacing: 8, children: [
                        if (d['approval'] != 'approved') FilledButton(onPressed: busy ? null : () => decide(d, true), child: Text(tr(context, 'Approve'))),
                        if (d['approval'] != 'blocked') OutlinedButton(onPressed: busy ? null : () => decide(d, false), child: Text(tr(context, d['approval'] == 'pending' ? 'Reject' : 'Block'))),
                        if ('${d['phone']}'.isNotEmpty)
                          TextButton.icon(icon: const Icon(Icons.call), label: Text(tr(context, 'Call driver')), onPressed: () => launchUrl(Uri(scheme: 'tel', path: '${d['phone']}'))),
                      ]),
                    ]),
                  ),
                ),
            ]);
          },
        ),
      );
}

/// District admin: add, edit and remove camps and depots.
class PlacesScreen extends StatefulWidget {
  final String district;
  const PlacesScreen(this.district, {super.key});
  @override
  State<PlacesScreen> createState() => _PlacesState();
}

class _PlacesState extends State<PlacesScreen> {
  late Future<Map> f = load();

  Future<Map> load() async => await Api.get('/admin/places') as Map;

  void reload() {
    final next = load();
    setState(() { f = next; });
  }

  Future<void> edit(bool camp, Map? place, List center) async {
    final saved = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => _PlaceForm(camp: camp, place: place, center: LatLng((center[0] as num).toDouble(), (center[1] as num).toDouble()))));
    if (saved == true && mounted) reload();
  }

  Future<void> remove(bool camp, Map place) async {
    if (!await _confirm(context, '${tr(context, 'Remove')} ${place['name']}?', tr(context, 'This cannot be undone.'), tr(context, 'Remove'))) return;
    try {
      await Api.delete('/admin/${camp ? 'camps' : 'depots'}/${place['id']}');
    } catch (e) {
      if (mounted) _fail(context, e);
    }
    if (mounted) reload();
  }

  Widget _tile(bool camp, Map p, List center) => Card(
        child: ListTile(
          leading: Icon(camp ? Icons.home : Icons.warehouse),
          title: Text('${p['name']}'),
          subtitle: Text([
            if (camp) '${p['population']} ${tr(context, 'people')} · ${p['days_left']} ${tr(context, 'days of supplies')}' else (p['stock'] as Map).entries.map((e) => '${e.value} ${tr(context, e.key)}').join(', '),
            if (p['sample'] == true) tr(context, 'Sample data'),
          ].join('\n')),
          onTap: () => edit(camp, p, center),
          trailing: IconButton(tooltip: tr(context, 'Remove'), icon: const Icon(Icons.delete_outline), onPressed: () => remove(camp, p)),
        ),
      );

  Widget _header(String title, VoidCallback? add, String addLabel) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(children: [
          Expanded(child: Text(title, style: Theme.of(context).textTheme.titleMedium)),
          TextButton.icon(icon: const Icon(Icons.add), label: Text(tr(context, addLabel)), onPressed: add),
        ]),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, 'Camps and depots')), actions: [IconButton(icon: const Icon(Icons.refresh), onPressed: reload)]),
        body: FutureBuilder<Map>(
          future: f,
          builder: (_, s) {
            if (s.hasError) return Center(child: Text('${s.error}'));
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            final d = s.data!, camps = d['camps'] as List, depots = d['depots'] as List, center = d['center'] as List;
            return ListView(padding: const EdgeInsets.all(12), children: [
              _header('${tr(context, 'Camps')} (${camps.length}/${d['max_camps']})', camps.length >= (d['max_camps'] as int) ? null : () => edit(true, null, center), 'Add camp'),
              for (final c in camps) _tile(true, c, center),
              const SizedBox(height: 12),
              _header('${tr(context, 'Depots')} (${depots.length})', () => edit(false, null, center), 'Add depot'),
              for (final p in depots) _tile(false, p, center),
            ]);
          },
        ),
      );
}

class _PlaceForm extends StatefulWidget {
  final bool camp;
  final Map? place;
  final LatLng center;
  const _PlaceForm({required this.camp, required this.place, required this.center});
  @override
  State<_PlaceForm> createState() => _PlaceFormState();
}

class _PlaceFormState extends State<_PlaceForm> {
  final form = GlobalKey<FormState>();
  late final name = TextEditingController(text: widget.place?['name'] ?? '');
  late final people = TextEditingController(text: '${widget.place?['population'] ?? ''}');
  late final days = TextEditingController(text: '${widget.place?['days_left'] ?? ''}');
  late final stock = {for (final s in supplies) s.$1: TextEditingController(text: '${_held(s.$1)}')};
  late int road = widget.place?['road'] ?? 2;
  late LatLng? at = widget.place == null ? null : LatLng((widget.place!['lat'] as num).toDouble(), (widget.place!['lon'] as num).toDouble());
  bool busy = false;
  String? err;

  int _held(String k) => ((widget.place?['stock'] as Map?)?[k] as num?)?.toInt() ?? 0;

  @override
  void dispose() {
    for (final c in [name, people, days, ...stock.values]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> save() async {
    if (busy || !form.currentState!.validate()) return;
    if (at == null) return setState(() => err = 'Choose the location on the map');
    setState(() { busy = true; err = null; });
    final body = {
      'name': name.text.trim(), 'lat': at!.latitude, 'lon': at!.longitude,
      if (widget.camp) ...{'population': int.parse(people.text.trim()), 'days_left': double.parse(days.text.trim()), 'road': road},
      // Only changed amounts are sent, so stock reserved by an order meanwhile is not overwritten.
      if (!widget.camp) 'stock': {for (final e in stock.entries) if (widget.place == null || int.parse(e.value.text.trim()) != _held(e.key)) e.key: int.parse(e.value.text.trim())},
    };
    final path = '/admin/${widget.camp ? 'camps' : 'depots'}';
    try {
      widget.place == null ? await Api.post(path, body) : await Api.put('$path/${widget.place!['id']}', body);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() { busy = false; err = e is ApiError ? e.message : 'Could not connect. Please try again.'; });
    }
  }

  Widget _number(TextEditingController c, String label, {bool decimal = false, num min = 0, num max = 10000000}) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: TextFormField(
          controller: c,
          keyboardType: TextInputType.numberWithOptions(decimal: decimal),
          decoration: InputDecoration(labelText: tr(context, label)),
          validator: (v) {
            final n = decimal ? double.tryParse((v ?? '').trim()) : int.tryParse((v ?? '').trim());
            return n == null || n < min || n > max ? tr(context, 'Enter a valid number') : null;
          },
        ),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, widget.place == null ? (widget.camp ? 'Add camp' : 'Add depot') : (widget.camp ? 'Edit camp' : 'Edit depot')))),
        body: Form(
          key: form,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              TextFormField(controller: name, maxLength: 80, decoration: InputDecoration(labelText: tr(context, 'Name')), validator: (v) => (v ?? '').trim().length < 3 ? tr(context, 'Enter a name') : null),
              OutlinedButton.icon(
                icon: const Icon(Icons.place),
                label: Text(at == null ? tr(context, 'Choose location on the map') : '${tr(context, 'Location')}: ${at!.latitude.toStringAsFixed(4)}, ${at!.longitude.toStringAsFixed(4)}'),
                onPressed: () async {
                  final p = await Navigator.push<LatLng>(context, MaterialPageRoute(builder: (_) => _MapPicker(start: at ?? widget.center, chosen: at)));
                  if (p != null && mounted) setState(() { at = p; err = null; });
                },
              ),
              if (widget.camp) ...[
                _number(people, 'Number of people', min: 1, max: 1000000),
                _number(days, 'Days of supplies left', decimal: true, max: 365),
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: DropdownButtonFormField<int>(
                    value: road,
                    decoration: InputDecoration(labelText: tr(context, 'Road to the camp')),
                    items: [for (final r in const [(2, 'Open'), (1, 'Difficult'), (0, 'Blocked (boat only)')]) DropdownMenuItem(value: r.$1, child: Text(tr(context, r.$2)))],
                    onChanged: (v) => road = v ?? road,
                  ),
                ),
              ] else
                for (final s in supplies) _number(stock[s.$1]!, s.$2),
              const SizedBox(height: 20),
              if (err != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(tr(context, err!), style: const TextStyle(color: Colors.red))),
              FilledButton(onPressed: busy ? null : save, child: Text(tr(context, 'Save'))),
            ]),
          ),
        ),
      );
}

class _MapPicker extends StatefulWidget {
  final LatLng start;
  final LatLng? chosen;
  const _MapPicker({required this.start, this.chosen});
  @override
  State<_MapPicker> createState() => _MapPickerState();
}

class _MapPickerState extends State<_MapPicker> {
  late LatLng? at = widget.chosen;
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, 'Tap the location'))),
        body: FlutterMap(
          options: MapOptions(
            initialCenter: widget.start,
            initialZoom: widget.chosen == null ? 10 : 13,
            interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
            onTap: (_, p) => setState(() => at = p),
          ),
          children: [
            osmTiles(),
            if (at != null) MarkerLayer(markers: [Marker(point: at!, width: 48, height: 48, alignment: Alignment.topCenter, child: const Icon(Icons.location_pin, size: 48, color: Colors.red))]),
            osmCredit(),
          ],
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(padding: const EdgeInsets.all(12), child: FilledButton(onPressed: at == null ? null : () => Navigator.pop(context, at), child: Text(tr(context, 'Use this location')))),
        ),
      );
}

void _fail(BuildContext context, Object e) => say(context, e is ApiError ? e.message : tr(context, 'Could not connect. Please try again.'));

Future<bool> _confirm(BuildContext context, String title, String body, String action) async =>
    await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(title: Text(title), content: Text(body), actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr(c, 'Cancel'))),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(action)),
      ]),
    ) ??
    false;
