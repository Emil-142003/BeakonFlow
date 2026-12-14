import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class ApiError implements Exception {
  final String message;
  ApiError(this.message);
  @override
  String toString() => message;
}

/// Talks to the FastAPI backend. Writes made without a network are saved on
/// the phone and sent automatically when the connection returns.
class Api {
  // Android emulator reaches your laptop at 10.0.2.2. Override with --dart-define=API=https://your-server
  static const base = String.fromEnvironment(
    'API',
    defaultValue: 'http://10.0.2.2:8000',
  );
  static final pending = ValueNotifier<int>(0);
  static final failed = ValueNotifier<int>(0);

  static String newId() =>
      '${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(1 << 32).toRadixString(36)}';

  static Future<Map<String, String>> _h() async {
    final t = await FirebaseAuth.instance.currentUser?.getIdToken();
    return {
      'Content-Type': 'application/json',
      if (t != null) 'Authorization': 'Bearer $t',
    };
  }

  static Future<dynamic> _send(String m, String p, [Map? body]) async {
    final req = http.Request(m, Uri.parse('$base$p'))
      ..headers.addAll(await _h());
    if (body != null) req.body = jsonEncode(body);
    final r = await http.Response.fromStream(
      await req.send().timeout(const Duration(seconds: 12)),
    );
    final data = r.body.isEmpty ? null : jsonDecode(r.body);
    if (r.statusCode >= 400)
      throw ApiError(
        data is Map
            ? (data['detail'] is List
                  ? 'Please check the details you entered'
                  : '${data['detail']}')
            : 'Error ${r.statusCode}',
      );
    return data;
  }

  static Future<dynamic> get(String p) => _send('GET', p);

  /// Exchange admin-issued username/password credentials for a Firebase session.
  static Future<void> signInWithUsername(
    String username,
    String password,
  ) async {
    final r = await http
        .post(
          Uri.parse('$base/auth/login'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({'username': username.trim(), 'password': password}),
        )
        .timeout(const Duration(seconds: 12));
    final data = r.body.isEmpty ? null : jsonDecode(r.body);
    if (r.statusCode >= 400) {
      throw ApiError(data is Map ? '${data['detail']}' : 'Sign in failed');
    }
    await FirebaseAuth.instance.signInWithCustomToken(
      data['custom_token'] as String,
    );
  }

  /// Registers a driver for one district. The caller then signs in with the same email and password.
  static Future<void> signUpDriver(Map<String, String> details) =>
      _send('POST', '/auth/driver-signup', details);

  /// Sends right now and fails if offline. Used for payments, which must never be queued.
  static Future<dynamic> post(String p, Map b) => _send('POST', p, b);
  static Future<dynamic> patch(String p, Map b) => _send('PATCH', p, b);
  static Future<dynamic> put(String p, Map b) => _send('PUT', p, b);
  static Future<dynamic> delete(String p) => _send('DELETE', p);

  /// Returns true if sent now, false if saved to send later (offline).
  static Future<bool> write(String m, String p, Map body) async {
    try {
      await _send(m, p, body);
      return true;
    } on ApiError {
      rethrow;
    } catch (_) {
      final sp = await SharedPreferences.getInstance();
      final q = sp.getStringList('queue') ?? [];
      q.add(jsonEncode({'m': m, 'p': p, 'b': body}));
      await sp.setStringList('queue', q);
      pending.value = q.length;
      return false;
    }
  }

  static Future<void> flush() async {
    final sp = await SharedPreferences.getInstance();
    final q = sp.getStringList('queue') ?? [];
    while (q.isNotEmpty) {
      final j = jsonDecode(q.first);
      try {
        await _send(j['m'], j['p'], j['b']);
      } on ApiError {
        // Keep server-rejected operations visible so the user can retry after resolving the cause.
        final failedRows = sp.getStringList('failed_queue') ?? [];
        failedRows.add(
          jsonEncode({
            'm': j['m'],
            'p': j['p'],
            'b': j['b'],
            'reason': 'Server rejected this update',
          }),
        );
        await sp.setStringList('failed_queue', failedRows);
        failed.value = failedRows.length;
      } catch (_) {
        break; // still offline
      }
      q.removeAt(0);
    }
    await sp.setStringList('queue', q);
    pending.value = q.length;
  }

  static Future<void> retryFailed() async {
    final sp = await SharedPreferences.getInstance();
    final rows = sp.getStringList('failed_queue') ?? [];
    final remaining = <String>[];
    for (final raw in rows) {
      final j = jsonDecode(raw);
      try {
        await _send(j['m'], j['p'], j['b']);
      } on ApiError catch (e) {
        j['reason'] = e.message;
        remaining.add(jsonEncode(j));
      } catch (_) {
        remaining.add(raw);
      }
    }
    await sp.setStringList('failed_queue', remaining);
    failed.value = remaining.length;
  }

  static Future<void> init() async {
    final sp = await SharedPreferences.getInstance();
    pending.value = (sp.getStringList('queue') ?? []).length;
    failed.value = (sp.getStringList('failed_queue') ?? []).length;
    Connectivity().onConnectivityChanged.listen((r) {
      if (!r.contains(ConnectivityResult.none)) flush();
    });
    flush();
  }
}
