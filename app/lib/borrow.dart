import 'package:flutter/material.dart';

import 'api.dart';
import 'screens.dart';
import 'stock.dart';
import 'strings.dart';

/// Shows nearby camps that can spare some of [items] and asks the chosen one. True if a request was sent.
Future<bool> askNearbyCamp(BuildContext context, String campId, Map<String, int> items) async {
  try {
    final camps = await Api.post('/camps/$campId/lenders', {'items': items}) as List;
    if (!context.mounted) return false;
    final lender = await showModalBottomSheet<Map>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(12, 0, 12, 16), children: [
          Text(tr(context, 'Borrow from a nearby camp'), textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(tr(context, camps.isEmpty ? 'No nearby camp can spare these items right now.' : 'Each camp keeps 2 days of supplies for its own people. The camp or the district admin must approve.')),
          ),
          for (final c in camps)
            Card(
              child: ListTile(
                leading: const Icon(Icons.holiday_village),
                title: Text(c['name']),
                subtitle: Text('${tr(context, 'Can lend')}: ${itemsText(context, c['can_lend'])}\n${c['km']} km · ${c['minutes']} ${tr(context, 'min')} ${tr(context, c['by_road'] == true ? 'by road' : 'estimated')}'),
                isThreeLine: true,
                trailing: FilledButton(onPressed: () => Navigator.pop(sheet, c as Map), child: Text(tr(context, 'Ask'))),
              ),
            ),
        ]),
      ),
    );
    if (lender == null) return false;
    await Api.post('/camps/$campId/borrow', {'client_id': Api.newId(), 'lender_id': lender['id'], 'items': lender['can_lend']});
    if (context.mounted) say(context, tr(context, 'Request sent. Waiting for an answer.'));
    return true;
  } on ApiError catch (e) {
    if (context.mounted) say(context, e.message);
  } catch (_) {
    if (context.mounted) say(context, tr(context, 'You need an internet connection for this'));
  }
  return false;
}

/// Borrow requests between camps, with buttons for whoever has to answer. Shows nothing when there are none.
class LoanList extends StatefulWidget {
  final String path;
  final bool admin;
  final Future<void> Function()? onAnswered;
  const LoanList(this.path, {this.admin = false, this.onAnswered, super.key});
  @override
  State<LoanList> createState() => _LoanListState();
}

class _LoanListState extends State<LoanList> {
  late Future<List> f = _load();
  bool busy = false;

  Future<List> _load() async => await Api.get(widget.path) as List;

  @override
  void didUpdateWidget(LoanList old) {
    super.didUpdateWidget(old);
    f = _load(); // the page was refreshed
  }

  Future<void> _answer(Map loan, String action) async {
    setState(() => busy = true);
    try {
      await Api.post('/loans/${loan['id']}/$action', {});
      if (mounted && action == 'approve') say(context, tr(context, 'Approved. Drivers can now take it.'));
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } catch (_) {
      if (mounted) say(context, tr(context, 'You need an internet connection for this'));
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      f = _load();
    });
    await widget.onAnswered?.call().catchError((_) {});
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List>(
    future: f,
    builder: (_, s) {
      // Open requests, and the latest answer to this camp's own request.
      final rows = s.data ?? const [];
      final own = rows.where((r) => r['lending'] != true).firstOrNull;
      final show = [
        for (final r in rows)
          if (r['status'] == 'asked' || !widget.admin && identical(r, own) && r['status'] != 'cancelled') r,
      ];
      return Column(children: [
        for (final r in show)
          Card(
            color: r['status'] == 'asked' ? Colors.amber.withOpacity(.15) : null,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  widget.admin
                      ? '${r['borrower']} ${tr(context, 'wants to borrow from')} ${r['lender']}'
                      : r['lending'] == true
                      ? '${r['borrower']} ${tr(context, 'wants to borrow from you')}'
                      : '${tr(context, 'You asked')} ${r['lender']}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text(itemsText(context, r['items'])),
                if (!widget.admin && r['lending'] != true)
                  Text(tr(context, const {'asked': 'Waiting for an answer', 'approved': 'Approved. Follow it in Deliveries.', 'declined': 'Declined'}[r['status']] ?? '')),
                if (r['status'] == 'asked')
                  Wrap(spacing: 8, children: [
                    if (widget.admin || r['lending'] == true) ...[
                      FilledButton(onPressed: busy ? null : () => _answer(r, 'approve'), child: Text(tr(context, 'Approve'))),
                      OutlinedButton(onPressed: busy ? null : () => _answer(r, 'decline'), child: Text(tr(context, 'Decline'))),
                    ] else
                      OutlinedButton(onPressed: busy ? null : () => _answer(r, 'cancel'), child: Text(tr(context, 'Cancel'))),
                  ]),
              ]),
            ),
          ),
      ]);
    },
  );
}
