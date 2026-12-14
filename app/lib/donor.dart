import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:razorpay_flutter/razorpay_flutter.dart';
import 'api.dart';
import 'screens.dart';
import 'stock.dart';
import 'strings.dart';

String _receiptText(Map receipt, BuildContext context) {
  final camp = (receipt['camp_name'] ?? '').toString();
  final target = camp.isEmpty ? '${receipt['district']} ${tr(context, 'district relief fund')}' : '$camp · ${receipt['district']}';
  final paidAt = DateTime.tryParse('${receipt['paid_at'] ?? ''}')?.toLocal().toString() ?? '';
  return [
    'BeaconFlow ${tr(context, 'payment receipt')}',
    '${tr(context, 'Receipt ID')}: ${receipt['receipt_id']}',
    '${tr(context, 'Donor')}: ${(receipt['donor_name'] ?? '').toString().isEmpty ? tr(context, 'Anonymous') : receipt['donor_name']}',
    '${tr(context, 'Amount')}: ₹${receipt['amount']}',
    '${tr(context, 'For')}: $target',
    '${tr(context, 'Payment ID')}: ${receipt['payment_id']}',
    '${tr(context, 'Paid on')}: $paidAt',
    tr(context, 'This is a payment receipt, not a tax certificate.'),
  ].join('\n');
}

Future<void> _showMoneyReceipt(BuildContext context, Map receipt) async {
  await showDialog<void>(context: context, builder: (dialogContext) => AlertDialog(
    title: Text(tr(context, 'Donation receipt')),
    content: SelectableText(_receiptText(receipt, context)),
    actions: [
      TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text(tr(context, 'Close'))),
      FilledButton.icon(
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: _receiptText(receipt, context)));
          if (dialogContext.mounted) Navigator.pop(dialogContext);
          if (context.mounted) say(context, tr(context, 'Receipt copied'));
        },
        icon: const Icon(Icons.copy),
        label: Text(tr(context, 'Copy receipt')),
      ),
    ],
  ));
}

Future<void> _showMoneyReceipts(BuildContext context) async {
  try {
    final rows = await Api.get('/donations/money/receipts') as List;
    if (!context.mounted) return;
    final selected = await showDialog<Map>(context: context, builder: (dialogContext) => AlertDialog(
      title: Text(tr(context, 'My receipts')),
      content: SizedBox(
        width: 420,
        height: 320,
        child: rows.isEmpty
            ? Center(child: Text(tr(context, 'No receipts yet')))
            : ListView(children: [
                for (final row in rows)
                  ListTile(
                    leading: const Icon(Icons.receipt_long),
                    title: Text('₹${row['amount']} · ${row['district']}'),
                    subtitle: Text('${row['receipt_id']} · ${row['paid_at']}'),
                    onTap: () => Navigator.pop(dialogContext, Map<String, dynamic>.from(row)),
                  ),
              ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text(tr(context, 'Close')))],
    ));
    if (selected != null && context.mounted) await _showMoneyReceipt(context, selected);
  } on ApiError catch (e) {
    if (context.mounted) say(context, e.message);
  } catch (_) {
    if (context.mounted) say(context, tr(context, 'Could not load receipts'));
  }
}

/// Public donor view for one district: where help is needed, give items, give money.
class DonorDistrictScreen extends StatelessWidget {
  final String district;
  const DonorDistrictScreen(this.district, {super.key});
  @override
  Widget build(BuildContext context) => DefaultTabController(
        length: 3,
        child: Scaffold(
          appBar: AppBar(
            title: Text('${tr(context, 'Help')} $district'),
            actions: const [LanguageButton()],
            bottom: TabBar(tabs: [Tab(text: tr(context, 'Needs')), Tab(text: tr(context, 'Give items')), Tab(text: tr(context, 'Give money'))]),
          ),
          body: TabBarView(children: [_Needs(district), _GiveItems(district), _GiveMoney(district)]),
        ),
      );
}

class _Needs extends StatelessWidget {
  final String district;
  const _Needs(this.district);
  @override
  Widget build(BuildContext context) => FutureBuilder<List>(
        future: Future.wait([Api.get('/districts/$district/needs'), Api.get('/districts/$district/funds')]),
        builder: (_, s) {
          if (s.hasError) return Center(child: Text('${s.error}'));
          if (!s.hasData) return const Center(child: CircularProgressIndicator());
          final camps = s.data![0] as List, f = s.data![1] as Map;
          return ListView(padding: const EdgeInsets.all(12), children: [
            Card(child: ListTile(
              leading: const Icon(Icons.volunteer_activism),
              title: Text('₹${f['total']} ${tr(context, 'donated in')} $district'),
              subtitle: Text('${f['count']} ${tr(context, 'donations so far')}'),
            )),
            for (final c in camps)
              Card(child: ListTile(
                title: Text(c['name']),
                subtitle: Text((c['needs'] as Map).isEmpty ? tr(context, 'Well supplied for now') : '${tr(context, 'Needs')}: ${itemsText(context, c['needs'])}'),
                trailing: Text(tr(context, c['status']), style: TextStyle(color: statusColor(c['status']), fontWeight: FontWeight.bold)),
              )),
          ]);
        },
      );
}

class _GiveItems extends StatefulWidget {
  final String district;
  const _GiveItems(this.district);
  @override
  State<_GiveItems> createState() => _GiveItemsState();
}

class _GiveItemsState extends State<_GiveItems> {
  final name = TextEditingController(), phone = TextEditingController(), qty = TextEditingController(text: '10');
  String item = 'food';
  bool busy = false;
  late Future<List> matches = _match(), mine = _mine();

  Future<List> _match() async =>
      await Api.get('/districts/${widget.district}/donation-matches?item=$item&quantity=${(int.tryParse(qty.text) ?? 1).clamp(1, 100000)}') as List;
  Future<List> _mine() async => await Api.get('/donations/mine') as List;

  static const _steps = {'offered': 'Waiting for a camp to claim it', 'claimed': 'A camp has claimed it', 'received': 'Received by the camp'};

  Future<void> submit() async {
    final quantity = int.tryParse(qty.text);
    if (quantity == null || quantity < 1 || quantity > 100000) return say(context, 'Enter a quantity between 1 and 100,000');
    setState(() => busy = true);
    try {
      final sent = await Api.write('POST', '/donations', {
        'client_id': Api.newId(), 'district': widget.district, 'donor': name.text.trim().isEmpty ? 'Anonymous' : name.text.trim(),
        'item': item, 'quantity': quantity, 'contact': phone.text.trim(),
      });
      if (mounted) say(context, sent ? 'Thank you. A relief volunteer will contact you' : 'Saved on this phone. It will be sent when you are online');
      if (mounted && sent) setState(() { mine = _mine(); });
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListView(padding: const EdgeInsets.all(16), children: [
        Text(tr(context, 'Offer food, water, medicines, clothes or blankets. A relief volunteer from a camp will call you to arrange pickup.')),
        TextField(controller: name, decoration: InputDecoration(labelText: tr(context, 'Your name'))),
        TextField(controller: phone, keyboardType: TextInputType.phone, decoration: InputDecoration(labelText: tr(context, 'Phone (only relief volunteers see it)'))),
        DropdownButtonFormField<String>(
          value: item,
          decoration: InputDecoration(labelText: tr(context, 'Item')),
          items: [for (final s in supplies) DropdownMenuItem(value: s.$1, child: Text(tr(context, s.$2)))],
          onChanged: (v) => setState(() {
            item = v!;
            matches = _match();
          }),
        ),
        TextField(controller: qty, keyboardType: TextInputType.number, onChanged: (_) => setState(() { matches = _match(); }), decoration: InputDecoration(labelText: tr(context, 'Quantity'))),
        const SizedBox(height: 16),
        FutureBuilder<List>(
          future: matches,
          builder: (_, s) => !s.hasData
              ? const SizedBox()
              : Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(tr(context, s.data!.isEmpty ? 'No camp here is short of this item right now. Another item may help more.' : 'Camps that need this'), style: const TextStyle(fontWeight: FontWeight.bold)),
                      for (final m in s.data!)
                        Text('${m['camp']} (${tr(context, m['status'])}): ${tr(context, 'needs')} ${m['short']}. ${tr(context, 'Your offer covers')} ${m['covers_percent']}%'),
                    ]),
                  ),
                ),
        ),
        const SizedBox(height: 8),
        FilledButton(onPressed: busy ? null : submit, child: Text(tr(context, 'Offer these items'))),
        FutureBuilder<List>(
          future: mine,
          builder: (_, s) => (s.data ?? const []).isEmpty
              ? const SizedBox()
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(padding: const EdgeInsets.only(top: 24), child: Text(tr(context, 'My offers'), style: const TextStyle(fontWeight: FontWeight.bold))),
                  for (final o in s.data!)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(o['status'] == 'received' ? Icons.check_circle : o['status'] == 'claimed' ? Icons.handshake : Icons.hourglass_empty, color: o['status'] == 'received' ? Colors.green : null),
                      title: Text('${o['quantity']} × ${supplyName(context, o['item'])} · ${o['district']}'),
                      subtitle: Text('${tr(context, _steps[o['status']] ?? '${o['status']}')}${(o['camp'] ?? '') == '' ? '' : ': ${o['camp']}'}'),
                    ),
                ]),
        ),
      ]);
}

class _GiveMoney extends StatefulWidget {
  final String district;
  const _GiveMoney(this.district);
  @override
  State<_GiveMoney> createState() => _GiveMoneyState();
}

class _GiveMoneyState extends State<_GiveMoney> {
  final amount = TextEditingController(text: '500'), name = TextEditingController();
  late final Future<List> camps = Api.get('/districts/${widget.district}/needs').then((value) => value as List);
  final rz = Razorpay();
  String target = ''; // empty = district relief fund

  @override
  void initState() {
    super.initState();
    rz.on(Razorpay.EVENT_PAYMENT_SUCCESS, (PaymentSuccessResponse r) async {
      try {
        final result = await Api.post('/donations/money/verify', {'razorpay_order_id': r.orderId, 'razorpay_payment_id': r.paymentId, 'razorpay_signature': r.signature}) as Map;
        if (mounted) await _showMoneyReceipt(context, result['receipt'] as Map);
      } catch (_) {
        if (mounted) say(context, 'Payment received. Confirmation will appear shortly');
      }
    });
    rz.on(Razorpay.EVENT_PAYMENT_ERROR, (PaymentFailureResponse r) {
      if (mounted) say(context, 'Payment not completed. You were not charged');
    });
  }

  @override
  void dispose() {
    rz.clear();
    super.dispose();
  }

  Future<void> pay() async {
    final amt = int.tryParse(amount.text) ?? 0;
    if (amt < 10) return say(context, 'The minimum donation is ₹10');
    try {
      final o = await Api.post('/donations/money/order', {'district': widget.district, 'camp_id': target, 'amount': amt, 'donor_name': name.text});
      rz.open({'key': o['key_id'], 'amount': o['amount'], 'order_id': o['order_id'], 'name': 'BeaconFlow Kerala relief', 'description': 'Relief donation, ${widget.district}'});
    } on ApiError catch (e) {
      if (mounted) say(context, e.message);
    } catch (_) {
      if (mounted) say(context, 'You need an internet connection to donate money');
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List>(
        future: camps,
        builder: (_, s) {
          final list = s.data ?? [];
          return ListView(padding: const EdgeInsets.all(16), children: [
            DropdownButtonFormField<String>(
              value: target,
              isExpanded: true,
              decoration: InputDecoration(labelText: tr(context, 'Where should it go?')),
              items: [
                DropdownMenuItem(value: '', child: Text('${widget.district} ${tr(context, 'relief fund (any camp that needs it)')}')),
                for (final c in list) DropdownMenuItem(value: c['id'] as String, child: Text(c['name'])),
              ],
              onChanged: (v) => setState(() => target = v!),
            ),
            const SizedBox(height: 12),
            Wrap(spacing: 8, children: [for (final a in [100, 500, 1000, 2000]) ChoiceChip(label: Text('₹$a'), selected: amount.text == '$a', onSelected: (_) => setState(() => amount.text = '$a'))]),
            TextField(controller: amount, keyboardType: TextInputType.number, onChanged: (_) => setState(() {}), decoration: InputDecoration(labelText: tr(context, 'Amount in rupees'), prefixText: '₹ ')),
            TextField(controller: name, decoration: InputDecoration(labelText: tr(context, 'Your name (optional)'))),
            const SizedBox(height: 16),
            FilledButton(onPressed: pay, child: Text('${tr(context, 'Donate')} ₹${amount.text}')),
            Align(alignment: Alignment.center, child: TextButton.icon(onPressed: () => _showMoneyReceipts(context), icon: const Icon(Icons.receipt_long), label: Text(tr(context, 'My receipts')))),
            const Padding(padding: EdgeInsets.only(top: 12), child: Text('Choose UPI at checkout to open an available app such as Google Pay, PhonePe or Paytm. Approve the payment there and you will return to BeaconFlow. Cards and net banking are also available.', style: TextStyle(fontSize: 12))),
          ]);
        },
      );
}
