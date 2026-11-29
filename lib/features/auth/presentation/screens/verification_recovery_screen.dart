import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../../state/session_store.dart';
import '../../../../core/config/env.dart';
import '../../../../data/capabilities/capabilities.dart';
import '../../controller/auth_controller.dart';

class VerificationRecoveryScreen extends StatefulWidget {
  const VerificationRecoveryScreen({super.key, this.initialEmail = '', this.registrationRequested = false, this.onDone});
  final String initialEmail;
  final bool registrationRequested;
  final VoidCallback? onDone;

  @override
  State<VerificationRecoveryScreen> createState() =>
      _VerificationRecoveryScreenState();
}

class _VerificationRecoveryScreenState
    extends State<VerificationRecoveryScreen> {
  late final _email = TextEditingController(text: widget.initialEmail);
  final _form = GlobalKey<FormState>();
  bool _requested = false;
  String? _error;
  CapabilitySnapshot? _capabilities;
  bool _checkingCapabilities = false;

  @override
  void initState() {
    super.initState();
    if (Env.publicRequested) _refreshCapabilities();
  }

  Future<void> _refreshCapabilities() async {
    if (_checkingCapabilities) return;
    setState(() { _checkingCapabilities = true; _capabilities = null; });
    final value = await CapabilityService().refresh();
    if (!mounted) return;
    setState(() { _checkingCapabilities = false; _capabilities = value; });
  }

  bool get _canRecover => !Env.publicRequested || (_capabilities?.allows('verification_resend') ?? false);


  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  Future<void> _submit(AuthController auth) async {
    if (auth.isLoading || !_canRecover) return;
    auth.clearError();
    setState(() {
      _requested = false;
      _error = null;
    });
    if (!_form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    final origin = SessionStore.instance.generation;
    final ok = await auth.requestVerificationResend(_email.text.trim());
    if (!mounted || !SessionStore.instance.isCurrent(origin)) return;
    setState(() {
      _requested = ok;
      _error = ok ? null : auth.errorMessage;
    });
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthController>();
    return Scaffold(
      appBar: AppBar(title: const Text('E-Mail bestätigen')),
      body: SafeArea(
          child: Center(
              child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Form(
              key: _form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.registrationRequested) const Text(
                      'Registrierung angefragt. Falls ein neues Konto angelegt werden konnte, '
                      'öffne die Bestätigungs-Mail. Danach kannst du dich regulär anmelden.',
                      key: ValueKey('registration-requested')),
                  const Text(
                      'Keine Mail erhalten oder Link abgelaufen? Fordere eine neue Bestätigungs-Mail an. '
                      'Öffne anschließend den neuesten Link und kehre zum Login zurück.'),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const ValueKey('verification-email'),
                    controller: _email,
                    enabled: !auth.isLoading,
                    keyboardType: TextInputType.emailAddress,
                    autocorrect: false,
                    decoration: const InputDecoration(labelText: 'E-Mail'),
                    validator: (value) => RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$')
                            .hasMatch((value ?? '').trim())
                        ? null
                        : 'Bitte eine gültige E-Mail-Adresse eingeben.',
                  ),
                  if (Env.publicRequested && !_canRecover) ...[
                    Text(SessionStore.instance.language == 'de'
                        ? 'E-Mail-Wiederherstellung ist nicht bestätigt verfügbar.'
                        : 'Email recovery is not confirmed available.'),
                    TextButton(onPressed: _checkingCapabilities ? null : _refreshCapabilities,
                        child: Text(SessionStore.instance.language == 'de' ? 'Verfügbarkeit prüfen' : 'Check availability')),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(_error!,
                        key: const ValueKey('verification-error'),
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                  ],
                  if (_requested) ...[
                    const SizedBox(height: 12),
                    const Text(
                        'Falls für diese Adresse eine Bestätigung nötig ist, wurde eine neue Mail angefordert. '
                        'Prüfe auch den Spamordner. Bereits bestätigt? Melde dich direkt an.',
                        key: ValueKey('verification-requested')),
                  ],
                  const SizedBox(height: 20),
                  FilledButton(
                    key: const ValueKey('verification-submit'),
                    onPressed: auth.isLoading || !_canRecover ? null : () => _submit(auth),
                    child: auth.isLoading
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('E-Mail erneut senden'),
                  ),
                  TextButton(
                    key: const ValueKey('verification-return'),
                    onPressed: auth.isLoading
                        ? null
                        : widget.onDone ?? () => Navigator.of(context)
                            .popUntil((route) => route.isFirst),
                    child: const Text('Zurück zum Login'),
                  ),
                ],
              )),
        ),
      ))),
    );
  }
}
