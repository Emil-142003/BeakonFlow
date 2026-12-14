import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';
import 'api.dart';
import 'delivery_proof.dart';
import 'driver_history.dart';
import 'strings.dart';
import 'screens.dart';

/// Delivery staff: go on duty, choose an open order in their district (or accept an offered one), collect, deliver.
class DriverScreen extends StatefulWidget {
  const DriverScreen({super.key});
  @override
  State<DriverScreen> createState() => _DriverState();
}

class _DriverState extends State<DriverScreen> {
  late Future<List> f = load();
  bool onDuty = false;
  String approval = 'approved'; // pending until the district admin approves the driver
  bool busy = false;
  Timer? refresh;
  StreamSubscription<Position>? gps;
  bool sending = false;
  String? gpsError; // why the location cannot be shared, shown to the driver

  Future<List> load() => Future.wait([Api.get('/driver/me'), Api.get('/driver/tasks'), Api.get('/driver/orders')]).then((v) {
        final now = (v[2] as Map)['approval'] as String;
        if (mounted && now != approval) setState(() => approval = now);
        return v.cast<dynamic>();
      });

  void reload() {
    if (!mounted) return;
    final next = load();
    setState(() { f = next; });
  }

  @override
  void initState() {
    super.initState();
    _push();
    f.then((v) { // still on duty from last time: show it and keep sharing the location
      if (mounted && !onDuty && (v[0] as Map)['status'] == 'available') {
        setState(() => onDuty = true);
        _startGps(ask: false); // the notification permission may be on screen: do not ask for two at once
      }
    }).ignore();
    refresh = Timer.periodic(const Duration(seconds: 30), (_) => reload()); // new orders appear without a push
  }

  @override
  void dispose() {
    gps?.cancel();
    refresh?.cancel();
    super.dispose();
  }

  Future<void> _push() async {
    final m = FirebaseMessaging.instance;
    await m.requestPermission();
    final t = await m.getToken();
    if (t != null) {
      try { await Api.patch('/driver/me', {'token': t}); } catch (_) {}
    }
    FirebaseMessaging.onMessage.listen((msg) {
      if (!mounted) return;
      say(context, msg.notification?.title ?? 'New delivery');
      reload();
    });
  }

  /// Null when the location can be used, otherwise the reason to show the driver.
  Future<String?> _gpsProblem(bool ask) async {
    if (!await Geolocator.isLocationServiceEnabled()) return 'Turn on location on your phone to go on duty.';
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied && ask) p = await Geolocator.requestPermission();
    return p == LocationPermission.always || p == LocationPermission.whileInUse ? null : 'Allow location access to go on duty. Deliveries are tracked with it.';
  }

  /// Shares the location about every 30 seconds while on duty. Returns false if the location cannot be used.
  Future<bool> _startGps({bool ask = true}) async {
    String? problem;
    try {
      problem = await _gpsProblem(ask);
    } catch (_) {
      problem = 'Could not read your location. Please try again.';
    }
    if (!mounted) return false;
    setState(() => gpsError = problem);
    if (problem != null) return false;
    await gps?.cancel();
    if (!mounted) return false;
    final settings = defaultTargetPlatform == TargetPlatform.android
        ? AndroidSettings(
            accuracy: LocationAccuracy.high,
            intervalDuration: const Duration(seconds: 30),
            // Google's location client fails in the background when the phone's "Location Accuracy" setting is off.
            forceLocationManager: true,
            // Keeps tracking alive while the driver uses another app, such as Google Maps.
            foregroundNotificationConfig: ForegroundNotificationConfig(
              notificationTitle: tr(context, 'On duty'),
              notificationText: tr(context, 'BeaconFlow is sharing your location for deliveries.'),
              enableWakeLock: true,
              setOngoing: true,
            ),
          )
        : const LocationSettings(accuracy: LocationAccuracy.high);
    gps = Geolocator.getPositionStream(locationSettings: settings).listen(_sendLocation, onError: (_) {
      if (mounted) setState(() => gpsError = 'Could not read your location. Please try again.');
    });
    return true;
  }

  Future<void> claim(String id) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await Api.post('/driver/orders/$id/claim', {}); // never queued offline: another driver could take it meanwhile
      if (mounted) say(context, tr(context, 'Order added to your deliveries'));
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } catch (_) {
      if (mounted) say(context, tr(context, 'You need an internet connection to choose an order'));
    }
    busy = false;
    reload();
  }

  /// Never queued offline: an old position sent later would show the driver in the wrong place.
  Future<void> _sendLocation(Position p) async {
    if (gpsError != null && mounted) setState(() => gpsError = null);
    if (sending) return;
    sending = true;
    final here = {'lat': p.latitude, 'lon': p.longitude};
    try {
      await Api.patch('/driver/me', here);
      final tasks = (await Api.get('/driver/tasks')) as List;
      for (final t in tasks.where((t) => t['status'] == 'in_transit')) {
        await Api.post('/driver/tasks/${t['id']}/location', here);
      }
    } catch (_) {
      // no network: the next position is sent in about 30 seconds
    } finally {
      sending = false;
    }
  }

  Future<void> duty(bool v) async {
    if (v && !await _startGps()) return; // no location, no tracking: stay off duty
    if (!v) {
      await gps?.cancel();
      gps = null;
      gpsError = null;
    }
    try {
      await Api.write('PATCH', '/driver/me', {'status': v ? 'available' : 'offline'});
    } on ApiError catch (e) {
      if (v) await gps?.cancel();
      if (mounted) say(context, e.message);
      return;
    }
    if (!mounted) return;
    setState(() => onDuty = v);
    reload();
  }

  Future<void> act(String id, String a) async {
    Map<String, dynamic> proof = {};
    if (a == 'delivered') {
      final value = await collectDeliveryProof(context);
      if (value == null) return;
      proof = value;
    }
    try {
      await Api.write('POST', '/driver/tasks/$id/$a', proof);
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    }
    reload();
  }

  Future<void> nav(num lat, num lon) => launchUrl(Uri.parse('https://www.google.com/maps/dir/?api=1&destination=$lat,$lon'), mode: LaunchMode.externalApplication);

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: FutureBuilder<List>(future: f, builder: (_, s) => Text(s.hasData ? '${tr(context, (s.data![2] as Map)['district'] ?? '')} ${tr(context, 'district')}' : tr(context, 'Driver'))), actions: [
          const LanguageButton(),
          IconButton(tooltip: tr(context, 'Delivery history'), icon: const Icon(Icons.history), onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const DriverHistoryScreen()))),
          IconButton(icon: const Icon(Icons.refresh), onPressed: reload),
          IconButton(icon: const Icon(Icons.logout), onPressed: () => FirebaseAuth.instance.signOut()),
        ]),
        body: Column(children: [
          const PendingBanner(),
          SwitchListTile(title: Text(tr(context, 'On duty')), subtitle: Text(tr(context, 'Turn on to receive deliveries. Your location is shared while on duty.')), value: onDuty, onChanged: approval == 'approved' || onDuty ? duty : null),
          if (approval != 'approved')
            ListTile(
              leading: Icon(approval == 'pending' ? Icons.hourglass_top : Icons.block, color: Colors.orange),
              title: Text(tr(context, approval == 'pending' ? 'Waiting for approval by your district admin. You can take orders once you are approved.' : 'Your account has been blocked by the district admin.')),
            ),
          if (gpsError != null)
            ListTile(
              leading: const Icon(Icons.location_off, color: Colors.red),
              title: Text(tr(context, gpsError!), style: const TextStyle(color: Colors.red)),
              trailing: TextButton(onPressed: Geolocator.openAppSettings, child: Text(tr(context, 'Settings'))),
            ),
          Expanded(
            child: FutureBuilder<List>(
              future: f,
              builder: (_, s) {
                if (s.hasError) return Center(child: Text('${s.error}'));
                if (!s.hasData) return const Center(child: CircularProgressIndicator());
                final me = s.data![0] as Map, tasks = s.data![1] as List, open = s.data![2] as Map, orders = open['orders'] as List;
                return ListView(padding: const EdgeInsets.all(12), children: [
                  Text('${me['name'] ?? ''} · ${tr(context, me['vehicle'] ?? '')} · ${tr(context, 'space left')}: ${open['free_kg']} / ${open['capacity_kg']} kg'),
                  const SizedBox(height: 12),
                  Text(tr(context, 'My deliveries'), style: Theme.of(context).textTheme.titleMedium),
                  if (tasks.isEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(tr(context, approval == 'approved' ? 'No deliveries yet. Choose an order below.' : 'No deliveries yet.'))),
                  for (final t in tasks)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                            Text(tr(context, '${t['priority']} priority'), style: TextStyle(fontWeight: FontWeight.bold, color: statusColor(t['priority']))),
                            Text(tr(context, '${t['status']}'.replaceAll('_', ' '))),
                          ]),
                          const SizedBox(height: 6),
                          Text((t['items'] as Map).entries.map((e) => '${e.value} ${e.key}').join(', ') + ' (${t['load_kg']} kg)'),
                          const SizedBox(height: 6),
                          Text('1. Collect from ${t['depot_name']}'),
                          Text('2. Deliver to ${t['camp_name']}'),
                          const SizedBox(height: 8),
                          Wrap(spacing: 8, children: [
                            if (t['status'] == 'assigned') ...[
                              FilledButton(onPressed: () => act(t['id'], 'accept'), child: Text(tr(context, 'Accept'))),
                              OutlinedButton(onPressed: () => act(t['id'], 'decline'), child: Text(tr(context, 'Decline'))),
                            ],
                            if (t['status'] == 'accepted') ...[
                              OutlinedButton(onPressed: () => nav(t['depot_lat'], t['depot_lon']), child: Text(tr(context, 'Navigate to depot'))),
                              FilledButton(onPressed: () => act(t['id'], 'collected'), child: Text(tr(context, 'Collected items'))),
                              TextButton(onPressed: () => act(t['id'], 'decline'), child: Text(tr(context, 'Give back'))),
                            ],
                            if (t['status'] == 'in_transit') ...[
                              OutlinedButton(onPressed: () => nav(t['camp_lat'], t['camp_lon']), child: Text(tr(context, 'Navigate to camp'))),
                              FilledButton(onPressed: () => act(t['id'], 'delivered'), child: Text(tr(context, 'Delivered'))),
                            ],
                          ]),
                        ]),
                      ),
                    ),
                  if (approval == 'approved') ...[
                  const SizedBox(height: 12),
                  Text('${tr(context, 'Open orders in your district')} (${orders.length})', style: Theme.of(context).textTheme.titleMedium),
                  if (!onDuty && approval == 'approved') Padding(padding: const EdgeInsets.only(top: 4), child: Text(tr(context, 'Turn on On duty to choose an order.'))),
                  if (orders.isEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(tr(context, 'No open orders right now.'))),
                  ],
                  for (final o in orders)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(tr(context, '${o['priority']} priority'), style: TextStyle(fontWeight: FontWeight.bold, color: statusColor(o['priority']))),
                          const SizedBox(height: 6),
                          Text('${(o['items'] as Map).entries.map((e) => '${e.value} ${tr(context, e.key)}').join(', ')} (${o['load_kg']} kg)'),
                          const SizedBox(height: 6),
                          Text('${o['depot_name']} → ${o['camp_name']} · ${o['distance_km']} km · ${tr(context, 'about')} ${o['minutes']} ${tr(context, 'min')}'),
                          if (o['fits'] != true) Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr(context, 'More than your vehicle can carry in one trip'), style: const TextStyle(color: Colors.orange))),
                          const SizedBox(height: 8),
                          FilledButton(onPressed: onDuty && !busy ? () => claim(o['id']) : null, child: Text(tr(context, 'Choose this order'))),
                        ]),
                      ),
                    ),
                ]);
              },
            ),
          ),
        ]),
      );
}
