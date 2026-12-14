import 'package:flutter/material.dart';

import 'api.dart';
import 'strings.dart';

/// Deliveries the signed-in driver has completed.
class DriverHistoryScreen extends StatefulWidget {
  const DriverHistoryScreen({super.key});
  @override
  State<DriverHistoryScreen> createState() => _DriverHistoryState();
}

class _DriverHistoryState extends State<DriverHistoryScreen> {
  late final Future<Map> f = Api.get('/driver/history').then((v) => v as Map);

  String _when(BuildContext context, dynamic iso) {
    if (iso == null) return '';
    final t = DateTime.parse(iso).toLocal();
    return '${MaterialLocalizations.of(context).formatMediumDate(t)}, ${TimeOfDay.fromDateTime(t).format(context)}';
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, 'Delivery history'))),
        body: FutureBuilder<Map>(
          future: f,
          builder: (_, s) {
            if (s.hasError) return Center(child: Text('${s.error}'));
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            final d = s.data!, rows = d['deliveries'] as List;
            if (rows.isEmpty) return Center(child: Text(tr(context, 'No completed deliveries yet.')));
            return ListView(padding: const EdgeInsets.all(12), children: [
              Text('${d['total']} ${tr(context, 'completed')} · ${d['total_kg']} kg', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              for (final r in rows)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.check_circle, color: Colors.green),
                    title: Text('${r['camp_name']}'),
                    subtitle: Text([
                      _when(context, r['delivered_at']),
                      '${(r['items'] as Map).entries.map((e) => '${e.value} ${tr(context, e.key)}').join(', ')} (${r['load_kg']} kg)',
                      '${r['depot_name']}${r['minutes'] == null ? '' : ' · ${r['minutes']} ${tr(context, 'min')}'}',
                    ].join('\n')),
                  ),
                ),
            ]);
          },
        ),
      );
}
