import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../admin_authentication.dart';
import '../styles/login_colors.dart';

class SupportLoginDialog extends StatefulWidget {
  const SupportLoginDialog({super.key});

  @override
  State<SupportLoginDialog> createState() => _SupportLoginDialogState();
}

class _SupportLoginDialogState extends State<SupportLoginDialog> {
  final _form = GlobalKey<FormState>();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _client = http.Client();
  bool _validating = false;
  bool _passwordVisible = false;
  String? _error;

  Future<void> _submit() async {
    if (_validating || !_form.currentState!.validate()) return;
    setState(() {
      _validating = true;
      _error = null;
    });
    try {
      await confirmAdministrator(
        _client,
        email: _email.text,
        password: _password.text,
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      Navigator.pop(context, true);
    } on AdminAuthenticationException catch (error) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      setState(() {
        _error = error.message;
        _validating = false;
      });
    }
  }

  @override
  void dispose() {
    _client.close();
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  InputDecoration _field(String label, IconData icon) {
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: color),
    );
    return InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(color: LoginColors.secondary),
      floatingLabelBehavior: FloatingLabelBehavior.always,
      prefixIcon: Icon(icon, color: LoginColors.secondary),
      filled: true,
      fillColor: LoginColors.field,
      border: border(LoginColors.border),
      enabledBorder: border(LoginColors.border),
      focusedBorder: border(LoginColors.primary),
      errorBorder: border(LoginColors.error),
      focusedErrorBorder: border(LoginColors.error),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: LoginColors.background,
      surfaceTintColor: Colors.transparent,
      scrollable: true,
      title: const Column(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: LoginColors.turquoise,
              borderRadius: BorderRadius.all(Radius.circular(14)),
            ),
            child: Padding(
              padding: EdgeInsets.all(10),
              child: Icon(Icons.lock_outline, color: LoginColors.primary),
            ),
          ),
          SizedBox(height: 10),
          Text(
            'Acceso a Soporte',
            textAlign: TextAlign.center,
            style: TextStyle(color: LoginColors.text),
          ),
        ],
      ),
      content: SizedBox(
        width: 315,
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Confirma tus credenciales de administrador para ver los datos de la estación.',
                textAlign: TextAlign.center,
                style: TextStyle(color: LoginColors.secondary),
              ),
              const SizedBox(height: 20),
              TextFormField(
                controller: _email,
                enabled: !_validating,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                autocorrect: false,
                decoration: _field('Correo electrónico', Icons.mail_outline),
                validator: (value) => (value ?? '').trim().isEmpty
                    ? 'Ingresa tu correo electrónico.'
                    : null,
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _password,
                enabled: !_validating,
                obscureText: !_passwordVisible,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                decoration: _field('Contraseña', Icons.lock_outline).copyWith(
                  suffixIcon: IconButton(
                    color: LoginColors.secondary,
                    tooltip: _passwordVisible
                        ? 'Ocultar contraseña'
                        : 'Mostrar contraseña',
                    icon: Icon(
                      _passwordVisible
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                    onPressed: _validating
                        ? null
                        : () => setState(() {
                            _passwordVisible = !_passwordVisible;
                          }),
                  ),
                ),
                validator: (value) =>
                    (value ?? '').isEmpty ? 'Ingresa tu contraseña.' : null,
                onFieldSubmitted: (_) => _submit(),
              ),
              if (_error case final message?) ...[
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    message,
                    style: const TextStyle(color: LoginColors.error),
                  ),
                ),
              ],
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _validating ? null : _submit,
                style: FilledButton.styleFrom(
                  backgroundColor: LoginColors.primary,
                  foregroundColor: LoginColors.onPrimary,
                  minimumSize: const Size.fromHeight(48),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: Text(_validating ? 'Verificando…' : 'Continuar'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                style: TextButton.styleFrom(
                  foregroundColor: LoginColors.primary,
                ),
                child: const Text('Cancelar'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
