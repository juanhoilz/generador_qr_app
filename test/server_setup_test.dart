import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:generador_qr_app/core/api_config.dart';
import 'package:generador_qr_app/features/auth/views/login_screen.dart';
import 'package:generador_qr_app/main.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';

class CameraWithoutPermission extends MobileScannerPlatform {
  @override
  Stream<BarcodeCapture?> get barcodesStream => const Stream.empty();

  @override
  Stream<TorchState> get torchStateStream => const Stream.empty();

  @override
  Stream<double> get zoomScaleStateStream => const Stream.empty();

  @override
  Future<MobileScannerViewAttributes> start(StartOptions options) async {
    throw const MobileScannerException(
      errorCode: MobileScannerErrorCode.permissionDenied,
    );
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  const origin = 'https://controldeasistenciastec.com';
  const server = '$origin/cdvictoria/web/api';
  const initialServer = '$origin/altamira/web/api';
  // const localServer = 'http://192.168.1.16/horaexactaapp/web/api';

  test('acepta las sedes HTTPS de Asistra', () {
    expect(ApiConfig.parseServerUrl(' $server/ '), server);
    // expect(ApiConfig.parseServerUrl(' $localServer/ '), localServer);
    for (final invalid in [
      'http://controldeasistenciastec.com/cdvictoria/web/api',
      // 'http://192.168.1.17/horaexactaapp/web/api',
      // 'http://192.168.1.16/otro/web/api',
      // '$localServer?modo=prueba',
      '$origin/cdvictoria',
      '$origin/cdvictoria/web/api?modo=prueba',
      '$origin/cdvictoria/web/api#fragmento',
      '$origin/altamira/../cdvictoria/web/api',
      'https://controldeasistenciastec.com.example.org/cdvictoria/web/api',
      'https://controldeasistenciastec.com@other.test/cdvictoria/web/api',
    ]) {
      expect(ApiConfig.parseServerUrl(invalid), isNull, reason: invalid);
    }
  });

  testWidgets(
    'escanea el QR de sede antes del login y recupera la URL al reiniciar',
    (tester) async {
      final platform = MobileScannerPlatform.instance;
      MobileScannerPlatform.instance = CameraWithoutPermission();
      addTearDown(() => MobileScannerPlatform.instance = platform);

      SharedPreferences.setMockInitialValues({
        'access_token': 'token-de-otra-sede',
        'device_owner': '7|22',
        'session_api': server,
      });
      final preferences = await SharedPreferences.getInstance();
      await tester.pumpWidget(MiGeneradorQR(preferences: preferences));
      await tester.pumpAndSettle();

      expect(find.text('Escanear QR de configuración'), findsOneWidget);
      expect(find.byType(LoginScreen), findsNothing);
      expect(
        find.text('Habilita el permiso de cámara en los ajustes.'),
        findsOneWidget,
      );

      final scanner = tester.widget<MobileScanner>(find.byType(MobileScanner));
      scanner.onDetect!(
        const BarcodeCapture(
          barcodes: [
            Barcode(
              format: BarcodeFormat.qrCode,
              rawValue: '$origin/cdvictoria',
            ),
          ],
        ),
      );
      await tester.pump();
      expect(find.textContaining('URL completa'), findsOneWidget);
      expect(preferences.getString('configured_api_url'), isNull);

      scanner.onDetect!(
        const BarcodeCapture(
          barcodes: [
            Barcode(format: BarcodeFormat.qrCode, rawValue: '$initialServer/'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Nombre de la empresa: altamira'), findsOneWidget);
      expect(find.text(initialServer), findsNothing);
      expect(find.byType(LoginScreen), findsNothing);

      await tester.tap(find.text('Continuar al inicio de sesión'));
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(preferences.getString('configured_api_url'), initialServer);
      expect(
        ApiConfig.endpoint('users/authentication').toString(),
        '$initialServer/users/authentication',
      );

      await tester.pumpWidget(const SizedBox());
      await preferences.reload();
      await tester.pumpWidget(MiGeneradorQR(preferences: preferences));
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byType(MobileScanner), findsNothing);
      expect(find.text('Sede actual: altamira'), findsOneWidget);

      final changeSite = find.text('Cambiar sede');
      await tester.ensureVisible(changeSite);
      await tester.tap(changeSite);
      await tester.pumpAndSettle();
      final newScanner = tester.widget<MobileScanner>(
        find.byType(MobileScanner),
      );
      newScanner.onDetect!(
        const BarcodeCapture(
          barcodes: [Barcode(format: BarcodeFormat.qrCode, rawValue: server)],
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Nombre de la empresa: Ciudad Victoria'),
        findsOneWidget,
      );
      expect(find.text(server), findsNothing);
      expect(ApiConfig.baseUrl, initialServer);

      await tester.tap(find.text('Continuar al inicio de sesión'));
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(ApiConfig.baseUrl, server);
      expect(find.text('Sede actual: Ciudad Victoria'), findsOneWidget);
      expect(preferences.getString('configured_api_url'), server);
    },
  );
}
