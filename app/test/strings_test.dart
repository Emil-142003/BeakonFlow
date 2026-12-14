import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/strings.dart';

Widget localizedLabel(Locale locale, String label) => MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('ml')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: Builder(builder: (context) => Text(tr(context, label))),
    );

void main() {
  testWidgets('renders the English label when English is selected', (tester) async {
    await tester.pumpWidget(localizedLabel(const Locale('en'), 'Sign in'));
    expect(find.text('Sign in'), findsOneWidget);
  });

  testWidgets('renders the Malayalam label when Malayalam is selected', (tester) async {
    await tester.pumpWidget(localizedLabel(const Locale('ml'), 'Sign in'));
    expect(find.text('സൈൻ ഇൻ'), findsOneWidget);
  });
}
