import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class AttendanceTimeUnavailable implements Exception {
  const AttendanceTimeUnavailable();
}

typedef ClockSample = ({int boot, int elapsedMs});
typedef _Reference = ({ClockSample sample, DateTime utc});

class AttendanceClock {
  AttendanceClock(
    this.preferences,
    this.client, {
    this.sample = deviceSample,
    this.officeOffset = _deviceOfficeOffset,
  });

  static const _channel = MethodChannel('generador_qr_app/clock');
  static const _key = 'attendance_time_reference_v1';
  static const _zone = 'America/Mexico_City';
  static final primary = Uri.https('timeapi.io', '/api/Time/current/zone', {
    'timeZone': _zone,
  });
  static final backup = Uri.https(
    'worldtime.timezone.io',
    '/api/timezone/$_zone',
  );
  static const _timeout = Duration(seconds: 4);
  final SharedPreferences preferences;
  final http.Client client;
  final Future<ClockSample> Function() sample;
  final Future<int> Function(DateTime utc) officeOffset;

  static Future<ClockSample> deviceSample() async {
    try {
      final values = await _channel.invokeListMethod<int>('sample');
      if (values != null &&
          values.length == 2 &&
          values[0] >= 0 &&
          values[1] >= 0) {
        return (boot: values[0], elapsedMs: values[1]);
      }
    } on PlatformException {
      throw const AttendanceTimeUnavailable();
    } on MissingPluginException {
      throw const AttendanceTimeUnavailable();
    }
    throw const AttendanceTimeUnavailable();
  }

  static Future<int> _deviceOfficeOffset(DateTime utc) async {
    try {
      final offset = await _channel.invokeMethod<int>(
        'officeOffset',
        utc.millisecondsSinceEpoch,
      );
      if (offset != null) return offset;
    } on PlatformException {
      throw const AttendanceTimeUnavailable();
    } on MissingPluginException {
      throw const AttendanceTimeUnavailable();
    }
    throw const AttendanceTimeUnavailable();
  }

  Future<DateTime> _office(DateTime utc) async =>
      utc.add(Duration(milliseconds: await officeOffset(utc)));

  _Reference? _stored() {
    final raw = preferences.getString(_key);
    if (raw == null) return null;
    try {
      final data = jsonDecode(raw);
      if (data is List && data.length == 3 && data.every((v) => v is int)) {
        return (
          sample: (boot: data[0] as int, elapsedMs: data[1] as int),
          utc: DateTime.fromMillisecondsSinceEpoch(data[2] as int, isUtc: true),
        );
      }
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
    return null;
  }

  DateTime _at(_Reference reference, ClockSample point) => reference.utc.add(
    Duration(milliseconds: point.elapsedMs - reference.sample.elapsedMs),
  );

  ClockSample? _lastAttempt;

  bool _sameBoot(_Reference ref, ClockSample point) =>
      ref.sample.boot == point.boot && ref.sample.elapsedMs <= point.elapsedMs;

  Future<DateTime?> currentUtc() async {
    final now = await sample();
    final ref = _stored();
    return ref != null && _sameBoot(ref, now) ? _at(ref, now) : null;
  }

  // Se intenta renovar periódicamente. Una caída de Internet conserva la
  // referencia anterior mientras siga siendo el mismo arranque de Android.
  Future<void> refresh() async {
    final now = await sample();
    final ref = _stored();
    if (ref != null &&
        _sameBoot(ref, now) &&
        now.elapsedMs - ref.sample.elapsedMs <
            const Duration(hours: 6).inMilliseconds) {
      return;
    }
    final previous = _lastAttempt;
    if (previous != null &&
        previous.boot == now.boot &&
        now.elapsedMs - previous.elapsedMs <
            const Duration(minutes: 1).inMilliseconds) {
      return;
    }
    _lastAttempt = now;
    try {
      await _synchronize();
    } on AttendanceTimeUnavailable {
      // Android 13+ puede conservar hora de red incluso si TLS falla por una
      // fecha manual incorrecta. El sistema indica si tiene una muestra.
      final before = await sample();
      int? epoch;
      try {
        epoch = await _channel.invokeMethod<int>('networkEpoch');
      } on PlatformException {
        throw const AttendanceTimeUnavailable();
      } on MissingPluginException {
        throw const AttendanceTimeUnavailable();
      }
      final end = await sample();
      if (epoch == null ||
          before.boot != end.boot ||
          end.elapsedMs - before.elapsedMs > _timeout.inMilliseconds) {
        throw const AttendanceTimeUnavailable();
      }
      await preferences.setString(
        _key,
        jsonEncode([end.boot, end.elapsedMs, epoch]),
      );
    }
  }

  Future<_Reference> _synchronize() async {
    for (final url in [primary, backup]) {
      try {
        final start = await sample();
        final http.Response response;
        try {
          response = await client
              .get(
                url,
                headers: {
                  'Accept': 'application/json',
                  'Cache-Control': 'no-cache',
                },
              )
              .timeout(_timeout);
        } on Exception {
          // Un fallo de conexión o TLS permite probar la siguiente fuente.
          continue;
        }
        final end = await sample();
        final age = response.headers['age'];
        if (response.statusCode != 200 ||
            (age != null && age.trim() != '0') ||
            start.boot != end.boot ||
            end.elapsedMs < start.elapsedMs ||
            end.elapsedMs - start.elapsedMs > _timeout.inMilliseconds) {
          continue;
        }
        final utc = await _parseUtc(jsonDecode(response.body), url == primary);
        final reference = (
          sample: end,
          utc: utc.add(
            Duration(milliseconds: (end.elapsedMs - start.elapsedMs) ~/ 2),
          ),
        );
        await preferences.setString(
          _key,
          jsonEncode([
            end.boot,
            end.elapsedMs,
            reference.utc.millisecondsSinceEpoch,
          ]),
        );
        return reference;
      } on FormatException {
        continue;
      }
    }
    throw const AttendanceTimeUnavailable();
  }

  Future<DateTime> _parseUtc(Object? data, bool isPrimary) async {
    final value = data is Map
        ? data[isPrimary ? 'dateTime' : 'utc_datetime']
        : null;
    if (data is! Map ||
        data[isPrimary ? 'timeZone' : 'timezone'] != _zone ||
        value is! String) {
      throw const FormatException('Respuesta de hora inválida.');
    }
    final pattern = isPrimary
        ? r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?$'
        : r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|\+00:00)$';
    if (!RegExp(pattern).hasMatch(value)) {
      throw const FormatException('Formato de hora inválido.');
    }
    final timestamp = DateTime.parse(isPrimary ? '${value}Z' : value);
    // DateTime.parse normaliza fechas fuera de rango en vez de rechazarlas.
    if (!timestamp.toIso8601String().startsWith(value.substring(0, 19))) {
      throw const FormatException('Fecha u hora fuera de rango.');
    }
    if (!isPrimary) return timestamp;
    // TimeAPI entrega la hora civil sin offset. Interpretarla en la zona de la oficina.
    final civil = timestamp;
    final utc = civil.subtract(
      Duration(milliseconds: await officeOffset(civil)),
    );
    if (await _office(utc) != civil) {
      throw const FormatException(
        'La hora no corresponde a la zona de la oficina.',
      );
    }
    return utc;
  }
}
