import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../app_config.dart';
import '../bridge/native_bridge.dart';
import '../gateway/local_gateway.dart';
import '../shell_strings.dart';
import 'setup_screen.dart';

/// The till: the POSFO web app, full screen.
///
/// Everything the cashier sees is the web app. This shell adds only what a web
/// page cannot do for itself on a phone — printing, sharing files, the
/// hardware back button, opening phone and WhatsApp links — and a clear page
/// when the server cannot be reached, instead of the WebView's own error.
class WebShell extends StatefulWidget {
  const WebShell({super.key, required this.serverUrl});

  final String serverUrl;

  @override
  State<WebShell> createState() => _WebShellState();
}

class _WebShellState extends State<WebShell> {
  late final WebViewController _controller;
  late final NativeBridge _bridge;
  late final Uri _server = Uri.parse(widget.serverUrl);

  /// What the WebView opens: the till through the on-phone gateway, so it
  /// starts offline too (see LocalGateway). The server itself if the gateway
  /// could not start.
  late Uri _home = _server;

  int _progress = 0;
  String? _error;

  /// The language of this shell's own screens (the offline page, the PIN).
  String _lang = 'ar';

  /// The web app is cached on this phone by its service worker (it said so
  /// through the bridge), so a failed load is retried quietly first.
  bool _shellCached = false;

  /// Quiet retries left for the current load before the offline page shows.
  int _quietRetries = 0;

  /// The WebView's Chrome version when it is too old to run the till.
  int? _outdatedWebView;

  /// The oldest WebView the web app runs on: its build targets Chrome 87.
  static const _minWebView = 87;

  @override
  void initState() {
    super.initState();

    _bridge = NativeBridge(
      reply: (script) => _controller.runJavaScript(script),
      /* The web app's own "change server" goes through the PIN too. */
      onOpenSettings: _askPinThenChangeServer,
      onShellCached: () => _shellCached = true,
    );

    final PlatformWebViewControllerCreationParams params;
    if (WebViewPlatform.instance is WebKitWebViewPlatform) {
      params = WebKitWebViewControllerCreationParams(
        /* Video and audio (a beep on scan) play without a tap first. */
        allowsInlineMediaPlayback: true,
        mediaTypesRequiringUserAction: const <PlaybackMediaTypes>{},
      );
    } else {
      params = const PlatformWebViewControllerCreationParams();
    }

    _controller = WebViewController.fromPlatformCreationParams(params)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.white)
      ..addJavaScriptChannel(
        AppConfig.bridgeName,
        onMessageReceived: (m) => _bridge.handle(m.message),
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (value) => setState(() => _progress = value),
          onPageStarted: (_) => setState(() => _error = null),
          onPageFinished: (_) {
            if (_error == null) _quietRetries = _shellCached ? 2 : 0;
          },
          onWebResourceError: (error) {
            /* A failed image or API call is the web app's to handle; only a
             page that could not load at all replaces the screen. */
            if (!(error.isForMainFrame ?? true)) return;

            /* With the till cached on the phone, its service worker answers
             even offline; a main-frame failure then is a WebView hiccup (the
             worker was still starting), not a missing app. Reload quietly
             rather than put up the offline page over a till that works (QA
             N17d). */
            if (_shellCached && _quietRetries > 0) {
              _quietRetries--;
              Future<void>.delayed(const Duration(milliseconds: 400), () {
                if (mounted) _controller.loadRequest(_home);
              });
              return;
            }
            ShellLanguage.load().then((lang) {
              if (mounted) setState(() => _lang = lang);
            });
            setState(() => _error = error.description);
          },
          onNavigationRequest: _onNavigation,
        ),
      );

    final platform = _controller.platform;
    if (platform is AndroidWebViewController) {
      AndroidWebViewController.enableDebugging(kDebugMode);
      platform.setMediaPlaybackRequiresUserGesture(false);
    }
    if (platform is WebKitWebViewController) {
      platform.setAllowsBackForwardNavigationGestures(true);
      platform.setInspectable(kDebugMode);
    }

    _start();
  }

  Future<void> _start() async {
    _lang = await ShellLanguage.load();
    _shellCached = await ShellCache.load();
    _quietRetries = _shellCached ? 2 : 0;

    /* Marked, so the web app can tell it is inside the app as well as by the
       bridge object. */
    final agent = await _controller.getUserAgent();

    /* A WebView older than the web app's target cannot parse it and shows a
       blank page (WebView 62 on a SUNMI V2 with Android 7). Say what to do
       instead of loading something that cannot work. */
    final version = int.tryParse(
      RegExp(r'Chrome/(\d+)').firstMatch(agent ?? '')?.group(1) ?? '',
    );
    if (version != null && version < _minWebView) {
      if (mounted) setState(() => _outdatedWebView = version);
      return;
    }

    await _controller.setUserAgent(
      '${agent ?? ''} ${AppConfig.userAgentSuffix}'.trim(),
    );
    try {
      _home = (await LocalGateway.start(_server)).local;
    } catch (error) {
      debugPrint('Local gateway did not start: $error');
    }
    await _controller.loadRequest(_home);
  }

  /// The POS stays in the app; anything else goes to the phone's own handler.
  Future<NavigationDecision> _onNavigation(NavigationRequest request) async {
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.prevent;

    final isWeb = uri.scheme == 'http' || uri.scheme == 'https';
    bool same(Uri other) => uri.host == other.host && uri.port == other.port;
    final isOurs = isWeb && (same(_home) || same(_server));
    if (isOurs ||
        uri.scheme == 'about' ||
        uri.scheme == 'data' ||
        uri.scheme == 'blob') {
      return NavigationDecision.navigate;
    }

    /* tel:, mailto:, whatsapp:, maps, and links to other sites. */
    if (request.isMainFrame) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    return NavigationDecision.prevent;
  }

  /// Android's back button walks the web app's history first; only at its
  /// start does it leave the app.
  Future<void> _onBack() async {
    if (await _controller.canGoBack()) {
      await _controller.goBack();
    } else {
      await SystemNavigator.pop();
    }
  }

  void _retry() {
    _quietRetries = _shellCached ? 2 : 0;
    setState(() => _error = null);
    _controller.reload();
  }

  /// "Change server" is for whoever installs the till, not the cashier: it
  /// asks for the admin PIN first (set on the setup screen; AppConfig.
  /// defaultAdminPin until then). A cashier who could repoint the till could
  /// send the day's sales somewhere else.
  Future<void> _askPinThenChangeServer() async {
    final strings = ShellStrings.of(_lang);
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _PinDialog(strings: strings),
    );
    if (ok == true && mounted) _changeServer();
  }

  void _changeServer() {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => SetupScreen(initialUrl: widget.serverUrl),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onBack();
      },
      child: Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Stack(
            children: [
              WebViewWidget(controller: _controller),
              if (_outdatedWebView != null)
                _OutdatedWebView(
                  version: _outdatedWebView!,
                  minimum: _minWebView,
                ),
              if (_progress < 100 && _error == null && _outdatedWebView == null)
                LinearProgressIndicator(value: _progress / 100, minHeight: 3),
              if (_error != null)
                _OfflineView(
                  strings: ShellStrings.of(_lang),
                  serverUrl: widget.serverUrl,
                  detail: _error!,
                  onRetry: _retry,
                  onAdmin: _askPinThenChangeServer,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shown instead of the WebView's own error page, which names an error code
/// and offers no way forward.
///
/// In the till's language (QA N17c). "Change server" is not a button here:
/// it sits behind a long press on the icon and the admin PIN, so a cashier
/// facing a dead connection can only try again.
class _OfflineView extends StatelessWidget {
  const _OfflineView({
    required this.strings,
    required this.serverUrl,
    required this.detail,
    required this.onRetry,
    required this.onAdmin,
  });

  final ShellStrings strings;
  final String serverUrl;
  final String detail;
  final VoidCallback onRetry;
  final VoidCallback onAdmin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Directionality(
      textDirection: strings.rtl ? TextDirection.rtl : TextDirection.ltr,
      child: ColoredBox(
        color: theme.colorScheme.surface,
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GestureDetector(
                    onLongPress: onAdmin,
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Icon(
                        Icons.cloud_off,
                        size: 56,
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    strings.offlineTitle,
                    style: theme.textTheme.titleLarge,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    strings.offlineBody,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '$serverUrl\n$detail',
                    textAlign: TextAlign.center,
                    textDirection: TextDirection.ltr,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    onPressed: onRetry,
                    icon: const Icon(Icons.refresh),
                    label: Text(strings.tryAgain),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    strings.adminHint,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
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

/// Asks for the admin PIN; pops true when it is right.
class _PinDialog extends StatefulWidget {
  const _PinDialog({required this.strings});

  final ShellStrings strings;

  @override
  State<_PinDialog> createState() => _PinDialogState();
}

class _PinDialogState extends State<_PinDialog> {
  final _pin = TextEditingController();
  String? _error;
  bool _checking = false;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() => _checking = true);
    final ok = await AdminPin.check(_pin.text);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _checking = false;
        _error = widget.strings.pinWrong;
        _pin.clear();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return Directionality(
      textDirection: s.rtl ? TextDirection.rtl : TextDirection.ltr,
      child: AlertDialog(
        title: Text(s.pinTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(s.pinBody),
            const SizedBox(height: 12),
            TextField(
              controller: _pin,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              textDirection: TextDirection.ltr,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                errorText: _error,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: _checking ? null : _submit,
            child: Text(s.changeServer),
          ),
        ],
      ),
    );
  }
}

/// The device's Android System WebView is too old to run the till.
class _OutdatedWebView extends StatelessWidget {
  const _OutdatedWebView({required this.version, required this.minimum});

  final int version;
  final int minimum;

  Future<void> _openStore() async {
    const package = 'com.google.android.webview';
    final market = Uri.parse('market://details?id=$package');
    if (!await launchUrl(market, mode: LaunchMode.externalApplication)) {
      await launchUrl(
        Uri.parse('https://play.google.com/store/apps/details?id=$package'),
        mode: LaunchMode.externalApplication,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.system_update,
                  size: 56,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(height: 16),
                Text(
                  'This device needs an update',
                  style: theme.textTheme.titleLarge,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  'The POS needs Android System WebView $minimum or newer. This device has version $version. '
                  'Update it from Google Play, then open the app again.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  'يحتاج هذا الجهاز إلى تحديث Android System WebView من متجر Google Play، ثم أعد فتح التطبيق.',
                  textAlign: TextAlign.center,
                  textDirection: TextDirection.rtl,
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _openStore,
                  icon: const Icon(Icons.shop),
                  label: const Text('Update in Google Play'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
