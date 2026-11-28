import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Build-time defaults, set with --dart-define:
///
///   flutter build apk --dart-define=POS_URL=https://pos.example.com
///
/// POS_URL pre-fills the server address, so a build made for one client opens
/// straight into its till. Left empty, the app asks on first launch.
class AppConfig {
  static const String defaultServerUrl = String.fromEnvironment('POS_URL');
  static const String appName = String.fromEnvironment(
    'APP_NAME',
    defaultValue: 'Nazad POS',
  );

  /// Added to the WebView's user agent, so the web app can tell it is
  /// running inside this shell (it also checks for the bridge object).
  static const String userAgentSuffix = 'NazadPOSApp/1.0';

  /// The JavaScript channel the web app talks to.
  static const String bridgeName = 'PosAppBridge';

  /// The admin PIN a till starts with when none was chosen at setup. Set a
  /// different one per client with --dart-define=ADMIN_PIN=…, or type one on
  /// the setup screen (which is what every installer should do).
  static const String defaultAdminPin = String.fromEnvironment(
    'ADMIN_PIN',
    defaultValue: '0000',
  );
}

/// The phone's secure store: the Android Keystore, or the iOS Keychain.
///
/// The web app's refresh token lives in the WebView's sessionStorage, which
/// Android empties every time the app is closed — so every restart was a
/// sign-in (QA N05). The page now hands the token to the app as well, and the
/// app keeps it here, encrypted by the device, until the page asks for it
/// back on the next start.
class DeviceVault {
  static const _storage = FlutterSecureStorage();

  /// Only these names can be read or written from the page. The bridge is
  /// reachable by any script in the WebView, so it is not a general store.
  static const pageKeys = {'nazad.refresh'};

  static Future<String?> read(String key) async {
    try {
      return await _storage.read(key: key);
    } catch (_) {
      /* A keystore that lost its key (restored backup, OS update) reads as
         empty: the cashier signs in once more, nothing worse. */
      return null;
    }
  }

  static Future<void> write(String key, String? value) async {
    if (value == null || value.isEmpty) {
      await _storage.delete(key: key);
    } else {
      await _storage.write(key: key, value: value);
    }
  }
}

/// The PIN that guards "Change server", so a cashier cannot point the till at
/// another address. Chosen on the setup screen; [AppConfig.defaultAdminPin]
/// until then.
class AdminPin {
  static const _key = 'admin_pin';

  static Future<bool> check(String entered) async {
    final saved = await DeviceVault.read(_key);
    final pin = (saved == null || saved.isEmpty)
        ? AppConfig.defaultAdminPin
        : saved;
    return entered.trim() == pin;
  }

  /// Blank keeps the current one.
  static Future<void> save(String pin) async {
    final value = pin.trim();
    if (value.isEmpty) return;
    await DeviceVault.write(_key, value);
  }
}

/// The language of the app's own screens (offline, setup): the one the web app
/// last chose, else the phone's, Arabic unless the phone is in English.
class ShellLanguage {
  static const _key = 'app_language';

  static Future<String> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_key);
    if (saved == 'ar' || saved == 'en') return saved!;
    return PlatformDispatcher.instance.locale.languageCode == 'en'
        ? 'en'
        : 'ar';
  }

  static Future<void> save(String lang) async {
    if (lang != 'ar' && lang != 'en') return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, lang);
  }
}

/// Whether the web app has told us its pages are cached on this phone (its
/// service worker is installed), so a failed load is worth a quiet retry.
class ShellCache {
  static const _key = 'shell_cached';

  static Future<bool> load() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_key) ?? false;
  }

  static Future<void> save(bool cached) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key, cached);
  }
}

/// The server this device opens. Kept on the device, not in the build, so one
/// app serves every deployment and a till can be moved to another server
/// without reinstalling.
class ServerSettings {
  static const _key = 'server_url';

  static Future<String?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_key);
    if (saved != null && saved.isNotEmpty) return saved;
    return AppConfig.defaultServerUrl.isEmpty
        ? null
        : AppConfig.defaultServerUrl;
  }

  static Future<void> save(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, url);
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }

  /// "pos.example.com" → "https://pos.example.com"; trailing slash removed.
  /// Null when it cannot be a web address at all.
  static String? normalize(String input) {
    var value = input.trim();
    if (value.isEmpty) return null;
    if (!value.contains('://')) value = 'https://$value';
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    return uri.toString().replaceFirst(RegExp(r'/+$'), '');
  }
}
