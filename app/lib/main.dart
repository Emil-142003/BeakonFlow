import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'api.dart';
import 'firebase_options.dart'; // created by: flutterfire configure
import 'admin.dart';
import 'driver.dart';
import 'screens.dart';
import 'strings.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  await Api.init();
  await BeaconLanguage.init();
  runApp(const BeaconFlow());
}

class BeaconFlow extends StatelessWidget {
  const BeaconFlow({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Locale>(
    valueListenable: BeaconLanguage.locale,
    builder: (_, locale, __) => MaterialApp(
      title: 'BeaconFlow',
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('ml')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0B5C7A),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF0B5C7A),
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: StreamBuilder<User?>(
        stream: FirebaseAuth.instance.authStateChanges(),
        builder: (_, s) => s.data == null ? const LoginScreen() : const Home(),
      ),
    ),
  );
}

/// Route authenticated users to their role-specific workspace.
class Home extends StatelessWidget {
  const Home({super.key});
  @override
  Widget build(BuildContext context) => FutureBuilder<IdTokenResult>(
    future: FirebaseAuth.instance.currentUser!.getIdTokenResult(true),
    builder: (_, s) {
      if (!s.hasData)
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      final c = s.data!.claims ?? {};
      if (c['role'] == 'super_admin') return const SuperAdminScreen();
      if (c['role'] == 'admin' && c['district'] != null)
        return AdminScreen(c['district'] as String);
      if (c['role'] == 'driver') return const DriverScreen();
      // Relief volunteers order supplies and track deliveries. Everyone else is a donor.
      return DistrictScreen(
        donor: c['role'] != 'volunteer',
        district: c['district'] as String?,
      );
    },
  );
}
