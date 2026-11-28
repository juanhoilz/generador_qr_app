import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/session.dart';
import '../../auth/views/login_screen.dart';
import '../../auth/views/support_login_dialog.dart';
import '../../device/device_registration.dart';
import '../services/local_server_service.dart';

class QrScreen extends StatefulWidget {
  const QrScreen({super.key});
  @override
  State<QrScreen> createState() => _QrScreenState();
}

class _QrScreenState extends State<QrScreen> with WidgetsBindingObserver {
  SharedPreferences? _prefs;
  DeviceRegistration? _device;
  LocalServerService? _server;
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
    try {
      _sessionValid = await Session.refreshIfNeeded(_prefs!);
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
          canSend: () =>
              _sessionValid &&
              !_device!.offline &&
              (_prefs!.getInt('expires_at') ?? 0) >
                  DateTime.now().millisecondsSinceEpoch ~/ 1000,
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
        _rotate();
        _rotation = Timer.periodic(
          const Duration(seconds: 10),
          (_) => _rotate(),
        );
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

  void _rotate() {
    if (!mounted || _leaving) return;
    setState(
      () => _qr = jsonEncode({
        'ip': _ip,
        'puerto': LocalServerService.port,
        'ts': DateTime.now().millisecondsSinceEpoch,
      }),
    );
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
    unawaited(_server?.detenerServidor());
    _device?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final device = _device;
    final active = _allowed && _server != null && _qr.isNotEmpty;
    return Scaffold(
      backgroundColor: const Color(0xFFF6F8FA),
      appBar: AppBar(
        backgroundColor: const Color(0xFFEAFBF9),
        title: Text(
          active ? 'Checador activo' : 'Autorización de tablet',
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
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (active) ...[
                          _ConnectionIndicator(offline: device!.offline),
                          const SizedBox(height: 18),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x1418252C),
                                  blurRadius: 14,
                                  offset: Offset(0, 4),
                                ),
                              ],
                            ),
                            child: QrImageView(data: _qr, size: 230),
                          ),
                          const SizedBox(height: 16),
                          const Text(
                            'Escanea el QR para registrar tu asistencia',
                            textAlign: TextAlign.center,
                          ),
                          if (device.offline)
                            Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: Semantics(
                                liveRegion: true,
                                child: const Text(
                                  'Sin conexión al servidor. Guardando localmente.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: Color(0xFF70490E)),
                                ),
                              ),
                            ),
                        ] else ...[
                          const Icon(Icons.phonelink_lock, size: 64),
                          const SizedBox(height: 16),
                          Text(
                            _error != null
                                ? 'No se pudo habilitar el checador'
                                : device?.offline == true
                                ? 'Conecta la tablet para verificar su aprobación'
                                : 'Estado: ${device?.estado ?? 'sin registro'}',
                            style: Theme.of(context).textTheme.titleLarge,
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            'En el panel web abre Asistencias → Dispositivos móviles. '
                            'Usa este código para aprobar la tablet. Hasta entonces no se recibirán asistencias.',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 16),
                          SelectableText(
                            device?.codigo ?? '',
                            style: Theme.of(context).textTheme.headlineMedium,
                          ),
                          if (device?.venceEn != null)
                            Text('Vigencia del código: ${device!.venceEn}'),
                        ],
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
                        TextButton(
                          onPressed: _busy ? null : () => _update(),
                          child: const Text('Consultar estado'),
                        ),
                        if (active)
                          TextButton(
                            onPressed: _syncing ? null : _synchronizePending,
                            child: Text(
                              _syncing
                                  ? 'Sincronizando…'
                                  : 'Sincronizar pendientes',
                            ),
                          ),
                        if (['vencido', 'rechazado'].contains(device?.estado) ||
                            (_error != null && !active))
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

class _ConnectionIndicator extends StatelessWidget {
  const _ConnectionIndicator({required this.offline});

  final bool offline;

  @override
  Widget build(BuildContext context) {
    if (!offline) {
      return Semantics(
        image: true,
        label: 'Lista para recibir checadas',
        child: const CustomPaint(
          size: Size.square(52),
          painter: _ReadyCheckPainter(),
        ),
      );
    }
    return const DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Color(0xFFFFF2D7),
        border: Border.fromBorderSide(BorderSide(color: Color(0xFFE8C386))),
      ),
      child: SizedBox(
        width: 52,
        height: 52,
        child: Icon(Icons.wifi_off, color: Color(0xFF70490E), size: 28),
      ),
    );
  }
}

class _ReadyCheckPainter extends CustomPainter {
  const _ReadyCheckPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 52, size.height / 52);

    final check = Path()
      ..moveTo(5.5, 22)
      ..quadraticBezierTo(2, 20, 1.5, 24)
      ..quadraticBezierTo(1.2, 25.2, 2.5, 27)
      ..lineTo(19.5, 49)
      ..cubicTo(21.2, 51.4, 24.8, 51.5, 26.6, 48.5)
      ..lineTo(50.5, 6)
      ..cubicTo(52.2, 2.8, 48.6, 0, 46, 2.8)
      ..lineTo(20, 30)
      ..close();
    canvas.drawPath(
      check,
      Paint()
        ..color = const Color(0x8000DABA)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.5),
    );
    canvas.drawPath(
      check,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [Color(0xFF34F5C5), Color(0xFF009E85)],
        ).createShader(const Rect.fromLTWH(0, 0, 52, 52)),
    );

    final shine = Paint()
      ..color = const Color(0xCCDDFFF1)
      ..strokeWidth = 2.3
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(34.5, 18), const Offset(42.2, 9.8), shine);
    canvas.drawLine(const Offset(44.8, 7.1), const Offset(46.4, 5.4), shine);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ReadyCheckPainter oldDelegate) => false;
}

class _ChecadorBackground extends StatelessWidget {
  const _ChecadorBackground({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        for (final (alignment, color) in const [
          (Alignment.topLeft, Color(0x668DFFEB)),
          (Alignment.topRight, Color(0x9CA9E7FF)),
          (Alignment.bottomRight, Color(0x85D7BAFF)),
        ])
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
