import 'package:flutter/material.dart';

import 'api.dart';
import 'borrow.dart';
import 'screens.dart';
import 'stock.dart';
import 'strings.dart';
import 'tracking.dart';

String _inr(num n) => '₹${n.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d)(?=(\d\d)+\d$)'), (m) => '${m[1]},')}';

String _label(String k) => supplies.firstWhere((s) => s.$1 == k, orElse: () => (k, k, 0, (int p) => 0)).$2;

/// Loads one API path, shows it with pull-to-refresh. The builder must return a scrollable.
class _Loader extends StatefulWidget {
  final String path;
  final Widget Function(BuildContext, dynamic) build;
  const _Loader(this.path, this.build);
  @override
  State<_Loader> createState() => _LoaderState();
}

class _LoaderState extends State<_Loader> {
  late Future f = Api.get(widget.path);
  @override
  Widget build(BuildContext context) => RefreshIndicator(
        onRefresh: () async {
          setState(() { f = Api.get(widget.path); });
          await f.catchError((_) {});
        },
        child: FutureBuilder(
          future: f,
          builder: (_, s) {
            if (s.hasError) return ListView(padding: const EdgeInsets.all(24), children: [Text('${s.error}')]);
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            return widget.build(context, s.data);
          },
        ),
      );
}

List<Widget> districtTabs(BuildContext context) => [for (final t in ['Priority list', 'Inventory', 'Pre-stock', 'Donations']) Tab(text: tr(context, t))];

/// The four data panels for one district, in the same order as [districtTabs].
/// A district admin gets their own district. The super-admin passes [central] to open any district.
List<Widget> districtPanels(String district, {bool central = false}) {
  String p(String path) => central ? '$path?district=${Uri.encodeQueryComponent(district)}' : path;
  return [
    _Loader(p('/admin/camp-details'), (context, data) => _camps(context, data, p('/admin/loans'))),
    InventoryView(p('/admin/inventory'), canAdd: !central),
    _Loader(p('/admin/prestock'), _prestock),
    _Loader(p('/admin/donations'), _donations),
  ];
}

/// Dashboard opened by the central super-admin for one district.
class DistrictDashboard extends StatelessWidget {
  final String district;
  final bool central;
  const DistrictDashboard(this.district, {this.central = false, super.key});

  @override
  Widget build(BuildContext context) => DefaultTabController(
        length: 4,
        child: Scaffold(
          appBar: AppBar(title: Text(district), bottom: TabBar(isScrollable: true, tabs: districtTabs(context))),
          body: TabBarView(children: districtPanels(district, central: central)),
        ),
      );
}

Widget _prestock(BuildContext context, dynamic data) {
  final p = data as Map, need = p['needed'] as Map, have = p['have'] as Map, short = p['shortfall'] as Map;
  final lc = levelColor(p['level']);
  return ListView(padding: const EdgeInsets.all(12), children: [
    Card(
      color: lc.withOpacity(.15),
      child: ListTile(
        title: Text('${p['level']} · reserve ${p['reserve_percent']}% of one day\'s need (never below ${p['min_reserve_percent']}%)'),
        subtitle: Text('${(p['headline'] ?? '') != '' ? '${p['headline']}\n' : ''}For ${p['population']} people in the district\nSource: ${p['source']}'),
        isThreeLine: true,
      ),
    ),
    AiForecastCard(p['ai']),
    if (p['ai_raised'] == true) Padding(padding: const EdgeInsets.all(8), child: Text(tr(context, 'The reserve is raised because the AI expects heavy rain.'))),
    if (short.values.any((v) => v > 0))
      Card(
        color: Colors.red.withOpacity(.12),
        child: ListTile(
          leading: const Icon(Icons.warning_amber, color: Colors.red),
          title: const Text('Insufficient stock'),
          subtitle: Text('Short of: ${short.entries.where((e) => e.value > 0).map((e) => '${_label(e.key)} ${e.value}').join(' · ')}'),
        ),
      )
    else
      const Card(child: ListTile(leading: Icon(Icons.check_circle, color: Colors.green), title: Text('Depot stock covers the reserve'))),
    for (final k in need.keys)
      ListTile(
        dense: true,
        title: Text(_label(k)),
        subtitle: Text('Reserve ${need[k]} · in depots ${have[k]}'),
        trailing: short[k] > 0 ? Text('Short by ${short[k]}', style: const TextStyle(color: Colors.red, fontWeight: FontWeight.bold)) : const Icon(Icons.check_circle, color: Colors.green),
      ),
    const Divider(),
    ExpansionTile(
      title: const Text('If the alert gets worse'),
      children: [
        for (final e in (p['if_alert'] as Map).entries)
          ListTile(dense: true, title: Text('${e.key} alert'), subtitle: Text((e.value as Map).entries.map((x) => '${_label(x.key)}: ${x.value}').join(' · '))),
      ],
    ),
    ExpansionTile(
      title: const Text('Stock in each depot'),
      children: [
        for (final d in p['depots'] as List)
          ListTile(dense: true, title: Text(d['name']), subtitle: Text((d['stock'] as Map).entries.map((x) => '${_label(x.key)}: ${x.value}').join(' · '))),
      ],
    ),
  ]);
}

Widget _camps(BuildContext context, dynamic data, String loans) {
  final list = data as List;
  if (list.isEmpty) return ListView(padding: const EdgeInsets.all(24), children: const [Text('No camps in this district yet.')]);
  return ListView(padding: const EdgeInsets.all(12), children: [
    LoanList(loans, admin: true),
    Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(tr(context, 'Camps that need help first are at the top. Tap a camp to see why.'))),
    for (final (i, c) in list.indexed)
      Card(
        child: ExpansionTile(
          initiallyExpanded: i == 0,
          leading: CircleAvatar(backgroundColor: statusColor(c['status']), foregroundColor: Colors.white, child: Text('${i + 1}')),
          title: Text(c['name']),
          subtitle: Text('${tr(context, 'Urgency')} ${c['score']} / 100'),
          trailing: Text(tr(context, c['status']), style: TextStyle(color: statusColor(c['status']), fontWeight: FontWeight.bold)),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            UrgencyReasons(c),
            const SizedBox(height: 8),
            if ((c['short'] as Map).isNotEmpty) Text('${tr(context, 'Needs')}: ${itemsText(context, c['short'])}', style: const TextStyle(fontWeight: FontWeight.w600)),
            Text('Camp stock: ${_stockText(c['stock'])}'),
            Text('Money donated to this camp: ${_inr(c['money_received'])}'),
            Text('Volunteers: ${(c['volunteers'] as List).isEmpty ? 'none assigned' : (c['volunteers'] as List).join(', ')}'),
            if (c['active_delivery'] != null) ...[
              Text('Delivery: ${'${c['active_delivery']['status']}'.replaceAll('_', ' ')}${(c['active_delivery']['driver'] ?? '') != '' ? ' with ${c['active_delivery']['driver']}' : ''}'),
              OutlinedButton.icon(
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TrackingScreen(c['active_delivery']['id']))),
                icon: const Icon(Icons.map),
                label: Text(tr(context, 'Track delivery')),
              ),
            ],
          ],
        ),
      ),
  ]);
}

String _stockText(dynamic stock) {
  final m = (stock as Map?) ?? {};
  final parts = m.entries.where((e) => (e.value as num) > 0).map((e) => '${_label(e.key)} ${e.value}');
  return parts.isEmpty ? 'nothing recorded' : parts.join(' · ');
}

Widget _donations(BuildContext context, dynamic data) {
  final d = data as Map, m = d['money'] as Map, it = d['items'] as Map;
  final byItem = it['by_item'] as Map, offers = it['offers'] as List;
  return ListView(padding: const EdgeInsets.all(12), children: [
    Card(
      child: ListTile(
        leading: const Icon(Icons.currency_rupee),
        title: Text('${_inr(m['total'])} received from ${m['count']} donations'),
        subtitle: Text('District relief fund: ${_inr(m['district_fund'])}'),
      ),
    ),
    const Padding(padding: EdgeInsets.only(top: 8), child: Text('Money by camp', style: TextStyle(fontWeight: FontWeight.bold))),
    if ((m['by_camp'] as List).isEmpty) const Text('No camp-specific donations yet.'),
    for (final c in m['by_camp'] as List) ListTile(dense: true, title: Text(c['camp_name']), trailing: Text(_inr(c['amount']))),
    const Padding(padding: EdgeInsets.only(top: 8), child: Text('Recent payments', style: TextStyle(fontWeight: FontWeight.bold))),
    if ((m['recent'] as List).isEmpty) const Text('No payments yet.'),
    for (final r in m['recent'] as List)
      ListTile(dense: true, title: Text('${_inr(r['amount'])} · ${r['donor']}'), subtitle: Text('${r['to']}\n${r['paid_at']} · ${r['receipt_id']}'), isThreeLine: true),
    const Divider(),
    const Text('Item donations (quantities)', style: TextStyle(fontWeight: FontWeight.bold)),
    if (byItem.isEmpty) const Text('No item offers yet.'),
    for (final e in byItem.entries)
      ListTile(dense: true, title: Text(_label(e.key)), subtitle: Text('Offered ${e.value['offered']} · claimed ${e.value['claimed']} · received ${e.value['received']}')),
    const Padding(padding: EdgeInsets.only(top: 8), child: Text('Latest item offers', style: TextStyle(fontWeight: FontWeight.bold))),
    for (final o in offers)
      ListTile(
        dense: true,
        title: Text('${o['quantity']} × ${_label(o['item'])} from ${o['donor']}'),
        subtitle: Text((o['camp'] ?? '') == '' ? 'Waiting for a camp to claim it' : 'Camp: ${o['camp']}'),
        trailing: Text('${o['status']}'),
      ),
  ]);
}

/// Central administrator: one line per district, tap to open its dashboard.
class DistrictOverview extends StatelessWidget {
  const DistrictOverview({super.key});
  @override
  Widget build(BuildContext context) => FutureBuilder<dynamic>(
        future: Api.get('/super-admin/overview'),
        builder: (_, s) {
          if (s.hasError) return Text('${s.error}');
          if (!s.hasData) return const Center(child: CircularProgressIndicator());
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('All 14 districts', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            for (final d in s.data as List)
              Card(
                child: ListTile(
                  leading: Icon(Icons.circle, color: levelColor(d['level'])),
                  title: Text('${d['district']} · ${d['level']}'),
                  subtitle: Text('${d['camps']} camps (${d['critical']} critical, ${d['urgent']} urgent) · ${_inr(d['money_total'])} donated\n'
                      '${d['items_short'] > 0 ? '${d['items_short']} reserve items short' : 'Reserve covered'} · ${d['open_offers']} item offers waiting'),
                  isThreeLine: true,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DistrictDashboard(d['district'], central: true))),
                ),
              ),
          ]);
        },
      );
}