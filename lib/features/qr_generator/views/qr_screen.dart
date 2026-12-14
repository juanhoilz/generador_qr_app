import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:http/http.dart' as http;

import '../../../core/attendance_clock.dart';
import '../../../core/session.dart';
import '../../auth/styles/login_colors.dart';
import '../../auth/views/login_screen.dart';
import '../../auth/views/support_login_dialog.dart';
import '../../device/device_registration.dart';
import '../services/local_server_service.dart';

const _qrRotationSeconds = 10;

class QrScreen extends StatefulWidget {
  const QrScreen({super.key});
  @override
  State<QrScreen> createState() => _QrScreenState();
}

class _QrScreenState extends State<QrScreen> with WidgetsBindingObserver {
  SharedPreferences? _prefs;
  DeviceRegistration? _device;
  LocalServerService? _server;
  final _timeClient = http.Client();
  final _secondsToRotation = ValueNotifier(_qrRotationSeconds);
  late AttendanceClock _clock;
  String? _timeError;
  Timer? _poll;
  Timer? _rotation;
  Future<bool>? _checking;
  bool _busy = false;
  bool _syncing = false;
  bool _loading = true;
  bool _sessionValid = false;
  bool _allowed = false;
  bool _leaving = false;
  String? _error;
  String _ip = '';
  String _qr = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      _clock = AttendanceClock(_prefs!, _timeClient);
      _device = DeviceRegistration(_prefs!);
      await _device!.initialize();
      if (!mounted || _leaving) return;
      await _update();
      if (!mounted || _leaving) return;
      _poll = Timer.periodic(
        const Duration(seconds: 15),
        (_) => unawaited(_update()),
      );
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<bool> _authorize({bool renew = false}) {
    if (_leaving || !mounted) return Future.value(false);
    return _checking ??= _check(renew).whenComplete(() => _checking = null);
  }

  Future<bool> _check(bool renew) async {
    final wasOffline = _device!.offline || !_sessionValid;
    try {
      DateTime? utc;
      try {
        await _clock.refresh();
      } on AttendanceTimeUnavailable {
        // Una consulta fallida no invalida la aprobación ni detiene la cola.
      }
      try {
        utc = await _clock.currentUtc();
      } on AttendanceTimeUnavailable {
        // Sin referencia todavía se puede consultar la autorización.
      }
      if (_leaving || !mounted) return false;
      _sessionValid = await Session.refreshIfNeeded(_prefs!, utc: utc);
      if (_leaving || !mounted) return false;
      if (_sessionValid) {
        await _device!.refresh(
          _prefs!.getString('access_token')!,
          renew: renew,
        );
      } else {
        _device!.offline = true;
      }
      _allowed = _device!.autorizado;
      if (wasOffline && _allowed && _sessionValid && !_device!.offline) {
        _server?.synchronize().ignore();
      }
      _error = null;
    } catch (e) {
      _allowed = false;
      await _device!.invalidate();
      _error = '$e';
    }
    if (_leaving || !mounted) return false;
    setState(() {});
    return _allowed;
  }

  Future<void> _update({bool renew = false}) async {
    if (_busy || _leaving || _device == null) return;
    setState(() => _busy = true);
    try {
      final allowed = await _authorize(renew: renew);
      if (!mounted || _leaving) return;
      if (allowed && _server == null) {
        _ip = await LocalServerService.obtenerIPLocal();
        if (!mounted || _leaving) return;
        final server = LocalServerService(
          // La comprobación remota corre cada 15 s. El teléfono solo espera 5 s;
          // aquí se exige la aprobación ya confirmada, sin otra espera de red.
          authorize: () async =>
              mounted && !_leaving && _allowed && _device!.autorizado,
          token: () => _prefs!.getString('access_token') ?? '',
          canSend: () => _sessionValid && !_device!.offline,
          uuid: _device!.uuid,
          scope: _device!.scope,
        );
        _server = server;
        try {
          await server.iniciarServidor();
        } catch (_) {
          await server.detenerServidor();
          _server = null;
          rethrow;
        }
        if (!mounted || _leaving) {
          await server.detenerServidor();
          return;
        }
        await _rotate(server);
      } else if (!allowed) {
        _rotation?.cancel();
        final server = _server;
        _server = null;
        await server?.detenerServidor();
        _qr = '';
      }
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rotate(LocalServerService server) async {
    DateTime? utc;
    String? timeError;
    try {
      utc = await _clock.currentUtc();
      if (utc == null) {
        timeError = 'Conecta la tablet a Internet para verificar la hora.';
      }
    } on AttendanceTimeUnavailable {
      timeError = 'No se pudo verificar el reloj de la tablet.';
    }

    if (!mounted || _leaving || !identical(_server, server)) return;
    if (_allowed) {
      setState(() {
        _timeError = timeError;
        _qr = utc == null
            ? ''
            : jsonEncode({
                'ip': _ip,
                'puerto': LocalServerService.port,
                'ts': utc.millisecondsSinceEpoch,
              });
      });
    }
    _scheduleRotation(server);
  }

  void _scheduleRotation(LocalServerService server) {
    if (_qr.isEmpty) {
      _rotation = Timer(
        const Duration(seconds: _qrRotationSeconds),
        () => unawaited(_rotate(server)),
      );
      return;
    }

    _secondsToRotation.value = _qrRotationSeconds;
    _rotation = Timer.periodic(const Duration(seconds: 1), (timer) {
      final remaining = _qrRotationSeconds - timer.tick;
      if (remaining > 0) {
        _secondsToRotation.value = remaining;
        return;
      }
      timer.cancel();
      _secondsToRotation.value = 0;
      unawaited(_rotate(server));
    });
  }

  Future<String> _supportIp() async {
    if (_server != null && _ip.isNotEmpty) return _ip;
    try {
      return await LocalServerService.obtenerIPLocal();
    } on StateError {
      return '';
    } on Exception {
      return '';
    }
  }

  Future<void> _showSupport(DeviceRegistration device) async {
    final allowed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const SupportLoginDialog(),
    );
    if (allowed != true || !mounted || _leaving) return;

    final ip = _supportIp();
    final fields = [
      ('Puerto', '${LocalServerService.port}'),
      ('Modelo', device.modelo),
      ('UUID', device.uuid),
    ];
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Soporte'),
        backgroundColor: const Color(0xFFF0FAF8),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Datos de la estación'),
            FutureBuilder<String>(
              future: ip,
              builder: (context, snapshot) => _supportField(
                context,
                'IP de la red local',
                snapshot.connectionState == ConnectionState.done
                    ? snapshot.data ?? ''
                    : 'Consultando…',
              ),
            ),
            for (final (label, value) in fields)
              _supportField(context, label, value),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
  }

  Widget _supportField(BuildContext context, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.labelMedium),
          SelectableText(value.isEmpty ? 'No disponible' : value),
        ],
      ),
    );
  }

  Future<void> _synchronizePending() async {
    final server = _server;
    if (server == null || _syncing || _leaving) return;
    setState(() => _syncing = true);
    String message;
    try {
      final allowed = await _authorize();
      final result = await server.synchronize();
      if (result.pending == 0 && result.sentIds.isEmpty) {
        message = 'No hay checadas pendientes.';
      } else {
        message =
            'Enviadas: ${result.sentIds.length}. '
            'Pendientes: ${result.pending}. '
            'Con error: ${result.pendingWithErrors}.';
        if (result.pending > 0) {
          if (!allowed) {
            message += ' Verifica la sesión y la autorización de la tablet.';
          } else if (!server.canSend()) {
            message += ' El servidor no está disponible en este momento.';
          }
        }
      }
    } catch (_) {
      message = 'No se pudo sincronizar. Intenta de nuevo.';
    }
    if (!mounted || _leaving) return;
    setState(() => _syncing = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _logout() async {
    if (_leaving) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('¿Cerrar sesión?'),
        content: const Text(
          'El checador dejará de recibir asistencias hasta que vuelvas a iniciar sesión.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Cerrar sesión'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _leaving) return;

    _leaving = true;
    _poll?.cancel();
    _rotation?.cancel();
    await _server?.detenerServidor();
    // Esperar las escrituras de renovación antes de limpiar la sesión.
    await _checking;
    if (_prefs != null) await Session.clear(_prefs!);
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => const LoginScreen()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_update());
  }

  @override
  void dispose() {
    _leaving = true;
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _rotation?.cancel();
    _secondsToRotation.dispose();
    unawaited(_server?.detenerServidor());
    _timeClient.close();
    _device?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final device = _device;
    final server = _server;
    if (!_loading &&
        _allowed &&
        server != null &&
        _qr.isNotEmpty &&
        device != null) {
      return Scaffold(
        backgroundColor: LoginColors.background,
        body: _ChecadorBackground(
          softHalos: true,
          child: SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: LoginColors.secondary,
                        ),
                        onPressed: () => _showSupport(device),
                        child: const Text('Soporte'),
                      ),
                      IconButton(
                        color: LoginColors.secondary,
                        tooltip: 'Cerrar sesión',
                        icon: const Icon(Icons.logout),
                        onPressed: _logout,
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: _ActiveChecadorView(
                    qr: _qr,
                    secondsToRotation: _secondsToRotation,
                    offline: device.offline,
                    pendingCount: server.pendingCount,
                    syncing: _syncing,
                    error: _error,
                    onSynchronize: _synchronizePending,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final pending = device?.estado == 'pendiente';
    if (!_loading &&
        device != null &&
        (pending || device.eliminado || device.estado == 'rechazado')) {
      return Scaffold(
        backgroundColor: LoginColors.background,
        body: _ChecadorBackground(
          softHalos: true,
          child: _DeviceApprovalNotice(
            status: device.eliminado
                ? 'Estado: Eliminado de el sistema,\nde click en el botón'
                : 'Estado: ${device.estado}',
            details: pending
                ? _PendingApprovalDetails(
                    code: device.codigo,
                    expiresAt: device.venceEn,
                  )
                : null,
            busy: _busy,
            error: _error,
            offline: device.offline,
            onRenew: !pending || _error != null
                ? () => _update(renew: true)
                : null,
            onSupport: device.eliminado ? () => _showSupport(device) : null,
            onLogout: _logout,
          ),
        ),
      );
    }
    final disabled =
        _error == null &&
        device != null &&
        !device.offline &&
        device.estado == 'aprobado' &&
        !device.autorizado;
    return Scaffold(
      backgroundColor: LoginColors.background,
      appBar: AppBar(
        backgroundColor: disabled
            ? LoginColors.background
            : const Color(0xFFEAFBF9),
        title: Text(
          disabled ? 'ASISTRA' : 'Autorización de Tablet',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (!_loading && device != null)
            TextButton(
              onPressed: () => _showSupport(device),
              child: const Text('Soporte'),
            ),
          IconButton(
            tooltip: 'Cerrar sesión',
            icon: const Icon(Icons.logout),
            onPressed: _logout,
          ),
        ],
      ),
      body: _ChecadorBackground(
        softHalos: disabled,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : disabled
            ? const _DisabledDeviceNotice()
            : Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.phonelink_lock, size: 64),
                        const SizedBox(height: 16),
                        Text(
                          _allowed && _timeError != null
                              ? _timeError!
                              : _error != null
                              ? 'No se pudo habilitar el checador'
                              : device?.offline == true
                              ? 'Conecta a internet la tablet para verificar su aprobación'
                              : 'Estado: ${device?.estado ?? 'sin registro'}',
                          style: Theme.of(context).textTheme.titleLarge,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 20),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(
                              _error!,
                              style: const TextStyle(color: Colors.red),
                            ),
                          ),
                        const SizedBox(height: 12),
                        if (_busy) const LinearProgressIndicator(),
                        if (device?.estado == 'vencido' || _error != null)
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => _update(renew: true),
                            child: const Text(
                              'Generar nuevo código y solicitar aprobación',
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class _DeviceApprovalNotice extends StatelessWidget {
  const _DeviceApprovalNotice({
    required this.status,
    this.details,
    required this.busy,
    required this.error,
    required this.offline,
    this.onRenew,
    this.onSupport,
    required this.onLogout,
  });

  final String status;
  final Widget? details;
  final bool busy;
  final String? error;
  final bool offline;
  final VoidCallback? onRenew;
  final VoidCallback? onSupport;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    final approvalDetails = details;
    final feedback =
        error ??
        (offline
            ? (approvalDetails != null
                  ? 'Conecta la tablet a internet para verificar su aprobación.'
                  : 'Conecta la tablet a internet para solicitar aprobación.')
            : null);
    final secondaryStyle = TextButton.styleFrom(
      foregroundColor: LoginColors.secondary,
      minimumSize: const Size(48, 48),
    );

    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              padding: const EdgeInsets.fromLTRB(24, 32, 24, 16),
              decoration: BoxDecoration(
                color: LoginColors.field.withValues(alpha: 0.90),
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: LoginColors.field),
                boxShadow: [
                  BoxShadow(
                    color: LoginColors.text.withValues(alpha: 0.07),
                    blurRadius: 32,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: LoginColors.text,
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: Image.asset(
                        'assets/images/iconoqrasistra.png',
                        width: 104,
                        height: 104,
                        fit: BoxFit.contain,
                        semanticLabel: 'Logo de Asistra',
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Semantics(
                    header: true,
                    child: const Text(
                      'Autorización de Tablet',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: LoginColors.text,
                        fontSize: 28,
                        height: 1.15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      status,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: LoginColors.secondary,
                        fontSize: 16,
                        height: 1.5,
                      ),
                    ),
                  ),
                  if (approvalDetails != null) ...[
                    const SizedBox(height: 12),
                    approvalDetails,
                    if (busy) ...[
                      const SizedBox(height: 12),
                      const LinearProgressIndicator(color: LoginColors.primary),
                    ],
                  ],
                  if (onRenew != null) ...[
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: busy ? null : onRenew,
                      style:
                          FilledButton.styleFrom(
                            foregroundColor: LoginColors.onPrimary,
                            backgroundColor: LoginColors.primary,
                            minimumSize: const Size(0, 56),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                            textStyle: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ).copyWith(
                            overlayColor: WidgetStateProperty.resolveWith(
                              (states) => states.contains(WidgetState.pressed)
                                  ? Colors.transparent
                                  : null,
                            ),
                            backgroundColor: WidgetStateProperty.resolveWith((
                              states,
                            ) {
                              if (states.contains(WidgetState.disabled)) {
                                return null;
                              }
                              if (states.contains(WidgetState.pressed)) {
                                return LoginColors.pressed;
                              }
                              return LoginColors.primary;
                            }),
                          ),
                      child: const Text(
                        'Generar nuevo código y solicitar aprobación',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                  if (feedback != null) ...[
                    const SizedBox(height: 8),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        feedback,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: error == null
                              ? LoginColors.secondary
                              : LoginColors.error,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    children: [
                      if (onSupport != null)
                        TextButton(
                          onPressed: onSupport,
                          style: secondaryStyle,
                          child: const Text('Soporte'),
                        ),
                      TextButton(
                        onPressed: onLogout,
                        style: secondaryStyle,
                        child: const Text('Cerrar sesión'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PendingApprovalDetails extends StatelessWidget {
  const _PendingApprovalDetails({required this.code, required this.expiresAt});

  static const _months = [
    'enero',
    'febrero',
    'marzo',
    'abril',
    'mayo',
    'junio',
    'julio',
    'agosto',
    'septiembre',
    'octubre',
    'noviembre',
    'diciembre',
  ];

  final String code;
  final String? expiresAt;

  String _formatExpiration(String value) {
    // La vigencia se presenta en la hora que devuelve el panel web.
    final date = DateTime.tryParse(
      value.replaceFirstMapped(
        RegExp(r'([T ].*)(?:[+-]\d{2}:?\d{2})$'),
        (match) => '${match[1]}Z',
      ),
    );
    if (date == null) return value;

    final hour = TimeOfDay.fromDateTime(date).hourOfPeriod;
    final minute = date.minute.toString().padLeft(2, '0');
    final period = date.hour < 12 ? 'a. m.' : 'p. m.';
    return '${date.day} de ${_months[date.month - 1]} de ${date.year}, '
        '${hour == 0 ? 12 : hour}:$minute $period';
  }

  @override
  Widget build(BuildContext context) {
    final expiration = expiresAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: LoginColors.turquoise,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: SelectableText(
              code,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: LoginColors.text,
                fontSize: 22,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        if (expiration != null) ...[
          const SizedBox(height: 8),
          Text(
            'Vigencia del código\n${_formatExpiration(expiration)}',
            textAlign: TextAlign.center,
            style: const TextStyle(color: LoginColors.secondary),
          ),
        ],
      ],
    );
  }
}

class _DisabledDeviceNotice extends StatelessWidget {
  const _DisabledDeviceNotice();

  @override
  Widget build(BuildContext context) {
    const bodyStyle = TextStyle(
      color: LoginColors.secondary,
      fontSize: 16,
      height: 1.5,
    );

    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: LoginColors.field.withValues(alpha: 0.90),
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: LoginColors.field),
                boxShadow: [
                  BoxShadow(
                    color: LoginColors.text.withValues(alpha: 0.06),
                    blurRadius: 32,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 112,
                    height: 112,
                    decoration: BoxDecoration(
                      color: LoginColors.text,
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Image.asset(
                      'assets/images/iconoqrasistra.png',
                      fit: BoxFit.contain,
                      semanticLabel: 'Logo de Asistra',
                    ),
                  ),
                  const SizedBox(height: 24),
                  Semantics(
                    header: true,
                    liveRegion: true,
                    child: const Text(
                      'Dispositivo deshabilitado',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: LoginColors.text,
                        fontSize: 28,
                        height: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Por el momento, no puedes registrar asistencias desde este dispositivo.',
                    textAlign: TextAlign.center,
                    style: bodyStyle,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Contacta a soporte para solicitar la reactivación.',
                    textAlign: TextAlign.center,
                    style: bodyStyle,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ActiveChecadorView extends StatelessWidget {
  const _ActiveChecadorView({
    required this.qr,
    required this.secondsToRotation,
    required this.offline,
    required this.pendingCount,
    required this.syncing,
    required this.error,
    required this.onSynchronize,
  });

  final String qr;
  final ValueListenable<int> secondsToRotation;
  final bool offline;
  final ValueListenable<int> pendingCount;
  final bool syncing;
  final String? error;
  final VoidCallback onSynchronize;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: LoginColors.field.withValues(alpha: 0.90),
                  border: Border.all(color: LoginColors.field),
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [
                    BoxShadow(
                      color: LoginColors.text.withValues(alpha: 0.08),
                      blurRadius: 28,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ValueListenableBuilder<int>(
                      valueListenable: pendingCount,
                      builder: (context, count, child) => Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _ConnectionIndicator(offline: offline),
                          if (count > 0) _PendingAttendanceCount(count: count),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      'Escanea el QR para registrar tu asistencia',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: LoginColors.secondary,
                        fontSize: 18,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 230),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            AspectRatio(
                              aspectRatio: 1,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: LoginColors.field,
                                  borderRadius: BorderRadius.circular(16),
                                  boxShadow: [
                                    BoxShadow(
                                      color: LoginColors.text.withValues(
                                        alpha: 0.08,
                                      ),
                                      blurRadius: 16,
                                      offset: const Offset(0, 6),
                                    ),
                                  ],
                                ),
                                child: RepaintBoundary(
                                  child: QrImageView(
                                    data: qr,
                                    padding: const EdgeInsets.all(16),
                                    semanticsLabel:
                                        'Código QR para registrar asistencia',
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            _QrRotationCountdown(seconds: secondsToRotation),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 22),
                    FilledButton(
                      onPressed: offline || syncing ? null : onSynchronize,
                      style: FilledButton.styleFrom(
                        backgroundColor: LoginColors.primary,
                        foregroundColor: LoginColors.onPrimary,
                        disabledBackgroundColor: LoginColors.background,
                        disabledForegroundColor: LoginColors.secondary,
                        minimumSize: const Size(0, 52),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: offline
                              ? const BorderSide(color: LoginColors.border)
                              : BorderSide.none,
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.sync, size: 20),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              syncing
                                  ? 'Sincronizando…'
                                  : 'Sincronizar pendientes',
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Visibility(
                visible: offline,
                maintainState: true,
                maintainAnimation: true,
                maintainSize: true,
                child: const Text(
                  'Las asistencias recibidas se guardan en esta tablet hasta '
                  'que vuelva la conexión con el servidor.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: LoginColors.secondary, height: 1.45),
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 14),
                Text(
                  error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: LoginColors.error),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _QrRotationCountdown extends StatelessWidget {
  const _QrRotationCountdown({required this.seconds});

  final ValueListenable<int> seconds;

  @override
  Widget build(BuildContext context) {
    const fontSize = 32.0;
    final diameter = MediaQuery.textScalerOf(context).scale(fontSize) + 32;

    return Center(
      child: SizedBox.square(
        dimension: diameter,
        child: RepaintBoundary(
          child: ValueListenableBuilder<int>(
            valueListenable: seconds,
            builder: (context, remaining, child) {
              final unit = remaining == 1 ? 'segundo' : 'segundos';
              return Semantics(
                label: remaining == 0
                    ? 'Renovando el código QR'
                    : 'El código QR cambia en $remaining $unit',
                excludeSemantics: true,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CircularProgressIndicator(
                      value: remaining / _qrRotationSeconds,
                      color: LoginColors.primary,
                      backgroundColor: LoginColors.turquoise,
                      strokeWidth: 3,
                      strokeCap: StrokeCap.round,
                      trackGap: 0,
                    ),
                    Padding(
                      padding: const EdgeInsets.all(8),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '$remaining',
                          style: const TextStyle(
                            color: LoginColors.pressed,
                            fontSize: fontSize,
                            fontWeight: FontWeight.w700,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _ConnectionIndicator extends StatelessWidget {
  const _ConnectionIndicator({required this.offline});

  final bool offline;

  @override
  Widget build(BuildContext context) {
    final foreground = offline ? LoginColors.secondary : LoginColors.pressed;
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: offline ? LoginColors.lavender : LoginColors.turquoise,
          borderRadius: BorderRadius.circular(24),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                offline ? Icons.wifi_off : Icons.check_circle_outline,
                size: 20,
                color: foreground,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  offline ? 'Sin conexión' : 'En línea',
                  style: TextStyle(
                    color: foreground,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PendingAttendanceCount extends StatelessWidget {
  const _PendingAttendanceCount({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          color: LoginColors.ice,
          borderRadius: BorderRadius.all(Radius.circular(24)),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Text(
            count == 1 ? '1 pendiente' : '$count pendientes',
            semanticsLabel: count == 1
                ? '1 checada pendiente'
                : '$count checadas pendientes',
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: LoginColors.text,
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

class _ChecadorBackground extends StatelessWidget {
  const _ChecadorBackground({required this.child, required this.softHalos});

  final Widget child;
  final bool softHalos;

  @override
  Widget build(BuildContext context) {
    final halos = softHalos
        ? const [
            (Alignment.topLeft, LoginColors.turquoise),
            (Alignment.topRight, LoginColors.ice),
            (Alignment.bottomRight, LoginColors.lavender),
          ]
        : const [
            (Alignment.topLeft, Color(0x668DFFEB)),
            (Alignment.topRight, Color(0x9CA9E7FF)),
            (Alignment.bottomRight, Color(0x85D7BAFF)),
          ];
    return Stack(
      fit: StackFit.expand,
      children: [
        for (final (alignment, color) in halos)
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: alignment,
                radius: 1.05,
                colors: [color, color.withValues(alpha: 0)],
              ),
            ),
          ),
        child,
      ],
    );
  }
}
