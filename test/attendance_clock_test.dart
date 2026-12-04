import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:generador_qr_app/core/attendance_clock.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('El QR usa hora verificada durante el corte de Internet y detecta reinicios', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final utc = DateTime.utc(2032, 4, 15, 18);
    var boot = 7;
    var elapsed = 1000;
    var online = true;
    final client = MockClient((request) async {
      if (!online || request.url == AttendanceClock.primary) {
        return http.Response('', 503);
      }
      return http.Response(
        jsonEncode({
          'timezone': 'America/Mexico_City',
          'utc_datetime': utc.toIso8601String(),
        }),
        200,
      );
    });
    addTearDown(client.close);
    AttendanceClock clock() => AttendanceClock(
      prefs,
      client,
      sample: () async => (boot: boot, elapsedMs: elapsed),
    );
    final active = clock();
    expect(await active.currentUtc(), isNull);
    await active.refresh();
    expect(await active.currentUtc(), utc);
    online = false;
    elapsed += const Duration(days: 2).inMilliseconds;
    final restored = clock();
    await expectLater(
      restored.refresh(),
      throwsA(isA<AttendanceTimeUnavailable>()),
    );
    expect(await restored.currentUtc(), utc.add(const Duration(days: 2)));
    boot++;
    expect(await restored.currentUtc(), isNull);
  });
}
