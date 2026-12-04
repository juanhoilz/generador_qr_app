import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/api_config.dart';
import 'features/auth/views/login_screen.dart';
import 'features/qr_generator/views/qr_screen.dart';
import 'features/setup/views/server_setup_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  runApp(MiGeneradorQR(preferences: prefs));
}

class MiGeneradorQR extends StatefulWidget {
  const MiGeneradorQR({super.key, required this.preferences});

  final SharedPreferences preferences;

  @override
  State<MiGeneradorQR> createState() => _MiGeneradorQRState();
}

class _MiGeneradorQRState extends State<MiGeneradorQR> {
  late bool _serverConfigured;
  late final bool _hasToken;

  @override
  void initState() {
    super.initState();
    final prefs = widget.preferences;
    _serverConfigured = ApiConfig.restore(prefs);
    _hasToken =
        _serverConfigured &&
        prefs.getString('access_token') != null &&
        prefs.getString('session_api') == ApiConfig.baseUrl &&
        prefs.getString('device_owner') != null;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Generador QR',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF1E293B), // Tono oscuro minimalista
          surface: const Color(0xFFF8FAFC),
        ),
        useMaterial3: true,
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          filled: true,
          fillColor: Colors.white,
        ),
      ),
      home: _serverConfigured
          ? (_hasToken ? const QrScreen() : const LoginScreen())
          : ServerSetupScreen(
              preferences: widget.preferences,
              onConfigured: () => setState(() => _serverConfigured = true),
            ),
    );
  }
}
