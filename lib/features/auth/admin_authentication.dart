import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../core/api_config.dart';

bool hasAdministratorRole(Map<String, dynamic> selfInfo) {
  final data = selfInfo['data'];
  final user = data is Map<String, dynamic> ? data : selfInfo;
  final role = user['role'] ?? user['rol'];
  bool isAdmin(dynamic value) =>
      value is String && value.trim().toLowerCase() == 'administrador';

  if (role is String) return isAdmin(role);
  if (role is Map<String, dynamic>) {
    return isAdmin(role['name'] ?? role['nombre']);
  }
  final roles = user['roles'];
  return roles is List &&
      roles.any(
        (role) => isAdmin(
          role is Map<String, dynamic> ? role['name'] ?? role['nombre'] : role,
        ),
      );
}

class AdminAuthenticationException implements Exception {
  const AdminAuthenticationException(this.message);

  final String message;
}

Future<void> confirmAdministrator(
  http.Client client, {
  required String email,
  required String password,
}) async {
  const timeout = Duration(seconds: 10);
  const unavailable = AdminAuthenticationException(
    'No se pudo conectar con el servidor. Verifica tu conexión e intenta de nuevo.',
  );
  const invalidResponse = AdminAuthenticationException(
    'No se pudo verificar el acceso. Intenta de nuevo.',
  );
  try {
    final login = await client
        .post(
          ApiConfig.endpoint('users/authentication'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
          },
          body: jsonEncode({'email': email.trim(), 'password': password}),
        )
        .timeout(timeout);
    if (login.statusCode == 401 || login.statusCode == 403) {
      throw const AdminAuthenticationException(
        'No se pudo iniciar sesión. Verifica tus credenciales de administrador.',
      );
    }
    if (login.statusCode != 200) throw invalidResponse;
    final loginData = jsonDecode(login.body);
    final token = loginData is Map<String, dynamic>
        ? loginData['access_token']
        : null;
    if (token is! String || token.trim().isEmpty) throw invalidResponse;

    final account = await client
        .get(
          ApiConfig.endpoint('users/self-info'),
          headers: {
            'Accept': 'application/json',
            'Authorization': 'Bearer $token',
          },
        )
        .timeout(timeout);
    if (account.statusCode != 200) throw invalidResponse;
    final selfInfo = jsonDecode(account.body);
    if (selfInfo is! Map<String, dynamic> ||
        selfInfo['id'] is! int ||
        selfInfo['personal_id'] is! int) {
      throw invalidResponse;
    }
    if (!hasAdministratorRole(selfInfo)) {
      throw const AdminAuthenticationException(
        'Solo una cuenta de administrador puede acceder a Soporte.',
      );
    }
  } on TimeoutException {
    throw unavailable;
  } on SocketException {
    throw unavailable;
  } on http.ClientException {
    throw unavailable;
  } on FormatException {
    throw invalidResponse;
  }
}
