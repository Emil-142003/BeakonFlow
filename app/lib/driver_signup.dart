import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import 'admin.dart' show keralaDistricts;
import 'api.dart';
import 'strings.dart';

/// Drivers register for one district, then sign in with email and password.
class DriverSignupScreen extends StatefulWidget {
  const DriverSignupScreen({super.key});
  @override
  State<DriverSignupScreen> createState() => _DriverSignupState();
}

class _DriverSignupState extends State<DriverSignupScreen> {
  final form = GlobalKey<FormState>();
  final name = TextEditingController(), phone = TextEditingController(), email = TextEditingController(), pass = TextEditingController();
  String? district, vehicle, err;
  bool busy = false;

  @override
  void dispose() {
    for (final c in [name, phone, email, pass]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> submit() async {
    if (busy || !form.currentState!.validate()) return;
    setState(() { busy = true; err = null; });
    final mail = email.text.trim().toLowerCase();
    try {
      await Api.signUpDriver({
        'email': mail, 'password': pass.text, 'district': district!, 'vehicle': vehicle!,
        'name': name.text.trim(), 'phone': phone.text.replaceAll(RegExp(r'[\s-]'), ''),
      });
    } catch (e) {
      if (mounted) setState(() { busy = false; err = e is ApiError ? e.message : tr(context, 'Could not connect. Please try again.'); });
      return;
    }
    if (!mounted) return;
    final nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    final created = tr(context, 'Account created. Please sign in.');
    try {
      await FirebaseAuth.instance.signInWithEmailAndPassword(email: mail, password: pass.text);
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(created)));
    }
    nav.popUntil((r) => r.isFirst); // the home page opens the driver dashboard once signed in
  }

  Widget _text(TextEditingController c, String label, String? Function(String) check, {TextInputType? type, bool hidden = false}) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextFormField(
          controller: c,
          obscureText: hidden,
          keyboardType: type,
          autocorrect: false,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(labelText: tr(context, label)),
          validator: (v) {
            final m = check((v ?? '').trim());
            return m == null ? null : tr(context, m);
          },
        ),
      );

  Widget _choice(String label, List<String> options, ValueChanged<String?> changed) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: DropdownButtonFormField<String>(
          isExpanded: true,
          decoration: InputDecoration(labelText: tr(context, label)),
          items: [for (final o in options) DropdownMenuItem(value: o, child: Text(tr(context, o)))],
          onChanged: changed,
          validator: (v) => v == null ? tr(context, 'Choose one') : null,
        ),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr(context, 'Driver sign up')), actions: const [LanguageButton()]),
        body: Form(
          key: form,
          child: ListView(padding: const EdgeInsets.all(24), children: [
            _text(name, 'Full name', (v) => v.length < 2 ? 'Enter your name' : null),
            _text(phone, 'Phone number', (v) => RegExp(r'^\+?[0-9]{10,13}$').hasMatch(v.replaceAll(RegExp(r'[\s-]'), '')) ? null : 'Enter a valid phone number', type: TextInputType.phone),
            _text(email, 'Email', (v) => RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(v) ? null : 'Enter a valid email', type: TextInputType.emailAddress),
            _text(pass, 'Password', (_) => pass.text.length < 8 ? 'Use at least 8 characters' : null, hidden: true),
            _choice('District', keralaDistricts, (v) => district = v),
            _choice('Vehicle', const ['bike', 'auto', 'van', 'truck', 'boat'], (v) => vehicle = v),
            if (err != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(err!, style: const TextStyle(color: Colors.red))),
            FilledButton(onPressed: busy ? null : submit, child: Text(tr(context, 'Create account'))),
          ]),
        ),
      );
}
