import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

import '../app_config.dart';
import 'sunmi_receipt_printer.dart';

/// What the web app asks the phone to do.
///
/// A WebView cannot do two things a browser can: window.print() does nothing,
/// and a download link goes nowhere. POSFO detects this shell (window.PosAppBridge)
/// and sends those two jobs here instead:
///
///   { "id": "…", "type": "print", "html": "<!doctype html>…", "paperSize": "80mm", "title": "INV-1086", "baseUrl": "https://…" }
///     (on a SUNMI till, "layout" in place of html: the receipt as the page measured it)
///   { "id": "…", "type": "download", "filename": "sales.csv", "mimeType": "text/csv", "base64": "…" }
///   { "id": "…", "type": "deviceInfo" }
///   { "id": "…", "type": "secureGet", "key": "nazad.refresh" }            → the stored value or null
///   { "id": "…", "type": "secureSet", "key": "nazad.refresh", "value": "…" } (null/empty deletes)
///   { "id": "…", "type": "setLanguage", "lang": "ar" }   the shell's own screens follow the till
///   { "id": "…", "type": "shellCached" }                 the page's service worker has the app cached
///
/// A print the cashier cancelled in the system dialog is answered with
/// ok = false and the error "print_cancelled" — never as printed (QA N19).
///
/// Each is answered by calling window.PosAppBridgeResult(id, ok, error, data) in
/// the page, so the web app can wait for one receipt before sending the next.
/// Only deviceInfo answers with data.
class NativeBridge {
  NativeBridge({required this.reply, this.onOpenSettings, this.onShellCached});

  /// Runs JavaScript in the page.
  final Future<void> Function(String script) reply;

  /// The web app asked to change the server ("openSettings").
  final VoidCallback? onOpenSettings;

  /// The page reported that its service worker has the app cached.
  final VoidCallback? onShellCached;

  Future<void> handle(String raw) async {
    Map<String, dynamic> message;
    try {
      message = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      debugPrint('PosAppBridge: ignored a message that is not JSON');
      return;
    }

    final id = message['id']?.toString() ?? '';
    try {
      Object? data;
      switch (message['type']) {
        case 'print':
          await _print(message);
        case 'download':
          await _download(message);
        case 'openSettings':
          onOpenSettings?.call();
        case 'deviceInfo':
          data = await _deviceInfo();
        case 'secureGet':
          data = await DeviceVault.read(_pageKey(message));
        case 'secureSet':
          await DeviceVault.write(
            _pageKey(message),
            message['value'] as String?,
          );
        case 'setLanguage':
          await ShellLanguage.save(message['lang']?.toString() ?? '');
        case 'shellCached':
          await ShellCache.save(true);
          onShellCached?.call();
        default:
          throw UnsupportedError('Unknown request "${message['type']}"');
      }
      await _answer(id, true, null, data);
    } catch (error) {
      debugPrint('PosAppBridge: ${message['type']} failed: $error');
      /* A PrinterProblem is already a sentence for the cashier. */
      await _answer(id, false, switch (error) {
        PrintCancelled() => PrintCancelled.code,
        LayoutFailed() => LayoutFailed.code,
        PrinterProblem() => error.message,
        _ => error.toString(),
      });
    }
  }

  /// The key a secure request names, if the page may use it.
  static String _pageKey(Map<String, dynamic> message) {
    final key = message['key']?.toString() ?? '';
    if (!DeviceVault.pageKeys.contains(key)) {
      throw ArgumentError('Key "$key" is not available to the page');
    }
    return key;
  }

  Future<void> _answer(String id, bool ok, String? error, [Object? data]) =>
      reply(
        'window.PosAppBridgeResult && window.PosAppBridgeResult('
        '${jsonEncode(id)}, $ok, ${jsonEncode(error)}, ${jsonEncode(data)});',
      );

  /// The device and its printer, for the handheld app's sign-in and settings
  /// screens. The printer state is only known on a SUNMI till; elsewhere
  /// printing goes through the system dialog and printer is null.
  Future<Map<String, Object?>> _deviceInfo() async {
    var manufacturer = '';
    var model = '';
    final plugin = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      final info = await plugin.androidInfo;
      manufacturer = info.manufacturer;
      model = info.model;
    } else if (Platform.isIOS) {
      final info = await plugin.iosInfo;
      manufacturer = 'Apple';
      model = info.utsname.machine;
    }

    final package = await PackageInfo.fromPlatform();
    final sunmi = await SunmiReceiptPrinter.isAvailable();
    return {
      'manufacturer': manufacturer,
      'model': model,
      'appVersion': '${package.version} (${package.buildNumber})',
      'sunmi': sunmi,
      'printer': sunmi ? await SunmiReceiptPrinter.status() : null,
      /* This app draws a print layout itself (see SunmiReceiptPrinter.printLayout). */
      'printLayout': true,
    };
  }

  /// Hands the receipt to the system print dialog: AirPrint on iOS, the
  /// Android print service (network printers, and the built-in printer on
  /// devices whose maker ships a print service for it).
  ///
  /// The outcome is the real one: Printing.layoutPdf says false when the
  /// cashier backs out of the dialog, and that is reported as cancelled
  /// rather than printed (QA N19: «تمت الطباعة» after a cancelled A4 dialog).
  Future<void> _print(Map<String, dynamic> message) async {
    final paperSize = (message['paperSize'] as String?) ?? '80mm';
    final baseUrl = message['baseUrl'] as String?;

    /* The receipt as the page laid it out, drawn here (SUNMI only; the page
       sends it only when deviceInfo says sunmi and printLayout). */
    final layout = message['layout'];
    if (layout is Map<String, dynamic> &&
        await SunmiReceiptPrinter.isAvailable()) {
      await SunmiReceiptPrinter.printLayout(layout: layout, baseUrl: baseUrl);
      return;
    }

    final html = message['html'] as String?;
    if (html == null || html.isEmpty) throw LayoutFailed();

    /* A SUNMI till prints on its own printer, directly, with paper-out and
       cover-open reported; everything else uses the system print dialog. */
    if (await SunmiReceiptPrinter.isAvailable()) {
      await SunmiReceiptPrinter.printHtml(
        html: html,
        paperSize: paperSize,
        baseUrl: baseUrl,
      );
      return;
    }

    /* canPrint only: the plugin's Android side implements HTML conversion but
       never reports canConvertHtml, so checking it refused every print. */
    final info = await Printing.info();
    if (!info.canPrint) {
      throw PrinterProblem(
        'No printer is available on this device. Connect a printer, or print from a computer.',
      );
    }

    final Uint8List document;
    final PdfPageFormat format;
    if (paperSize == 'a4') {
      format = PdfPageFormat.a4;
      /* convertHtml is deprecated in the printing package but still maintained
         on Android and iOS, and it is the only way to print the web app's own
         receipt exactly as designed in the Bill Builder. */
      // ignore: deprecated_member_use
      document = await Printing.convertHtml(
        format: format,
        html: html,
        baseUrl: baseUrl,
      );
    } else {
      final roll = await _rollReceipt(html, paperSize, baseUrl);
      document = roll.$1;
      format = roll.$2;
    }

    final sent = await Printing.layoutPdf(
      name: (message['title'] as String?) ?? 'Receipt',
      format: format,
      dynamicLayout: false,
      onLayout: (_) async => document,
    );
    if (!sent) throw PrintCancelled();
  }

  /// The receipt as one page exactly as long as it is, on the roll's width.
  ///
  /// A roll format has no length (PdfPageFormat.roll80 is infinitely tall),
  /// and Android's print framework cannot take that as a paper size: it fell
  /// back to "unknown" and the dialog opened on the printer's A4. So the
  /// receipt is drawn at the printable width (72mm on 80mm, 48mm on 58mm),
  /// rasterised at a thermal head's 203 dpi, the blank tail cut off, and put on
  /// a page of the roll's width and the receipt's real length. A printer that
  /// offers that roll (most thermal print services do) is then preselected.
  static Future<(Uint8List, PdfPageFormat)> _rollReceipt(
    String html,
    String paperSize,
    String? baseUrl,
  ) async {
    final narrow = paperSize == '58mm';
    final paperMm = narrow ? 58.0 : 80.0;
    final printableMm = narrow ? 48.0 : 72.0;
    const dotsPerMm = 8.0; // 203 dpi
    final dots = (printableMm * dotsPerMm).round();

    // ignore: deprecated_member_use
    final tall = await Printing.convertHtml(
      html: html,
      baseUrl: baseUrl,
      format: PdfPageFormat(
        printableMm * PdfPageFormat.mm,
        1500 * PdfPageFormat.mm,
        marginAll: 0,
      ),
    );

    final images = <Uint8List>[];
    await for (final page in Printing.raster(
      tall,
      dpi: dots * 25.4 / printableMm,
    )) {
      final png = await SunmiReceiptPrinter.trimReceiptAside(
        page.width,
        page.height,
        page.pixels,
        dots,
      );
      if (png != null) images.add(png);
    }
    if (images.isEmpty) {
      throw PrinterProblem('The receipt came out blank. Try again.');
    }

    final doc = pw.Document();
    final sideMm = (paperMm - printableMm) / 2;
    for (final png in images) {
      final image = pw.MemoryImage(png);
      final heightMm = (image.height ?? 800) / dotsPerMm + 4;
      final format = PdfPageFormat(
        paperMm * PdfPageFormat.mm,
        heightMm * PdfPageFormat.mm,
        marginLeft: sideMm * PdfPageFormat.mm,
        marginRight: sideMm * PdfPageFormat.mm,
        marginTop: 2 * PdfPageFormat.mm,
        marginBottom: 2 * PdfPageFormat.mm,
      );
      doc.addPage(
        pw.Page(
          pageFormat: format,
          build: (_) => pw.Image(
            image,
            width: printableMm * PdfPageFormat.mm,
            fit: pw.BoxFit.fitWidth,
          ),
        ),
      );
    }
    final firstHeight =
        (pw.MemoryImage(images.first).height ?? 800) / dotsPerMm + 4;
    return (
      await doc.save(),
      PdfPageFormat(
        paperMm * PdfPageFormat.mm,
        firstHeight * PdfPageFormat.mm,
        marginAll: 0,
      ),
    );
  }

  /// A file the web app made (a CSV export): saved, then offered to the share
  /// sheet so it can go to Files, mail, WhatsApp or Drive.
  Future<void> _download(Map<String, dynamic> message) async {
    final name =
        (message['filename'] as String?)?.replaceAll(
          RegExp(r'[\\/:*?"<>|]'),
          '_',
        ) ??
        'export';
    final bytes = base64Decode(message['base64'] as String? ?? '');
    final directory = await getTemporaryDirectory();
    final file = File('${directory.path}/$name');
    await file.writeAsBytes(bytes, flush: true);

    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: message['mimeType'] as String?)],
        fileNameOverrides: [name],
      ),
    );
  }
}

/// The cashier closed the print dialog without printing. Answered to the page
/// as the error "print_cancelled", which it shows as «أُلغيت الطباعة».
class PrintCancelled implements Exception {
  static const code = 'print_cancelled';

  @override
  String toString() => code;
}
