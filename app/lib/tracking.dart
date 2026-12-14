import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'strings.dart';

/// OpenStreetMap's public tile server, for light use only.
Widget osmTiles() => TileLayer(urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png', userAgentPackageName: 'com.example.beaconflow');

Widget osmCredit() => Align(
      alignment: Alignment.bottomRight,
      child: Container(
        color: Colors.white70,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: const Text('© OpenStreetMap contributors', style: TextStyle(fontSize: 10, color: Colors.black87)),
      ),
    );

/// Live tracking of one delivery: the driver moving on a map, arrival time, steps and a call button.
class TrackingScreen extends StatefulWidget {
  final String shipmentId;
  const TrackingScreen(this.shipmentId, {super.key});
  @override
  State<TrackingScreen> createState() => _TrackingState();
}

class _TrackingState extends State<TrackingScreen> with SingleTickerProviderStateMixin {
  final map = MapController();
  late final glide = AnimationController(vsync: this, duration: const Duration(seconds: 2));
  Map? t;
  String? err;
  Timer? poll;
  bool loading = false;
  LatLng? from, to; // the marker glides from its last position to the new one

  @override
  void initState() {
    super.initState();
    load();
    poll = Timer.periodic(const Duration(seconds: 10), (_) => load());
  }

  @override
  void dispose() {
    poll?.cancel();
    glide.dispose();
    map.dispose();
    super.dispose();
  }

  Future<void> load() async {
    if (loading) return;
    loading = true;
    try {
      final next = await Api.get('/shipments/${widget.shipmentId}/track') as Map;
      if (!mounted) return;
      final p = next['position'] as Map?;
      final here = p == null ? null : _point(p['lat'], p['lon']);
      if (here != to) {
        from = here == null ? null : (_driver ?? here);
        to = here;
        glide.forward(from: 0);
      }
      setState(() { t = next; err = null; });
      if (next['status'] == 'delivered') poll?.cancel();
    } catch (e) {
      if (mounted) setState(() => err = e is ApiError ? e.message : 'No connection. Showing the last known position.');
    } finally {
      loading = false;
    }
  }

  LatLng _point(num lat, num lon) => LatLng(lat.toDouble(), lon.toDouble());

  LatLng? get _driver {
    final a = from, b = to;
    if (a == null || b == null) return b;
    final v = Curves.easeInOut.transform(glide.value);
    return LatLng(a.latitude + (b.latitude - a.latitude) * v, a.longitude + (b.longitude - a.longitude) * v);
  }

  LatLng get _depot => _point(t!['depot_lat'], t!['depot_lon']);
  LatLng get _camp => _point(t!['camp_lat'], t!['camp_lon']);

  List<LatLng> get _route => [for (final p in t!['route'] as List) _point(p[0], p[1])];

  CameraFit _fit() => CameraFit.coordinates(coordinates: [_depot, _camp, if (to != null) to!, ..._route], padding: const EdgeInsets.all(56), maxZoom: 15);

  int get _step => const {'accepted': 1, 'in_transit': 2, 'delivered': 3}[t!['status']] ?? 0;

  String get _headline => const ['Finding a driver', 'Driver is going to the depot', 'On the way to your camp', 'Delivered'][_step];

  IconData get _vehicle =>
      const {'bike': Icons.two_wheeler, 'auto': Icons.electric_rickshaw, 'truck': Icons.local_shipping, 'boat': Icons.directions_boat}[(t!['driver'] as Map?)?['vehicle']] ?? Icons.airport_shuttle;

  Marker _pin(LatLng at, IconData icon, Color color, {double size = 40}) => Marker(
        point: at,
        width: size,
        height: size,
        child: Container(
          decoration: BoxDecoration(color: color, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 3), boxShadow: const [BoxShadow(blurRadius: 6, color: Colors.black38)]),
          child: Icon(icon, color: Colors.white, size: size * .55),
        ),
      );

  Widget _map() => AnimatedBuilder(
        animation: glide,
        builder: (context, _) {
          final d = _driver, main = Theme.of(context).colorScheme.primary;
          return FlutterMap(
            mapController: map,
            options: MapOptions(initialCameraFit: _fit(), interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate)),
            children: [
              osmTiles(),
              PolylineLayer(polylines: [
                // Solid when it follows the roads, dashed when it is only a straight-line estimate.
                Polyline(points: _route, color: d == null ? Colors.grey : main, strokeWidth: 5, pattern: t!['by_road'] == true ? const StrokePattern.solid() : StrokePattern.dashed(segments: const [10, 8])),
              ]),
              MarkerLayer(markers: [
                _pin(_depot, Icons.warehouse, Colors.brown),
                _pin(_camp, Icons.home, Colors.green.shade700),
                if (d != null) _pin(d, _vehicle, main, size: 52),
              ]),
              osmCredit(),
            ],
          );
        },
      );

  String _time(dynamic iso) => iso == null ? '' : TimeOfDay.fromDateTime(DateTime.parse(iso).toLocal()).format(context);

  String _eta(int m) => m < 60 ? '$m ${tr(context, 'min')}' : '${m ~/ 60} ${tr(context, 'h')} ${m % 60} ${tr(context, 'min')}';

  Widget _stepRow(int i, String label, dynamic at) {
    final done = i <= _step;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        Icon(done ? Icons.check_circle : Icons.radio_button_unchecked, color: done ? Colors.green : Colors.grey, size: 20),
        const SizedBox(width: 12),
        Expanded(child: Text(tr(context, label), style: TextStyle(fontWeight: i == _step ? FontWeight.bold : null, color: done ? null : Colors.grey))),
        Text(_time(at)),
      ]),
    );
  }

  Widget _panel() {
    final driver = t!['driver'] as Map?, p = t!['position'] as Map?, eta = t!['eta_minutes'] as int?;
    final old = p != null && (p['age_seconds'] as int) > 120;
    return ListView(padding: const EdgeInsets.all(16), children: [
      Text(tr(context, _headline), style: Theme.of(context).textTheme.titleLarge),
      if (eta != null) Text('${tr(context, 'Arriving in about')} ${_eta(eta)}', style: Theme.of(context).textTheme.titleMedium?.copyWith(color: Theme.of(context).colorScheme.primary)),
      if (eta != null) Text('${t!['distance_km']} km ${tr(context, t!['by_road'] == true ? 'by road' : 'estimated')}'),
      if (driver != null && p == null) Text(tr(context, 'Waiting for the driver’s location')),
      if (old) Text('${tr(context, 'Location last updated')} ${_eta((p['age_seconds'] as int) ~/ 60)} ${tr(context, 'ago')}', style: const TextStyle(color: Colors.orange)),
      if (err != null) Text(tr(context, err!), style: const TextStyle(color: Colors.red)),
      if (driver != null)
        Card(
          margin: const EdgeInsets.symmetric(vertical: 12),
          child: ListTile(
            leading: CircleAvatar(child: Icon(_vehicle)),
            title: Text('${driver['name']}'),
            subtitle: Text(tr(context, '${driver['vehicle']}')),
            trailing: '${driver['phone']}'.isEmpty
                ? null
                : IconButton.filled(tooltip: tr(context, 'Call driver'), icon: Icon(Icons.call, color: Theme.of(context).colorScheme.onPrimary), onPressed: () => launchUrl(Uri(scheme: 'tel', path: '${driver['phone']}'))),
          ),
        )
      else
        const SizedBox(height: 12),
      _stepRow(0, 'Order placed', t!['created']),
      _stepRow(1, 'Driver accepted', t!['accepted_at']),
      _stepRow(2, 'Items collected', t!['collected_at']),
      _stepRow(3, 'Delivered', t!['delivered_at']),
      const Divider(height: 24),
      Text('${t!['depot_name']} → ${t!['camp_name']}'),
      Text('${(t!['items'] as Map).entries.map((e) => '${e.value} ${tr(context, e.key)}').join(', ')} (${t!['load_kg']} kg)'),
    ]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, 'Track delivery')), actions: [
          if (t != null) IconButton(tooltip: tr(context, 'Show whole route'), icon: const Icon(Icons.center_focus_strong), onPressed: () => map.fitCamera(_fit())),
        ]),
        body: t == null
            ? Center(child: err == null ? const CircularProgressIndicator() : Text(tr(context, err!)))
            : Column(children: [Expanded(flex: 5, child: _map()), Expanded(flex: 5, child: _panel())]),
      );
}
