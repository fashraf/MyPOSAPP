import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'app_config.dart';
import 'screens/setup_screen.dart';
import 'screens/web_shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  /* A till is left on the counter all day; a screen that dims mid-sale is a
     cashier tapping it awake while the customer waits. */
  await WakelockPlus.enable();

  runApp(const PosApp());
}

class PosApp extends StatelessWidget {
  const PosApp({super.key});

  /// The web app's own green, so the shell and the till look like one product.
  static const brand = Color(0xFF14594A);

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppConfig.appName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: brand),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: brand,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const StartScreen(),
    );
  }
}

/// Opens the till if a server is set, the setup screen otherwise.
class StartScreen extends StatefulWidget {
  const StartScreen({super.key});

  @override
  State<StartScreen> createState() => _StartScreenState();
}

class _StartScreenState extends State<StartScreen> {
  late final Future<String?> _server = ServerSettings.load();

  @override
  void initState() {
    super.initState();
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.dark);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      future: _server,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        final url = snapshot.data;
        return url == null ? const SetupScreen() : WebShell(serverUrl: url);
      },
    );
  }
}
