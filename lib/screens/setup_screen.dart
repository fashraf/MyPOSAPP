import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../app_config.dart';
import '../shell_strings.dart';
import 'web_shell.dart';

/// First launch, or "Change server": where is this till's POS?
///
/// The address is checked before it is saved, so a typo is found here rather
/// than as a blank error page the cashier cannot get out of.
class SetupScreen extends StatefulWidget {
  const SetupScreen({super.key, this.initialUrl});

  final String? initialUrl;

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  late final TextEditingController _url = TextEditingController(
    text: widget.initialUrl ?? AppConfig.defaultServerUrl,
  );
  final TextEditingController _pin = TextEditingController();
  bool _checking = false;
  String? _error;
  String? _pinError;
  ShellStrings _s = ShellStrings.of('ar');

  @override
  void initState() {
    super.initState();
    ShellLanguage.load().then((lang) {
      if (mounted) setState(() => _s = ShellStrings.of(lang));
    });
  }

  @override
  void dispose() {
    _url.dispose();
    _pin.dispose();
    super.dispose();
  }

  /// Does the address answer at all? Any HTTP response counts — the point is
  /// to catch a wrong host or port, not to judge the page.
  Future<String?> _reachable(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 10));
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      await response.drain<void>();
      return null;
    } on HandshakeException {
      return 'The server\'s security certificate was refused. Check the address, or use http:// if the server has no certificate.';
    } on SocketException {
      return 'Nothing answered at that address. Check it, and that this device is on the right network.';
    } on TimeoutException {
      return 'The server did not answer in time.';
    } catch (error) {
      return 'Could not reach the server: $error';
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _connect() async {
    final url = ServerSettings.normalize(_url.text);
    if (url == null) {
      setState(() => _error = _s.badAddress);
      return;
    }
    final pin = _pin.text.trim();
    if (pin.isNotEmpty && (pin.length < 4 || int.tryParse(pin) == null)) {
      setState(() => _pinError = _s.pinTooShort);
      return;
    }
    setState(() => _pinError = null);

    setState(() {
      _checking = true;
      _error = null;
    });

    final problem = await _reachable(url);
    if (!mounted) return;

    if (problem != null) {
      setState(() {
        _checking = false;
        _error = problem;
      });
      return;
    }

    await ServerSettings.save(url);
    /* The PIN that will guard "Change server" from now on. */
    await AdminPin.save(pin);
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => WebShell(serverUrl: url)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Directionality(
      textDirection: _s.rtl ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      Icons.point_of_sale,
                      size: 56,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      AppConfig.appName,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _s.setupBody,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 24),
                    TextField(
                      controller: _url,
                      enabled: !_checking,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      textInputAction: TextInputAction.go,
                      onSubmitted: (_) => _connect(),
                      decoration: InputDecoration(
                        labelText: _s.serverAddress,
                        hintText: 'https://pos.example.com',
                        prefixIcon: const Icon(Icons.link),
                        errorText: _error,
                        errorMaxLines: 4,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _pin,
                      enabled: !_checking,
                      keyboardType: TextInputType.number,
                      obscureText: true,
                      decoration: InputDecoration(
                        labelText: _s.newPin,
                        helperText: _s.newPinHint,
                        helperMaxLines: 3,
                        errorText: _pinError,
                        prefixIcon: const Icon(Icons.lock_outline),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: _checking ? null : _connect,
                      icon: _checking
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.arrow_forward),
                      label: Text(_checking ? _s.checking : _s.connect),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
