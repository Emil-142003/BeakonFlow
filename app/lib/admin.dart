import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';

import 'admin_dashboard.dart';
import 'admin_manage.dart';
import 'api.dart';
import 'screens.dart';
import 'stock.dart';
import 'strings.dart';

/// District admin home: weather and messages, then pre-stock, camps and donations for the district.
class AdminScreen extends StatefulWidget {
  final String district;
  const AdminScreen(this.district, {super.key});
  @override
  State<AdminScreen> createState() => _AdminState();
}

class _AdminState extends State<AdminScreen> {
  late Future<List> f = load();
  int waiting = 0; // drivers who need approval

  Future<void> _countWaiting() async {
    try {
      final rows = await Api.get('/admin/drivers') as List;
      if (mounted) setState(() => waiting = rows.where((d) => d['approval'] == 'pending').length);
    } catch (_) {}
  }

  Future<void> _open(Widget page) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => page));
    _countWaiting();
  }

  Future<List> load() async => [
    await Api.get('/districts/${widget.district}/weather'),
    await Api.get('/admin/notifications'),
  ];

  @override
  void initState() {
    super.initState();
    _push();
    _countWaiting();
  }

  Future<void> _push() async {
    final m = FirebaseMessaging.instance;
    await m.requestPermission();
    final t = await m.getToken();
    if (t != null) {
      try {
        await Api.post('/admin/devices', {'token': t}); // sent again at the next sign-in, so never queued
      } catch (_) {}
    }
    FirebaseMessaging.onMessage.listen((msg) {
      if (!mounted) return;
      say(context, msg.notification?.title ?? 'New alert');
      setState(() { f = load(); });
    });
  }

  Widget _weatherAndMessages(BuildContext context) => FutureBuilder<List>(
    future: f,
    builder: (_, s) {
      if (s.hasError) return Center(child: Text('${s.error}'));
      if (!s.hasData) return const Center(child: CircularProgressIndicator());
      final w = s.data![0] as Map, inbox = s.data![1] as List;
      final lc = levelColor(w['level']);
      return ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Card(
            color: lc.withOpacity(.15),
            child: ListTile(
              leading: Icon(Icons.water_drop, color: lc),
              title: Text('${widget.district}: ${tr(context, w['level'])} ${tr(context, w['official'] ? 'alert' : 'forecast')}'),
              subtitle: Text([
                if ((w['headline'] ?? '') != '') w['headline'],
                'Rain: ${w['rain_24h_mm'] ?? '-'} mm in the next 24 h, ${w['rain_72h_mm'] ?? '-'} mm in 72 h',
                if ((w['instruction'] ?? '') != '') 'Advice: ${w['instruction']}',
                'Source: ${w['source']}${w['source_stale'] == true ? ' (may be out of date)' : ''}',
              ].join('\n')),
              isThreeLine: true,
            ),
          ),
          AiForecastCard(w['ai']),
          Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(tr(context, 'Messages'))),
          if (inbox.isEmpty) Text(tr(context, 'No messages yet.')),
          for (final n in inbox)
            Card(
              child: ListTile(
                leading: Icon(
                  n['kind'] == 'low_stock' ? Icons.inventory_2 : n['kind'] == 'camp_loan' ? Icons.handshake : Icons.notifications_active,
                  color: n['kind'] == 'low_stock' ? Colors.red : levelColor(n['level']),
                ),
                title: Text(n['title']),
                subtitle: Text(n['body']),
                isThreeLine: true,
                trailing: n['ack'] == true
                    ? Text(tr(context, n['kind'] == 'camp_loan' ? 'Seen' : 'Stocked'))
                    : TextButton(
                        onPressed: () async {
                          await Api.write('POST', '/admin/notifications/${n['id']}/ack', {});
                          setState(() { f = load(); });
                        },
                        child: Text(tr(context, n['kind'] == 'camp_loan' ? 'Mark seen' : 'Mark stocked')),
                      ),
              ),
            ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 5,
    child: Scaffold(
      appBar: AppBar(
        title: Text('${widget.district} ${tr(context, 'admin')}'),
        actions: [
          const LanguageButton(),
          PopupMenuButton<Widget>(
            tooltip: tr(context, 'Manage'),
            icon: Badge(isLabelVisible: waiting > 0, label: Text('$waiting'), child: const Icon(Icons.manage_accounts)),
            onSelected: _open,
            itemBuilder: (_) => [
              PopupMenuItem(value: DriversScreen(widget.district), child: Text('${tr(context, 'Drivers')}${waiting > 0 ? ' ($waiting ${tr(context, 'waiting')})' : ''}')),
              PopupMenuItem(value: VolunteerAccountsScreen(district: widget.district), child: Text(tr(context, 'Volunteers'))),
              PopupMenuItem(value: PlacesScreen(widget.district), child: Text(tr(context, 'Camps and depots'))),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () {
              _countWaiting();
              setState(() { f = load(); });
            },
          ),
          IconButton(icon: const Icon(Icons.logout), onPressed: () => FirebaseAuth.instance.signOut()),
        ],
        bottom: TabBar(isScrollable: true, tabs: [Tab(text: tr(context, 'Weather')), ...districtTabs(context)]),
      ),
      body: TabBarView(children: [_weatherAndMessages(context), ...districtPanels(widget.district)]),
    ),
  );
}

const keralaDistricts = [
  'Thiruvananthapuram',
  'Kollam',
  'Pathanamthitta',
  'Alappuzha',
  'Kottayam',
  'Idukki',
  'Ernakulam',
  'Thrissur',
  'Palakkad',
  'Malappuram',
  'Kozhikode',
  'Wayanad',
  'Kannur',
  'Kasaragod',
];

class SuperAdminScreen extends StatefulWidget {
  const SuperAdminScreen({super.key});
  @override
  State<SuperAdminScreen> createState() => _SuperAdminState();
}

class _SuperAdminState extends State<SuperAdminScreen> {
  late Future<List> admins = _loadAdmins();
  Future<List> _loadAdmins() async =>
      await Api.get('/super-admin/district-admins') as List;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Central administration'),
      actions: [
        IconButton(
          icon: const Icon(Icons.logout),
          onPressed: () => FirebaseAuth.instance.signOut(),
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const DistrictOverview(),
        const SizedBox(height: 24),
        const Text(
          'Create district admin accounts',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        const Text(
          'Each admin can manage volunteer accounts only for the district assigned here.',
        ),
        const SizedBox(height: 16),
        _CreateAccountForm(
          superAdmin: true,
          onCreated: () => setState(() { admins = _loadAdmins(); }),
        ),
        const SizedBox(height: 24),
        const Text(
          'Existing district admins',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        FutureBuilder<List>(
          future: admins,
          builder: (_, s) {
            if (s.hasError) return Text('${s.error}');
            if (!s.hasData)
              return const Center(child: CircularProgressIndicator());
            if (s.data!.isEmpty)
              return const Text('No district admins created yet.');
            return Column(
              children: [
                for (final a in s.data!)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.admin_panel_settings),
                      title: Text(a['username'] ?? ''),
                      subtitle: Text(
                        '${a['district']} · ${a['active'] == true ? 'Active' : 'Disabled'}',
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    ),
  );
}

/// District admin account management is district-scoped by the API token.
class VolunteerAccountsScreen extends StatefulWidget {
  final String district;
  const VolunteerAccountsScreen({required this.district, super.key});
  @override
  State<VolunteerAccountsScreen> createState() => _VolunteerAccountsState();
}

class _VolunteerAccountsState extends State<VolunteerAccountsScreen> {
  late Future<List> rows = _load();
  Future<List> _load() async => await Api.get('/admin/volunteers') as List;
  void _refresh() => setState(() { rows = _load(); });
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text('${widget.district} volunteers'),
      actions: [
        IconButton(icon: const Icon(Icons.refresh), onPressed: _refresh),
      ],
    ),
    body: FutureBuilder<List>(
      future: rows,
      builder: (_, s) {
        if (s.hasError) return Center(child: Text('${s.error}'));
        if (!s.hasData) return const Center(child: CircularProgressIndicator());
        if (s.data!.isEmpty)
          return const Center(
            child: Text(
              'No volunteers in this district yet. Tap + to add one.',
            ),
          );
        return ListView(
          children: [
            for (final v in s.data!)
              Card(
                child: SwitchListTile(
                  secondary: const Icon(Icons.volunteer_activism),
                  title: Text(v['username'] ?? ''),
                  subtitle: Text(v['active'] == true ? 'Active' : 'Disabled'),
                  value: v['active'] == true,
                  onChanged: (active) async {
                    try {
                      await Api.patch('/admin/volunteers/${v['uid']}', {
                        'active': active,
                      });
                    } catch (e) {
                      if (context.mounted) say(context, '$e');
                    }
                    _refresh();
                  },
                ),
              ),
          ],
        );
      },
    ),
    floatingActionButton: FloatingActionButton(
      onPressed: () async {
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => _CreateAccountPage(
              superAdmin: false,
              district: widget.district,
            ),
          ),
        );
        _refresh();
      },
      child: const Icon(Icons.add),
    ),
  );
}

class _CreateAccountPage extends StatelessWidget {
  final bool superAdmin;
  final String? district;
  const _CreateAccountPage({required this.superAdmin, this.district});
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(superAdmin ? 'Create district admin' : 'Create volunteer'),
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _CreateAccountForm(superAdmin: superAdmin, district: district),
      ],
    ),
  );
}

class _CreateAccountForm extends StatefulWidget {
  final bool superAdmin;
  final String? district;
  final VoidCallback? onCreated;
  const _CreateAccountForm({
    required this.superAdmin,
    this.district,
    this.onCreated,
  });
  @override
  State<_CreateAccountForm> createState() => _CreateAccountFormState();
}

class _CreateAccountFormState extends State<_CreateAccountForm> {
  final username = TextEditingController(), password = TextEditingController();
  String? selectedDistrict, campId, message;
  bool busy = false;
  static const districts = keralaDistricts;
  @override
  void dispose() {
    username.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> create() async {
    setState(() {
      busy = true;
      message = null;
    });
    try {
      final path = widget.superAdmin
          ? '/super-admin/district-admins'
          : '/admin/volunteers';
      await Api.post(path, {
        'username': username.text.trim(),
        'password': password.text,
        if (widget.superAdmin)
          'district': selectedDistrict
        else
          'camp_id': campId,
      });
      if (!mounted) return;
      setState(() {
        message = widget.superAdmin
            ? 'District admin account created. Share the username and password securely.'
            : 'Volunteer account created. Share the username and password securely.';
      });
      widget.onCreated?.call();
    } catch (e) {
      if (mounted) setState(() => message = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        controller: username,
        autocorrect: false,
        decoration: const InputDecoration(
          labelText: 'Username',
          helperText: '3–30 letters, numbers, dot, underscore or hyphen',
        ),
      ),
      TextField(
        controller: password,
        obscureText: true,
        decoration: const InputDecoration(
          labelText: 'Password',
          helperText: 'At least 8 characters',
        ),
      ),
      if (widget.superAdmin)
        DropdownButtonFormField<String>(
          value: selectedDistrict,
          decoration: const InputDecoration(labelText: 'District'),
          items: [
            for (final d in districts)
              DropdownMenuItem(value: d, child: Text(d)),
          ],
          onChanged: (v) => setState(() => selectedDistrict = v),
        ),
      if (!widget.superAdmin)
        FutureBuilder<List>(
          future: Api.get('/admin/camps').then((x) => x as List),
          builder: (_, s) {
            if (s.hasError)
              return Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text('Could not load camps: ${s.error}'),
              );
            if (!s.hasData)
              return const Padding(
                padding: EdgeInsets.all(12),
                child: LinearProgressIndicator(),
              );
            return DropdownButtonFormField<String>(
              value: campId,
              decoration: const InputDecoration(labelText: 'Assign to camp'),
              items: [
                for (final c in s.data!)
                  DropdownMenuItem(
                    value: c['id'] as String,
                    child: Text(c['name'] as String),
                  ),
              ],
              onChanged: (v) => setState(() => campId = v),
            );
          },
        ),
      if (message != null)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Text(message!),
        ),
      const SizedBox(height: 12),
      FilledButton(
        onPressed:
            busy ||
                (widget.superAdmin ? selectedDistrict == null : campId == null)
            ? null
            : create,
        child: Text(busy ? 'Creating…' : 'Create account'),
      ),
    ],
  );
}
