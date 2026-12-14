import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'strings.dart';

Future<Map<String, dynamic>?> collectDeliveryProof(BuildContext context) =>
    showDialog<Map<String, dynamic>>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _DeliveryProofDialog(),
    );

class _DeliveryProofDialog extends StatefulWidget {
  const _DeliveryProofDialog();
  @override
  State<_DeliveryProofDialog> createState() => _DeliveryProofDialogState();
}

class _DeliveryProofDialogState extends State<_DeliveryProofDialog> {
  final name = TextEditingController();
  String? photo;
  List<List<double>?> points = [];
  int canvasKey = 0;

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Future<void> takePhoto() async {
    final file = await ImagePicker().pickImage(
      source: ImageSource.camera,
      imageQuality: 55,
      maxWidth: 1200,
      maxHeight: 1200,
    );
    if (file == null) return;
    final bytes = await File(file.path).readAsBytes();
    if (bytes.length > 500000) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr(context, 'Photo is too large. Take a closer, smaller photo.'))));
      return;
    }
    if (mounted) setState(() => photo = base64Encode(bytes));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(tr(context, 'Confirm delivery')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr(context, 'Enter the receiver’s name and capture a photo or signature.')),
            TextField(controller: name, decoration: InputDecoration(labelText: tr(context, 'Receiver name')), onChanged: (_) => setState(() {})),
            const SizedBox(height: 12),
            OutlinedButton.icon(onPressed: takePhoto, icon: const Icon(Icons.camera_alt), label: Text(tr(context, photo == null ? 'Take delivery photo' : 'Retake photo'))),
            if (photo != null) ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.memory(base64Decode(photo!), height: 120, fit: BoxFit.cover)),
            const SizedBox(height: 12),
            Text(tr(context, 'Or sign below')),
            const SizedBox(height: 6),
            SizedBox(
              height: 130,
              width: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(border: Border.all(color: Theme.of(context).colorScheme.outline), borderRadius: BorderRadius.circular(8)),
                child: SignaturePad(key: ValueKey(canvasKey), onChanged: (v) => setState(() => points = v)),
              ),
            ),
            TextButton(onPressed: () => setState(() { points = []; canvasKey++; }), child: Text(tr(context, 'Clear signature'))),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Cancel'))),
          FilledButton(
            onPressed: name.text.trim().isNotEmpty && (photo != null || points.whereType<List<double>>().length > 1)
                ? () => Navigator.pop(context, {
                      'receiver_name': name.text.trim(),
                      'photo_base64': photo,
                      'signature': points.whereType<List<double>>().length > 1 ? jsonEncode(points) : null,
                    })
                : null,
            child: Text(tr(context, 'Confirm delivery')),
          ),
        ],
      );
}

class SignaturePad extends StatefulWidget {
  final ValueChanged<List<List<double>?>> onChanged;
  const SignaturePad({super.key, required this.onChanged});
  @override
  State<SignaturePad> createState() => _SignaturePadState();
}

class _SignaturePadState extends State<SignaturePad> {
  final points = <List<double>?>[];

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (e) {
          final x = (e.localPosition.dx / box.maxWidth).clamp(0.0, 1.0).toDouble();
          final y = (e.localPosition.dy / box.maxHeight).clamp(0.0, 1.0).toDouble();
          setState(() => points.add([x, y]));
          widget.onChanged(List.of(points));
        },
        onPanEnd: (_) {
          points.add(null);
          widget.onChanged(List.of(points));
        },
        child: CustomPaint(painter: _SignaturePainter(points), size: Size.infinite),
      ));
}

class SignaturePreview extends StatelessWidget {
  final String data;
  const SignaturePreview({super.key, required this.data});
  @override
  Widget build(BuildContext context) {
    final raw = (jsonDecode(data) as List).map<List<double>?>(
      (p) => p == null ? null : (p as List).map((v) => (v as num).toDouble()).toList(),
    ).toList();
    return SizedBox(height: 130, width: double.infinity, child: CustomPaint(painter: _SignaturePainter(raw)));
  }
}

class _SignaturePainter extends CustomPainter {
  final List<List<double>?> points;
  _SignaturePainter(this.points);
  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()..color = Colors.black..strokeWidth = 2.5..strokeCap = StrokeCap.round..style = PaintingStyle.stroke;
    Offset? previous;
    for (final point in points) {
      if (point == null) { previous = null; continue; }
      final current = Offset(point[0] * size.width, point[1] * size.height);
      if (previous != null) canvas.drawLine(previous, current, pen);
      previous = current;
    }
  }
  @override
  bool shouldRepaint(covariant _SignaturePainter oldDelegate) => true;
}
