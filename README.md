# POSAPP — Nazad POS for Android and iOS

A Flutter app that opens the POSFO web app full screen in a WebView. The till is still the web app. This shell only adds the things a web page can't do on a phone:

| | |
|---|---|
| **Server address** | Asked for on first launch, checked before it is saved, and kept on the device. You can change it from the "Cannot reach the POS" screen. |
| **Printing** | A WebView can't run `window.print()`. POSFO detects the app and sends the drawn receipt here. The app passes it to the system print dialog (AirPrint on iOS, the Android print service) at 58mm, 80mm or A4. |
| **CSV exports** | A WebView can't download files. The app saves the file and opens the share sheet. |
| **Back button** | On Android it goes back through the web app's history, and only leaves the app from the first page. |
| **Links** | Phone, mail, WhatsApp and other websites open in their own apps. The POS server stays inside. |
| **Offline (1.0.5+)** | The WebView opens the till through a small gateway inside the app (`http://127.0.0.1:47231`, `lib/gateway/local_gateway.dart`), which forwards everything to the server. Along the way it keeps the web app's own files on the phone: the page (network first) and every built file under `/assets/` (fetched in full after each deploy). So the till opens and sells with no internet, and queued orders sync when the server answers again. The API is never cached; with no server, a request fails at once as a network error, so the till queues the order instead of waiting. The page's own service worker could not do this, because browsers allow one only on https or localhost. The "Cannot reach the POS" page is now shown only on a phone that has never opened the till online. |
| **Screen** | Kept awake while the app is open. |
| **SUNMI printer** | On a SUNMI till, receipts print straight to the built-in printer. The app checks for paper out, cover open and overheating first, and reports problems as a message. Other phones use the system print dialog. |
| **Fast receipts (1.0.4+)** | On a SUNMI till the web app sends the receipt's measured layout (`layout`: each text with its box, the rules, the logo; POSFO `src/lib/printLayout.ts`) instead of HTML. The app draws it straight onto a picture the width of the print head, so there's no hidden WebView and no PDF. On a SUNMI V2 this cut a print from about 23 s to a couple of seconds. If drawing fails, the app answers `layout_failed` and the page sends the HTML instead. |
| **Clear thermal print (1.0.8+)** | The SUNMI service prints every picture with dithering, which turned the grey edges of drawn text into scattered dots, so parts of letters went missing on paper. Receipts are now sent as pure black and white (`SunmiReceiptPrinter.monochrome`). Any pixel darker than 170 (of 255) prints black, while a logo is left grey for the printer to dither. Text is drawn one weight heavier than on screen. This applies to both the layout path and the HTML fallback. |
| **Pages** | The app offers only order taking and billing: Dashboard, Point of Sale and Sales (plus Profile). Everything else is managed from the web. This is enforced in POSFO (`src/lib/appMode.ts`). |
| **Old WebView** | If Android System WebView is older than 87, the app shows how to update it, instead of a blank page. |

## Requirements

- Flutter 3.47+ (stable). On this machine it is in `~/development/flutter`. Add `~/development/flutter/bin` to `PATH`.
- **Android:** Android Studio or the Android SDK command-line tools, then run `flutter doctor --android-licenses`.
- **iOS:** a Mac with Xcode and CocoaPods. iOS apps can't be built on Linux.

## Run and build

```bash
flutter pub get
flutter run                                   # a connected phone or emulator

# A build that opens straight into one server:
flutter build apk --release --dart-define=POS_URL=http://8.213.87.134
# → build/app/outputs/flutter-apk/app-release.apk (signed, ~51 MB, all phones)
flutter build apk --release --split-per-abi --dart-define=POS_URL=…        # three smaller APKs, one per CPU type
flutter build appbundle --release --dart-define=POS_URL=https://pos.example.com   # Play Store
flutter build ipa --release --dart-define=POS_URL=https://pos.example.com         # on a Mac
```

| `--dart-define` | Default | |
|---|---|---|
| `POS_URL` | empty | Pre-fills the server address. If empty, the app asks on first launch. |
| `APP_NAME` | `Nazad POS` | The name shown on the setup screen. |

App ids: `com.nazad.pos` on both platforms.

## How the web app and the app talk

POSFO (`src/lib/nativeApp.ts`) sees `window.PosAppBridge`, which the app adds as a JavaScript channel, and posts JSON:

```jsonc
{ "id": "…", "type": "print", "html": "<!doctype html>…", "paperSize": "80mm", "title": "…", "baseUrl": "https://…" }
{ "id": "…", "type": "download", "filename": "sales-2026-10-15.csv", "mimeType": "text/csv", "base64": "…" }
{ "id": "…", "type": "openSettings" }
```

The app answers each one by calling `window.PosAppBridgeResult(id, ok, error)` in the page (`lib/bridge/native_bridge.dart`). The web app can therefore wait for one receipt to finish before sending the next. The user agent also ends in `NazadPOSApp/1.0`.

In an ordinary browser there is no bridge, and POSFO prints and downloads as it always has.

## Before release

- **Plain HTTP is allowed** (Android `usesCleartextTraffic`, iOS `NSAllowsArbitraryLoads`), because the current server is `http://8.213.87.134`. Put the server behind HTTPS and remove both settings. Apple asks for a justification of `NSAllowsArbitraryLoads` at review.
- **Signing:** release builds are signed with the upload key in `android/app/upload-keystore.jks`, whose passwords are in `android/key.properties`. Both are kept out of git. **Back them up somewhere safe:** every future update of the app must be signed with the same key, or phones will refuse to install it over the old version. Without `key.properties`, the build falls back to the debug key. iOS still needs a team and provisioning profile in Xcode.
- **Icons and splash:** still the Flutter defaults. Replace them, or use `flutter_launcher_icons`.
- **Built-in thermal printers (e.g. SUNMI):** these print through the system dialog only if the device maker ships an Android print service for them. Printing silently, without the dialog, would need that printer's own SDK added to the bridge.
- **File uploads** (e.g. the company logo in Company Profile) aren't handled in the Android WebView yet. Use the web version for that, or add a file chooser (`file_picker`) to `web_shell.dart`.

## Layout

```
lib/
  main.dart                  app, theme, start screen (setup or till)
  app_config.dart            build-time defaults, saved server address
  screens/setup_screen.dart  enter and check the server address
  screens/web_shell.dart     the WebView, back button, links, offline page
  bridge/native_bridge.dart  print and share requests from the web app
test/widget_test.dart        server address normalisation
```
