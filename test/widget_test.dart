import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:generador_qr_app/core/api_config.dart';
import 'package:generador_qr_app/features/auth/styles/login_colors.dart';
import 'package:generador_qr_app/features/device/device_registration.dart';
import 'package:generador_qr_app/features/qr_generator/views/qr_screen.dart';
import 'package:generador_qr_app/main.dart';
import 'package:generador_qr_app/features/auth/views/login_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const server = 'https://controldeasistenciastec.com/cdvictoria/web/api';

  setUp(() async {
    SharedPreferences.setMockInitialValues({'configured_api_url': server});
    ApiConfig.restore(await SharedPreferences.getInstance());
  });

  testWidgets('Muestra el acceso administrativo sin sesión', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(MiGeneradorQR(preferences: prefs));
    expect(find.text('Acceso Administrativo'), findsOneWidget);
    expect(find.text('Continuar'), findsOneWidget);
    expect(find.byIcon(Icons.logout), findsNothing);
  });

  testWidgets('Distingue estados de autorización y renueva', (tester) async {
    const uuid = 'tablet-de-prueba';
    const code = 'QR123456';
    SharedPreferences.setMockInitialValues({
      'device_uuid': uuid,
      'device_code': code,
      'device_owner': 'dueño-de-la-tablet',
      'access_token': 'sesión-de-la-tablet',
      'session_api': ApiConfig.baseUrl,
      'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    const clock = MethodChannel('generador_qr_app/clock');
    messenger.setMockMethodCallHandler(clock, (_) async => [-1, 0]);
    addTearDown(() => messenger.setMockMethodCallHandler(clock, null));
    messenger.setMockMethodCallHandler(
      DeviceRegistration.channel,
      (_) async => {'modelo': 'Tablet de prueba'},
    );
    tester.view.physicalSize = const Size(320, 460);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() {
      messenger.setMockMethodCallHandler(DeviceRegistration.channel, null);
      SharedPreferences.setMockInitialValues({});
    });

    var status = 'pendiente';
    String? motivo;
    String? newCode;
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2)),
              child: child!,
            ),
            home: const QrScreen(),
          ),
        );
        await tester.pumpAndSettle();

        final notice = find.text('Dispositivo deshabilitado');
        final validity = find.text(
          'Vigencia del código\n3 de diciembre de 2026, 4:58 p. m.',
        );
        final approvalCode = find.widgetWithText(SelectableText, code);
        expect(find.text('Estado: pendiente'), findsOneWidget);
        expect(approvalCode, findsOneWidget);
        expect(validity, findsOneWidget);
        expect(notice, findsNothing);
        expect(find.widgetWithText(TextButton, 'Soporte'), findsNothing);
        expect(find.byType(FilledButton), findsNothing);
        final logout = find.widgetWithText(TextButton, 'Cerrar sesión');
        await tester.ensureVisible(logout);
        await tester.pumpAndSettle();
        expect(logout.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);

        status = 'aprobado';
        await tester.pump(const Duration(seconds: 15));
        await tester.pumpAndSettle();
        expect(notice, findsOneWidget);
        expect(find.text(code), findsNothing);
        expect(validity, findsNothing);
        expect(find.widgetWithText(TextButton, 'Soporte'), findsOneWidget);
        final logo = tester.widget<Image>(find.byType(Image));
        expect(logo.fit, BoxFit.contain);
        expect(
          (logo.image as AssetImage).assetName,
          'assets/images/iconoqrasistra.png',
        );
        final instruction = find.text(
          'Contacta a soporte para solicitar la reactivación.',
        );
        await tester.ensureVisible(instruction);
        await tester.pumpAndSettle();
        expect(instruction.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);

        status = 'vencido';
        await tester.pump(const Duration(seconds: 15));
        await tester.pumpAndSettle();
        expect(notice, findsNothing);
        expect(find.text(code), findsNothing);
        expect(
          find.text('Generar nuevo código y solicitar aprobación'),
          findsOneWidget,
        );
        final deleted = find.textContaining('Estado: Eliminado de el sistema');
        expect(deleted, findsNothing);

        motivo = 'dispositivo_eliminado';
        await tester.pump(const Duration(seconds: 15));
        await tester.pumpAndSettle();
        expect(deleted, findsOneWidget);
        expect(find.widgetWithText(TextButton, 'Soporte'), findsOneWidget);
        expect(find.text('Estado: vencido'), findsNothing);
        expect(find.text(code), findsNothing);
        final renew = find.widgetWithText(
          FilledButton,
          'Generar nuevo código y solicitar aprobación',
        );
        await tester.ensureVisible(renew);
        await tester.tap(renew);
        await tester.pumpAndSettle();
        expect(newCode, matches(RegExp(r'^[A-Z0-9]{8}$')));
        expect(newCode, isNot(code));
        expect(find.text(newCode!), findsOneWidget);
        expect(deleted, findsNothing);

        final previousCode = newCode;
        status = 'rechazado';
        await tester.pump(const Duration(seconds: 15));
        await tester.pumpAndSettle();
        final rejected = find.text('Estado: rechazado');
        expect(rejected, findsOneWidget);
        expect(find.widgetWithText(TextButton, 'Soporte'), findsNothing);
        expect(
          find.widgetWithText(TextButton, 'Cerrar sesión'),
          findsOneWidget,
        );
        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          LoginColors.background,
        );
        expect(
          tester
              .widget<FilledButton>(renew)
              .style
              ?.backgroundColor
              ?.resolve({}),
          LoginColors.primary,
        );
        await tester.ensureVisible(renew);
        await tester.tap(renew);
        await tester.pumpAndSettle();
        expect(newCode, isNot(previousCode));
        expect(find.text(newCode!), findsOneWidget);
        expect(rejected, findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      () => MockClient((request) async {
        if (request.method == 'POST') {
          expect(
            request.url.path,
            endsWith('/dispositivos-moviles/solicitudes'),
          );
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['uuid'], uuid);
          newCode = body['codigo'] as String;
          status = 'pendiente';
          motivo = null;
          return http.Response(
            jsonEncode({'uuid': uuid, 'estado': status, 'autorizado': false}),
            201,
          );
        }
        expect(request.url.path, endsWith('/dispositivos-moviles/estado'));
        expect(request.url.queryParameters['uuid'], uuid);
        return http.Response(
          jsonEncode({
            'uuid': uuid,
            'estado': status,
            'autorizado': false,
            'vence_en': '2026-12-03T16:58:58-06:00',
            'motivo': ?motivo,
          }),
          200,
        );
      }),
    );
  });

  testWidgets('Soporte exige validar de nuevo a un administrador', (
    tester,
  ) async {
    const uuid = 'identificador-de-prueba';
    const model = 'Tablet de prueba';
    const email = 'admin@example.com';
    const password = 'contraseña de prueba';
    SharedPreferences.setMockInitialValues({
      'device_uuid': uuid,
      'device_owner': 'dueño-de-la-tablet',
      'access_token': 'sesión-de-la-tablet',
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    const clock = MethodChannel('generador_qr_app/clock');
    messenger.setMockMethodCallHandler(clock, (_) async => [-1, 0]);
    addTearDown(() => messenger.setMockMethodCallHandler(clock, null));
    messenger.setMockMethodCallHandler(
      DeviceRegistration.channel,
      (_) async => {'modelo': model},
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(DeviceRegistration.channel, null);
      SharedPreferences.setMockInitialValues({});
    });
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var online = false;
    var credentialsValid = false;
    var role = 'empleado';
    var roleRequests = 0;
    await http.runWithClient(
      () async {
        await tester.pumpWidget(const MaterialApp(home: QrScreen()));
        await tester.pumpAndSettle();
        final support = find.widgetWithText(TextButton, 'Soporte');
        await tester.tap(support);
        await tester.pumpAndSettle();
        expect(find.text('Acceso a Soporte'), findsOneWidget);
        expect(find.text(model), findsNothing);
        expect(find.text(uuid), findsNothing);

        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(0), email);
        await tester.enterText(fields.at(1), password);
        Future<void> submit() async {
          final button = find.widgetWithText(FilledButton, 'Continuar');
          await tester.ensureVisible(button);
          await tester.tap(button);
          await tester.pumpAndSettle();
        }

        await submit();
        expect(find.textContaining('No se pudo conectar'), findsOneWidget);
        expect(find.text(uuid), findsNothing);
        expect(roleRequests, 0);

        online = true;
        await submit();
        expect(
          find.textContaining('Verifica tus credenciales'),
          findsOneWidget,
        );
        expect(find.text(uuid), findsNothing);
        expect(roleRequests, 0);

        credentialsValid = true;
        await submit();
        expect(
          find.textContaining('Solo una cuenta de administrador'),
          findsOneWidget,
        );
        expect(find.text(uuid), findsNothing);
        expect(roleRequests, 1);

        role = 'administrador';
        await submit();
        expect(roleRequests, 2);
        expect(find.text('IP de la red local'), findsOneWidget);
        expect(find.text('8080'), findsOneWidget);
        expect(find.text(model), findsOneWidget);
        expect(find.text(uuid), findsOneWidget);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('access_token'), 'sesión-de-la-tablet');
        expect(prefs.getString('device_owner'), 'dueño-de-la-tablet');

        await tester.tap(find.widgetWithText(TextButton, 'Cerrar'));
        await tester.pumpAndSettle();
        await tester.tap(support);
        await tester.pumpAndSettle();
        expect(find.text('Acceso a Soporte'), findsOneWidget);
        expect(find.text(uuid), findsNothing);
        expect(
          tester.widget<TextFormField>(fields.at(1)).controller!.text,
          isEmpty,
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
      () => MockClient((request) async {
        if (request.url.path.endsWith('/users/authentication')) {
          expect(request.method, 'POST');
          expect(jsonDecode(request.body), {
            'email': email,
            'password': password,
          });
          if (!online) throw http.ClientException('Sin red');
          if (!credentialsValid) return http.Response('{}', 401);
          return http.Response('{"access_token":"token-temporal"}', 200);
        }
        expect(request.url.path, endsWith('/users/self-info'));
        expect(request.headers['Authorization'], 'Bearer token-temporal');
        roleRequests++;
        return http.Response(
          jsonEncode({'id': 5, 'personal_id': 12, 'role': role}),
          200,
        );
      }),
    );
  });

  for (final size in [
    const Size(320, 568),
    const Size(430, 932),
    const Size(768, 1024),
  ]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('Acceso desplazable: $size, texto $scale y teclado', (
        tester,
      ) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetViewInsets);
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: const LoginScreen(),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final logo = tester.widget<Image>(find.byType(Image));
        expect(logo.fit, BoxFit.contain);
        await tester.enterText(
          find.byType(TextField).first,
          'admin@example.com',
        );
        await tester.enterText(find.byType(TextField).last, 'contraseña');
        tester.view.viewInsets = const FakeViewPadding(bottom: 280);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byTooltip('Mostrar contraseña'));
        await tester.tap(find.byTooltip('Mostrar contraseña'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(find.byType(TextField).last).obscureText,
          isFalse,
        );
        expect(find.text('Correo electrónico'), findsOneWidget);
        expect(find.text('Contraseña'), findsOneWidget);
        await tester.ensureVisible(find.byType(ElevatedButton));
        await tester.pumpAndSettle();
        expect(find.byType(ElevatedButton).hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
