import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import 'api.dart';
import 'borrow.dart';
import 'donor.dart';
import 'delivery_proof.dart';
import 'driver_signup.dart';
import 'stock.dart';
import 'strings.dart';
import 'tracking.dart';

Color statusColor(String s) => s == 'Critical'
    ? Colors.red
    : s == 'Urgent'
    ? Colors.orange
    : Colors.green;
Color levelColor(String l) =>
    {
      'Red': Colors.red,
      'Orange': Colors.orange,
      'Yellow': Colors.amber,
      'Green': Colors.green,
    }[l] ??
    Colors.grey;
void say(BuildContext c, String m) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m)));

// name, label, step, suggested quantity from the camp's population
final supplies = <(String, String, int, int Function(int))>[
  ('food', 'Food kits', 5, (p) => (p / 4).ceil()),
  ('water', 'Drinking water (litres)', 50, (p) => p * 3),
  ('medicine', 'Medicines (packs)', 5, (p) => (p / 20).ceil()),
  ('clothing', 'Clothing (sets)', 5, (p) => (p / 5).ceil()),
  ('blankets', 'Blankets', 5, (p) => (p / 2).ceil()),
  ('baby_food', 'Baby food (packs)', 5, (p) => (p / 40).ceil()),
  ('sanitary', 'Sanitary items (packs)', 5, (p) => (p / 10).ceil()),
];

class PendingBanner extends StatelessWidget {
  const PendingBanner({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: Api.pending,
    builder: (_, n, __) => ValueListenableBuilder<int>(
      valueListenable: Api.failed,
      builder: (_, failed, __) => n == 0 && failed == 0
          ? const SizedBox.shrink()
          : Container(
              width: double.infinity,
              color: Colors.orange.shade800,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      [
                        if (n > 0) 'Offline: $n update(s) waiting to sync.',
                        if (failed > 0)
                          '$failed update(s) were rejected and need attention.',
                      ].join(' '),
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                  if (failed > 0)
                    TextButton(
                      onPressed: Api.retryFailed,
                      child: const Text(
                        'Retry',
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                ],
              ),
            ),
    ),
  );
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginState();
}

class _LoginState extends State<LoginScreen> {
  final username = TextEditingController(),
      email = TextEditingController(),
      pass = TextEditingController();
  bool driverEmailLogin = false;
  String? err;
  Future<void> go() async {
    try {
      if (driverEmailLogin) {
        await FirebaseAuth.instance.signInWithEmailAndPassword(
          email: email.text.trim(),
          password: pass.text,
        );
      } else {
        await Api.signInWithUsername(username.text, pass.text);
      }
    } catch (e) {
      if (mounted) setState(() => err = '$e');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(24),
          children: [
            Text(
              'BeaconFlow',
              style: Theme.of(context).textTheme.headlineLarge,
            ),
            Text(tr(context, 'Relief camp volunteer sign in')),
            Align(alignment: Alignment.centerRight, child: LanguageButton()),
            const SizedBox(height: 16),
            if (driverEmailLogin)
              TextField(
                controller: email,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Driver email'),
              )
            else
              TextField(
                controller: username,
                textInputAction: TextInputAction.next,
                autocorrect: false,
                decoration: const InputDecoration(labelText: 'Username'),
              ),
            TextField(
              controller: pass,
              obscureText: true,
              onSubmitted: (_) => go(),
              decoration: const InputDecoration(labelText: 'Password'),
            ),
            if (err != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(err!, style: const TextStyle(color: Colors.red)),
              ),
            const SizedBox(height: 16),
            FilledButton(onPressed: go, child: Text(tr(context, 'Sign in'))),
            TextButton(
              onPressed: () => setState(() {
                driverEmailLogin = !driverEmailLogin;
                err = null;
              }),
              child: Text(
                driverEmailLogin
                    ? 'Volunteer or admin? Use username'
                    : 'Driver? Sign in with email',
              ),
            ),
            if (driverEmailLogin)
              TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const DriverSignupScreen()),
                ),
                child: Text(tr(context, 'New driver? Create an account')),
              ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => FirebaseAuth.instance.signInAnonymously(),
              child: Text(tr(context, 'Continue as donor (no account needed)')),
            ),
          ],
        ),
      ),
    ),
  );
}

class DistrictScreen extends StatefulWidget {
  final bool donor;
  final String? district;
  const DistrictScreen({super.key, this.donor = false, this.district});
  @override
  State<DistrictScreen> createState() => _DistrictState();
}

class _DistrictState extends State<DistrictScreen> {
  late Future f = Api.get('/alerts');
  bool get donor => widget.donor;
  String? get district => widget.district;


  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        donor ? tr(context, 'BeaconFlow: help Kerala') : 'BeaconFlow',
      ),
      actions: [
        const LanguageButton(),
        IconButton(
          icon: const Icon(Icons.logout),
          onPressed: () => FirebaseAuth.instance.signOut(),
        ),
      ],
    ),
    body: Column(
      children: [
        const PendingBanner(),
        Expanded(
          child: FutureBuilder(
            future: f,
            builder: (_, s) {
              if (s.connectionState != ConnectionState.done)
                return const Center(child: CircularProgressIndicator());
              if (s.hasError)
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        s.error is ApiError
                            ? '${s.error}'
                            : tr(
                                context,
                                'Could not connect. Please try again.',
                              ),
                      ),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: () => setState(() {
                          f = Api.get('/alerts');
                        }),
                        child: Text(tr(context, 'Try again')),
                      ),
                    ],
                  ),
                );
              if (!s.hasData)
                return const Center(child: CircularProgressIndicator());
              final l = s.data as List;
              const order = ['Red', 'Orange', 'Yellow'];
              final hot = l.where((a) => a['level'] != 'Green').toList()
                ..sort(
                  (a, b) => order
                      .indexOf(a['level'])
                      .compareTo(order.indexOf(b['level'])),
                );
              final top = hot.isEmpty ? 'Green' : hot.first['level'] as String;
              return ListView(
                padding: const EdgeInsets.all(12),
                children: [
                  Card(
                    color: levelColor(top).withOpacity(.15),
                    child: ListTile(
                      leading: Icon(
                        hot.isEmpty ? Icons.check_circle : Icons.warning_amber,
                        color: levelColor(top),
                      ),
                      title: Text(
                        hot.isEmpty
                            ? tr(context, 'No weather alerts right now')
                            : '${hot.length} ${tr(context, 'districts under weather alert')}',
                      ),
                      subtitle: Text(
                        hot.isEmpty
                            ? tr(context, 'All 14 districts are Green')
                            : hot
                                  .map(
                                    (a) =>
                                        '${a['district']}: ${tr(context, a['level'])}',
                                  )
                                  .join(' · '),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      donor
                          ? tr(context, 'Choose a district to help')
                          : tr(context, 'Select your district'),
                    ),
                  ),
                  GridView.count(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    crossAxisCount: 2,
                    childAspectRatio: 2.2,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    children: [
                      for (final a in l.where(
                        (row) =>
                            donor ||
                            district == null ||
                            row['district'] == district,
                      ))
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(
                              color: levelColor(a['level']),
                              width: 2,
                            ),
                          ),
                          onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => donor
                                  ? DonorDistrictScreen(a['district'])
                                  : CampListScreen(a['district']),
                            ),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(a['district']),
                              Text(
                                '${tr(context, a['level'])} ${tr(context, a['official'] ? 'alert' : 'forecast')}${a['source_stale'] == true ? ' · ${tr(context, 'stale')}' : ''}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: levelColor(a['level']),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text(
                      tr(
                        context,
                        'Alerts come from the national alert feed (NDMA SACHET: IMD and Kerala SDMA). Where no official warning is in force, a rainfall forecast estimate is shown.',
                      ),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    ),
  );
}

class CampListScreen extends StatelessWidget {
  final String district;
  const CampListScreen(this.district, {super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text('$district: ${tr(context, 'select your camp')}'),
      actions: const [LanguageButton()],
    ),
    body: FutureBuilder(
      future: Api.get('/districts/$district/camps'),
      builder: (_, s) {
        if (s.hasError) return Center(child: Text('${s.error}'));
        if (!s.hasData) return const Center(child: CircularProgressIndicator());
        return ListView(
          children: [
            for (final c in s.data as List)
              ListTile(
                title: Text(c['name']),
                subtitle: Text('${c['population']} ${tr(context, 'people')}'),
                trailing: Text(
                  tr(context, c['status']),
                  style: TextStyle(
                    color: statusColor(c['status']),
                    fontWeight: FontWeight.bold,
                  ),
                ),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => CampScreen(district, c)),
                ),
              ),
          ],
        );
      },
    ),
  );
}

class CampScreen extends StatefulWidget {
  final String district;
  final Map camp;
  const CampScreen(this.district, this.camp, {super.key});
  @override
  State<CampScreen> createState() => _CampState();
}

class _CampState extends State<CampScreen> {
  late Map c = widget.camp;
  int refresh = 0;

  Future<void> reload() async {
    final l = await Api.get('/districts/${widget.district}/camps') as List;
    setState(() {
      c = l.firstWhere((x) => x['id'] == c['id'], orElse: () => c);
      refresh++;
    });
  }

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 4,
    child: Scaffold(
      appBar: AppBar(
        title: Text(c['name']),
        actions: const [LanguageButton()],
        bottom: TabBar(
          isScrollable: true,
          tabs: [
            Tab(text: tr(context, 'My camp')),
            Tab(text: tr(context, 'Request supplies')),
            Tab(text: tr(context, 'Deliveries')),
            Tab(text: tr(context, 'Donations')),
          ],
        ),
      ),
      body: Column(
        children: [
          const PendingBanner(),
          Expanded(
            child: TabBarView(
              children: [
                _Status(widget.district, c, reload),
                _Request(c, reload),
                _Deliveries(c['id'], reload, key: ValueKey(refresh)),
                _Donations(widget.district, c, reload, key: ValueKey(refresh)),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _Status extends StatelessWidget {
  final String district;
  final Map c;
  final Future<void> Function() reload;
  const _Status(this.district, this.c, this.reload);

  Future<void> countStock(BuildContext context) async {
    final stock = await askQuantities(
      context,
      title: tr(context, 'Update camp stock'),
      help: tr(context, 'Count what is in the camp store now.'),
      current: (c['stock'] as Map?) ?? const {},
      changedOnly: true,
    );
    if (stock == null || stock.isEmpty) return;
    try {
      final sent = await Api.write('PATCH', '/camps/${c['id']}', {
        'stock': stock,
        'client_ts': DateTime.now().millisecondsSinceEpoch / 1000,
      });
      if (context.mounted)
        say(
          context,
          tr(
            context,
            sent
                ? 'Stock updated'
                : 'Saved on this phone. Will sync when online',
          ),
        );
      if (sent) await reload();
    } on ApiError catch (e) {
      if (context.mounted) say(context, e.message);
    }
  }

  Future<void> edit(BuildContext context) async {
    final pop = TextEditingController(text: '${c['population']}');
    final days = TextEditingController(text: '${c['days_left']}');
    final hrs = TextEditingController(text: '${c['hours_since_resupply']}');
    int road = c['road'];
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (_, set) => AlertDialog(
          title: Text(tr(context, 'Update camp details')),
          content: SingleChildScrollView(
            child: Column(
              children: [
                TextField(
                  controller: pop,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: tr(context, 'People in camp'),
                  ),
                ),
                TextField(
                  controller: days,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: tr(context, 'Days of supplies left'),
                  ),
                ),
                TextField(
                  controller: hrs,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: tr(context, 'Hours since last resupply'),
                  ),
                ),
                DropdownButtonFormField<int>(
                  value: road,
                  decoration: InputDecoration(
                    labelText: tr(context, 'Road access'),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 0,
                      child: Text(tr(context, 'Blocked')),
                    ),
                    DropdownMenuItem(
                      value: 1,
                      child: Text(tr(context, 'Difficult')),
                    ),
                    DropdownMenuItem(
                      value: 2,
                      child: Text(tr(context, 'Open')),
                    ),
                  ],
                  onChanged: (v) => set(() => road = v!),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr(context, 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr(context, 'Save')),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    try {
      final sent = await Api.write('PATCH', '/camps/${c['id']}', {
        'population': int.tryParse(pop.text),
        'days_left': double.tryParse(days.text),
        'hours_since_resupply': double.tryParse(hrs.text),
        'road': road,
        'client_ts': DateTime.now().millisecondsSinceEpoch / 1000,
      });
      if (context.mounted)
        say(
          context,
          sent
              ? 'Camp details updated'
              : 'Saved on this phone. Will sync when online',
        );
      if (sent) await reload();
    } on ApiError catch (e) {
      if (context.mounted) say(context, e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final col = statusColor(c['status']);
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        LoanList('/camps/${c['id']}/loans', onAnswered: reload),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Urgency ${c['score']} of 100',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    Text(
                      tr(context, c['status']),
                      style: TextStyle(color: col, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: c['score'] / 100, color: col),
                const SizedBox(height: 8),
                UrgencyReasons(c),
                if ((c['short'] as Map?)?.isNotEmpty == true)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '${tr(context, 'Needs')}: ${itemsText(context, c['short'])}',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                if ((c['stock'] as Map?)?.isNotEmpty == true)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '${tr(context, 'Camp stock')}: ${(c['stock'] as Map).values.every((v) => v == 0) ? tr(context, 'Nothing recorded') : itemsText(context, Map.of(c['stock'] as Map)..removeWhere((_, v) => v == 0))}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: () => edit(context),
                      child: Text(tr(context, 'Update camp details')),
                    ),
                    OutlinedButton(
                      onPressed: () => countStock(context),
                      child: Text(tr(context, 'Update camp stock')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        FutureBuilder(
          future: Api.get('/districts/$district/weather'),
          builder: (_, s) {
            if (s.hasError)
              return const Card(
                child: ListTile(
                  title: Text('Weather unavailable'),
                  subtitle: Text('Check your connection'),
                ),
              );
            if (!s.hasData)
              return const Card(
                child: ListTile(title: Text('Loading weather...')),
              );
            final w = s.data as Map;
            final lc = levelColor(w['level']);
            return Column(children: [Card(
              child: ListTile(
                leading: Icon(Icons.water_drop, color: lc),
                title: Text(
                  '$district: ${tr(context, w['level'])} ${tr(context, w['official'] ? 'alert' : 'forecast')}',
                ),
                subtitle: Text(
                  [
                    if ((w['headline'] ?? '') != '') w['headline'],
                    'Rain: ${w['rain_24h_mm'] ?? '-'} mm in 24 h, ${w['rain_72h_mm'] ?? '-'} mm in 72 h',
                    if ((w['instruction'] ?? '') != '')
                      'Advice: ${w['instruction']}',
                    '${tr(context, 'Source checked')}: ${localTime(context, '${w['source_updated_at']}')}${w['source_stale'] == true ? ' · ${tr(context, 'stale')}' : ''}',
                    'Source: ${w['source']}',
                  ].join('\n'),
                ),
                isThreeLine: true,
              ),
            ), AiForecastCard(w['ai'])]);
          },
        ),
      ],
    );
  }
}

class _Request extends StatefulWidget {
  final Map c;
  final Future<void> Function() reload;
  const _Request(this.c, this.reload);
  @override
  State<_Request> createState() => _RequestState();
}

class _RequestState extends State<_Request> {
  final cart = <String, int>{};
  bool busy = false;

  Future<void> borrow() async {
    final items = {
      for (final e in cart.entries)
        if (e.value > 0) e.key: e.value,
    };
    if (items.isEmpty) return say(context, 'Select at least one supply');
    setState(() => busy = true);
    final asked = await askNearbyCamp(context, widget.c['id'], items);
    if (!mounted) return;
    setState(() {
      busy = false;
      if (asked) cart.clear();
    });
    if (asked) await widget.reload();
  }

  Future<void> send() async {
    final items = {
      for (final e in cart.entries)
        if (e.value > 0) e.key: e.value,
    };
    if (items.isEmpty) return say(context, 'Select at least one supply');
    setState(() => busy = true);
    try {
      List? depots;
      try {
        depots =
            await Api.post('/camps/${widget.c['id']}/depots', {'items': items})
                as List;
      } on ApiError {
        rethrow;
      } catch (_) {} // offline: the best depot is picked when the request is sent
      if (!mounted) return;
      if (depots != null && !await showDepotChoice(context, depots)) return;
      final sent = await Api.write('POST', '/requests', {
        'client_id': Api.newId(),
        'camp_id': widget.c['id'],
        'items': items,
      });
      if (!mounted) return;
      say(
        context,
        sent
            ? 'Request sent to the recommended depot'
            : 'Saved on this phone. It will be sent when you are online',
      );
      setState(cart.clear);
      widget.reload();
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pop = widget.c['population'] as int;
    // One day's need, less what the camp already has.
    final short = widget.c['short'] as Map? ?? const {};
    int suggest((String, String, int, int Function(int)) s) =>
        short.isEmpty ? s.$4(pop) : (short[s.$1] ?? 0) as int;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  tr(
                    context,
                    'Choose what your camp needs. The best depot is picked for you.',
                  ),
                ),
              ),
              TextButton(
                onPressed: () => setState(() {
                  for (final s in supplies) cart[s.$1] = suggest(s);
                }),
                child: Text(tr(context, 'Fill suggested')),
              ),
              TextButton(
                onPressed: () => setState(cart.clear),
                child: Text(tr(context, 'Clear')),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            children: [
              for (final s in supplies)
                ListTile(
                  title: Text(tr(context, s.$2)),
                  subtitle: Text('${tr(context, 'Suggested')} ${suggest(s)}'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.remove_circle_outline),
                        onPressed: () => setState(
                          () => cart[s.$1] = ((cart[s.$1] ?? 0) - s.$3).clamp(
                            0,
                            99999,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 48,
                        child: Text(
                          '${cart[s.$1] ?? 0}',
                          textAlign: TextAlign.center,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.add_circle_outline),
                        onPressed: () => setState(
                          () => cart[s.$1] = (cart[s.$1] ?? 0) + s.$3,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: busy ? null : send,
              child: Text(tr(context, 'Compare depots and send')),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: busy ? null : borrow,
              icon: const Icon(Icons.handshake),
              label: Text(tr(context, 'Borrow from a nearby camp')),
            ),
          ),
        ),
      ],
    );
  }
}

class _Deliveries extends StatelessWidget {
  final String campId;
  final Future<void> Function() reload;
  const _Deliveries(this.campId, this.reload, {super.key});

  Future<void> showProof(BuildContext context, String id) async {
    try {
      final p = await Api.get('/shipments/$id/proof') as Map;
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: Text(
            '${tr(context, 'Delivery received by')} ${p['receiver_name']}',
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (p['photo_base64'] != null)
                  Image.memory(
                    base64Decode(p['photo_base64']),
                    fit: BoxFit.contain,
                  ),
                if (p['signature'] != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(tr(context, 'Signature')),
                  ),
                  SignaturePreview(data: p['signature']),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr(context, 'Close')),
            ),
          ],
        ),
      );
    } on ApiError catch (e) {
      if (context.mounted) say(context, e.message);
    } catch (_) {
      if (context.mounted) say(context, 'Could not load delivery proof');
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: Api.get('/camps/$campId/shipments'),
    builder: (_, s) {
      if (s.hasError) return Center(child: Text('${s.error}'));
      if (!s.hasData) return const Center(child: CircularProgressIndicator());
      final l = s.data as List;
      return RefreshIndicator(
        onRefresh: reload,
        child: ListView(
          children: [
            if (l.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text('No deliveries yet. Pull down to refresh.'),
              ),
            for (final d in l)
              Card(
                child: ListTile(
                  title: Text(
                    (d['items'] as Map).entries
                        .map((e) => '${e.value} ${e.key}')
                        .join(', '),
                  ),
                  subtitle: Text(
                    'From ${d['depot_name']}\nDriver: ${(d['driver_name'] ?? '') == '' ? 'finding a driver...' : d['driver_name']}\n${tr(context, d['status'] == 'delivered' ? 'Tap to see the delivery' : 'Tap to track on the map')}',
                  ),
                  onTap: () async {
                    await Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => TrackingScreen(d['id']),
                      ),
                    );
                    await reload();
                  },
                  isThreeLine: true,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (d['has_delivery_proof'] == true)
                        IconButton(
                          tooltip: 'View delivery proof',
                          icon: const Icon(Icons.verified),
                          onPressed: () => showProof(context, d['id']),
                        ),
                      Text(tr(context, '${d['status']}'.replaceAll('_', ' '))),
                    ],
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );
}

/// Volunteer view: item offers from the public to claim, and money raised for this camp.
class _Donations extends StatefulWidget {
  final String district;
  final Map c;
  final Future<void> Function() reload;
  const _Donations(this.district, this.c, this.reload, {super.key});
  @override
  State<_Donations> createState() => _DonationsState();
}

class _DonationsState extends State<_Donations> {
  late Future<List> f = load();
  Future<List> load() async => [
    await Api.get('/districts/${widget.district}/donations'),
    await Api.get('/districts/${widget.district}/funds'),
  ];

  Future<void> claim(String id) async {
    try {
      await Api.write(
        'POST',
        '/donations/$id/claim?camp_id=${widget.c['id']}',
        {},
      );
      if (mounted)
        say(
          context,
          'Claimed for your camp. Please call the donor to arrange pickup',
        );
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    }
    setState(() { f = load(); });
  }

  Future<void> received(String id) async {
    try {
      await Api.write(
        'POST',
        '/donations/$id/received?camp_id=${widget.c['id']}',
        {},
      );
      if (mounted) say(context, 'Received. Your camp stock is updated');
      await widget.reload(); // the camp has more stock now
      return;
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } catch (_) {}
    if (mounted) setState(() { f = load(); });
  }

  String _matchText(BuildContext context, Map d) {
    final m = d['matches'] as List? ?? const [];
    if (m.isEmpty) return tr(context, 'No camp is short of this right now');
    final i = m.indexWhere((x) => x['camp_id'] == widget.c['id']);
    if (i < 0)
      return '${tr(context, 'Suits another camp')}: ${m.first['camp']}';
    return [
      '${tr(context, i == 0 ? 'Best match for your camp' : 'Suits your camp')}: ${tr(context, 'covers')} ${m[i]['covers_percent']}% ${tr(context, 'of the')} ${m[i]['short']} ${tr(context, 'you are short of')}',
      if (i > 0)
        '${m.first['camp']} ${tr(context, 'needs it more urgently')}',
    ].join('\n');
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List>(
    future: f,
    builder: (_, s) {
      if (s.hasError) return Center(child: Text('${s.error}'));
      if (!s.hasData) return const Center(child: CircularProgressIndicator());
      final fd = s.data![1] as Map;
      // Offers that suit this camp come first.
      int fit(Map d) {
        final m = (d['matches'] as List? ?? const []).indexWhere(
          (m) => m['camp_id'] == widget.c['id'],
        );
        return d['claimed_by'] == widget.c['id'] && d['status'] == 'claimed'
            ? 0
            : m >= 0
            ? 1 + m
            : d['status'] == 'offered'
            ? 8
            : 9;
      }

      final l = [...s.data![0] as List]
        ..sort((a, b) => fit(a).compareTo(fit(b)));
      final mine = (fd['by_camp'] as Map)[widget.c['id']] ?? 0;
      return ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Card(
            child: ListTile(
              leading: const Icon(Icons.currency_rupee),
              title: Text('₹$mine donated for your camp'),
              subtitle: Text(
                'District fund: ₹${fd['district_fund']} · all donations in ${widget.district}: ₹${fd['total']}',
              ),
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('Item offers from the public'),
          ),
          if (l.isEmpty) const Text('No item offers in this district yet.'),
          for (final d in l)
            Card(
              child: ListTile(
                title: Text(
                  '${d['quantity']} × ${supplyName(context, d['item'])}',
                ),
                subtitle: Text(
                  [
                    'From ${d['donor']}${(d['contact'] ?? '') != '' ? ' · ${d['contact']}' : ''}',
                    if (d['status'] == 'offered') _matchText(context, d),
                  ].join('\n'),
                ),
                trailing: d['status'] == 'received'
                    ? Text(tr(context, 'Received'))
                    : d['claimed_by'] == ''
                    ? OutlinedButton(
                        onPressed: () => claim(d['id']),
                        child: Text(tr(context, 'Claim')),
                      )
                    : d['claimed_by'] == widget.c['id']
                    ? d['status'] == 'claimed'
                          ? TextButton(
                              onPressed: () => received(d['id']),
                              child: Text(tr(context, 'Mark received')),
                            )
                          : Text(tr(context, 'Claimed'))
                    : Text(tr(context, 'Claimed by another camp')),
              ),
            ),
        ],
      );
    },
  );
}
