import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

import '../../../core/api_config.dart';

typedef SynchronizationResult = ({
  Set<int> sentIds,
  Map<int, String> errors,
  int pending,
  int pendingWithErrors,
});

class LocalServerService {
  static const port = 8080;

  LocalServerService({
    required this.authorize,
    required this.token,
    required this.canSend,
    required this.uuid,
    required this.scope,
    http.Client? client,
    this.database,
  }) : _client = client ?? http.Client();

  final Future<bool> Function() authorize;
  final String Function() token;
  final bool Function() canSend;
  final String uuid;
  final String scope;
  final http.Client _client;
  final _pendingCount = ValueNotifier<int>(0);
  ValueListenable<int> get pendingCount => _pendingCount;

  HttpServer? _server;
  Database? database;
  Timer? _syncTimer;
  Future<SynchronizationResult>? _sync;
  int _queueRevision = 0;
  bool _stopped = false;

  Future<void> _initDB() async {
    if (database != null) return;
    database = await openDatabase(
      join(await getDatabasesPath(), 'asistencias_offline.db'),
      version: 3,
      onCreate: (db, version) async {
        await db.execute('''CREATE TABLE asistencias_pendientes (
          id INTEGER PRIMARY KEY AUTOINCREMENT, employeeNumber TEXT,
          datetime TEXT, device_uuid TEXT, scope TEXT, last_error TEXT)''');
      },
      onUpgrade: (db, old, version) async {
        if (old < 2) {
          await db.execute(
            'ALTER TABLE asistencias_pendientes ADD COLUMN device_uuid TEXT',
          );
          await db.execute(
            'ALTER TABLE asistencias_pendientes ADD COLUMN scope TEXT',
          );
        }
        if (old < 3) {
          await db.execute(
            'ALTER TABLE asistencias_pendientes ADD COLUMN last_error TEXT',
          );
        }
      },
    );
  }

  Future<void> iniciarServidor() async {
    if (!await authorize()) throw StateError('Tablet sin aprobación.');
    if (_stopped) return;
    await _initDB();
    final pending = await _pendingRows();
    if (_stopped) return;
    _pendingCount.value = pending.length;
    final server = await shelf_io.serve(handler, await obtenerIPLocal(), port);
    if (_stopped) {
      await server.close(force: true);
      return;
    }
    _server = server;
    _syncTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      synchronize().ignore();
    });
    synchronize().ignore();
  }

  Handler get handler {
    final router = Router();
    router.post('/registrar', _register);
    return router.call;
  }

  Response _reply(int code, String message) => Response(
    code,
    body: jsonEncode({
      'status': code == 200 ? 'success' : 'error',
      'mensaje': message,
    }),
    headers: {'Content-Type': 'application/json'},
  );

  Future<Response> _register(Request request) async {
    try {
      if (_stopped || !await authorize() || _stopped) {
        return _reply(
          403,
          'La tablet no está autorizada para registrar asistencias.',
        );
      }
      final dynamic data;
      try {
        data = jsonDecode(await request.readAsString());
      } on FormatException {
        return _reply(400, 'Se requiere un objeto JSON válido.');
      }
      if (data is! Map) {
        return _reply(400, 'Se requiere un objeto JSON válido.');
      }
      // La estación aporta su identidad; el teléfono solo entrega el evento.
      if (data.keys.any(
        (key) => key != 'employeeNumber' && key != 'datetime',
      )) {
        return _reply(400, 'Solo se admiten employeeNumber y datetime.');
      }
      if (data['employeeNumber'] is! String ||
          (data['employeeNumber'] as String).trim().isEmpty) {
        return _reply(
          400,
          'employeeNumber es obligatorio y debe ser texto no vacío.',
        );
      }
      if (!_isValidDate(data['datetime'])) {
        return _reply(
          400,
          'datetime es obligatorio y debe ser una fecha válida '
          '(yyyy/MM/dd HH:mm:ss o ISO 8601).',
        );
      }
      final employee = (data['employeeNumber'] as String).trim();
      final date = data['datetime'] as String;
      if (_stopped || !await authorize() || _stopped) {
        return _reply(403, 'La tablet no está autorizada.');
      }
      final id = await database!.insert('asistencias_pendientes', {
        'employeeNumber': employee,
        'datetime': date,
        'device_uuid': uuid,
        'scope': scope,
      });
      _queueRevision++;
      if (!_stopped) _pendingCount.value++;
      if (!canSend()) {
        return _reply(
          200,
          'Guardado localmente. Se enviará cuando el servidor esté disponible.',
        );
      }

      // La checada ya está a salvo. No esperar a que se vacíe una cola larga
      // antes de responder al teléfono.
      try {
        final result = await synchronize().timeout(
          const Duration(milliseconds: 4250),
        );
        if (result.sentIds.contains(id)) {
          return _reply(200, '¡Asistencia registrada en línea!');
        }
        final error = result.errors[id];
        if (error != null) {
          return _reply(200, 'Guardado localmente. $error');
        }
      } catch (_) {
        // Un problema al sincronizar no invalida el guardado local.
      }
      return _reply(200, 'Guardado localmente. Pendiente de sincronización.');
    } catch (_) {
      return _reply(
        503,
        'No se pudo validar o guardar la asistencia. Reintenta.',
      );
    }
  }

  static String _rejectionMessage(http.Response response) {
    final summary =
        'El servidor rechazó la asistencia (HTTP ${response.statusCode}).';
    // Traducir los errores conocidos de PHP sin exponer claves ni datos internos.
    try {
      final body = jsonDecode(response.body);
      dynamic error = body is Map ? body['errorMessage'] : null;
      // AppException puede llegar como JSON serializado dentro de errorMessage.
      if (error is String && error.trimLeft().startsWith('{')) {
        final detail = jsonDecode(error);
        error = detail is Map ? detail['errorMessage'] : null;
      }
      if (response.statusCode == 404 && error is String) {
        if (error.startsWith(
          'No se encontró el personal con numero de empleado:',
        )) {
          return '$summary El número de empleado no existe o está inactivo en '
              'este servidor. Revisa la cuenta del empleado.';
        }
        if (error.startsWith('No se encontró el dispositivo con Id:')) {
          return '$summary La estación móvil no existe o está inactiva. '
              'Revisa su autorización en Dispositivos móviles.';
        }
      }
    } on FormatException {
      // Un proxy o servidor web puede devolver HTML en lugar de JSON.
    }
    if (response.statusCode == 404) {
      return '$summary Verifica la URL de la API y la ruta asistencias/registrar; '
          'la respuesta no identifica un empleado o estación faltante.';
    }
    if (response.statusCode == 401) {
      return '$summary La sesión de la estación no es válida. Inicia sesión nuevamente.';
    }
    if (response.statusCode == 403) {
      return '$summary La estación no está autorizada para enviar checadas. '
          'Revisa su aprobación, responsable y estado activo.';
    }
    if (response.statusCode == 400) {
      return '$summary Verifica los datos de la checada y actualiza la app '
          'al contrato móvil del servidor.';
    }
    return summary;
  }

  static bool _isValidDate(dynamic value) {
    if (value is! String) return false;
    if (!value.contains('/')) return DateTime.tryParse(value) != null;
    final match = RegExp(r'^(\d{4})/(\d{2})/(\d{2}) (\d{2}):(\d{2}):(\d{2})$')
        .firstMatch(value);
    if (match == null) return false;
    final parts = [for (var i = 1; i <= 6; i++) int.parse(match.group(i)!)];
    final date = DateTime.utc(
      parts[0],
      parts[1],
      parts[2],
      parts[3],
      parts[4],
      parts[5],
    );
    return date.year == parts[0] &&
        date.month == parts[1] &&
        date.day == parts[2] &&
        date.hour == parts[3] &&
        date.minute == parts[4] &&
        date.second == parts[5];
  }

  Future<http.Response> _send(String employee, String date) => _client
      .post(
        ApiConfig.endpoint('asistencias/registrar'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'Authorization': 'Bearer ${token()}',
        },
        body: jsonEncode({
          'datetime': date,
          'employeeNumber': employee,
          'deviceId': uuid,
        }),
      )
      .timeout(const Duration(seconds: 4));

  Future<SynchronizationResult> synchronize() =>
      _sync ??= _drainQueue().whenComplete(() => _sync = null);

  Future<List<Map<String, Object?>>> _pendingRows() async =>
      await database?.query(
        'asistencias_pendientes',
        where: 'device_uuid = ? AND scope = ?',
        whereArgs: [uuid, scope],
      ) ??
      [];

  Future<SynchronizationResult> _drainQueue() async {
    final sentIds = <int>{};
    final errors = <int, String>{};
    final blockedEmployees = <String>{};

    scan:
    while (true) {
      final revision = _queueRevision;
      final rows =
          [
            for (final row in await _pendingRows())
              (
                id: row['id'] as int,
                employee: row['employeeNumber'] as String,
                date: row['datetime'] as String,
                timestamp: _attendanceTimestamp(row['datetime'] as String),
              ),
          ]..sort((a, b) {
            final byDate = (a.timestamp ?? 0).compareTo(b.timestamp ?? 0);
            return byDate != 0 ? byDate : a.id.compareTo(b.id);
          });

      for (final row in rows) {
        if (blockedEmployees.contains(row.employee)) continue;
        if (_stopped || !canSend() || !await authorize()) break;
        if (_stopped || !canSend()) break;
        // Una checada recibida durante un envío puede preceder a las restantes.
        if (revision != _queueRevision) continue scan;

        final error = await _attemptSend(row.employee, row.date);
        if (error == null) {
          final deleted = await database!.delete(
            'asistencias_pendientes',
            where: 'id = ?',
            whereArgs: [row.id],
          );
          if (!_stopped) _pendingCount.value -= deleted;
          sentIds.add(row.id);
        } else {
          await database!.update(
            'asistencias_pendientes',
            {'last_error': error},
            where: 'id = ?',
            whereArgs: [row.id],
          );
          errors[row.id] = error;
          blockedEmployees.add(row.employee);
        }
      }
      final remaining = await _pendingRows();
      if (revision != _queueRevision) continue;
      return (
        sentIds: sentIds,
        errors: errors,
        pending: remaining.length,
        pendingWithErrors: remaining
            .where((row) => row['last_error'] != null)
            .length,
      );
    }
  }

  static int? _attendanceTimestamp(String date) {
    // PHP registra la fecha y hora de la zona incluida en el valor original.
    final clock = date
        .replaceAll('/', '-')
        .replaceFirstMapped(
          RegExp(r'([Tt ].*?)(?: ?[zZ]| ?[+-]\d{2}(?::?\d{2})?)$'),
          (match) => match[1]!,
        );
    return DateTime.tryParse('${clock}Z')?.microsecondsSinceEpoch ??
        DateTime.tryParse(clock)?.microsecondsSinceEpoch;
  }

  Future<String?> _attemptSend(String employee, String date) async {
    try {
      final response = await _send(employee, date);
      if (response.statusCode == 200 || response.statusCode == 201) return null;
      return _rejectionMessage(response);
    } on TimeoutException {
      return 'El servidor no respondió a tiempo.';
    } on SocketException {
      return 'No se pudo conectar con el servidor.';
    } on http.ClientException {
      return 'No se pudo conectar con el servidor.';
    }
  }

  Future<void> detenerServidor() async {
    if (_stopped) return;
    _stopped = true;
    _syncTimer?.cancel();
    _pendingCount.dispose();
    await _server?.close(force: true);
    _server = null;
    _client.close();
    // Dejar que termine la escritura de un envío confirmado antes de reabrir.
    await _sync?.then<void>((_) {}, onError: (Object _, StackTrace _) {});
  }

  static Future<String> obtenerIPLocal() async {
    for (final interface in await NetworkInterface.list()) {
      for (final addr in interface.addresses) {
        if (addr.type == InternetAddressType.IPv4 && !addr.isLoopback) {
          return addr.address;
        }
      }
    }
    throw StateError(
      'Conecta la tablet a una red local para recibir asistencias.',
    );
  }
}
