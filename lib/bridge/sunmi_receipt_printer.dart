import 'dart:io';
import 'dart:ui' as ui;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:image/image.dart' as im;
import 'package:pdf/pdf.dart';
import 'package:printing/printing.dart';
import 'package:sunmi_printer_plus/sunmi_printer_plus.dart';

/// The app could not draw the page's layout. Answered as "layout_failed", and
/// the page sends the receipt's HTML instead.
class LayoutFailed implements Exception {
  static const code = 'layout_failed';

  @override
  String toString() => code;
}

/// A printer problem the cashier can act on, in words they understand.
class PrinterProblem implements Exception {
  PrinterProblem(this.message);
  final String message;

  @override
  String toString() => message;
}

/// The built-in thermal printer of a SUNMI till (V2, V2s, V2 Pro, P2, T2…).
///
/// The Android print dialog reaches it only if the device ships a print
/// service for it, and it cannot say "paper out". So on a SUNMI device the
/// receipt goes to the printer directly, through SUNMI's own printer service:
///
///   1. the printer's status is checked first — paper out, cover open, too hot
///      are refused with a message, not a silent nothing;
///   2. the receipt (the web app's own HTML, exactly as the Bill Builder drew
///      it) is rendered to a PDF at the printable width, then to a picture at
///      the print head's resolution — so Arabic, the totals and the layout
///      print as they look, whatever fonts the printer has;
///   3. the picture is printed and the paper fed out to tear.
class SunmiReceiptPrinter {
  static bool? _isSunmi;

  /// True on a SUNMI device. Checked once.
  static Future<bool> isAvailable() async {
    if (_isSunmi != null) return _isSunmi!;
    if (!Platform.isAndroid) return _isSunmi = false;
    try {
      final info = await DeviceInfoPlugin().androidInfo;
      final maker = '${info.manufacturer} ${info.brand}'.toUpperCase();
      return _isSunmi = maker.contains('SUNMI');
    } catch (_) {
      return _isSunmi = false;
    }
  }

  /// The printer's state (READY, ERR_PAPER_OUT…), for the settings screen.
  static Future<String> status() => _status();

  /// The printer's state, rebinding once if the service was not ready yet (it
  /// connects in the background when the app starts).
  static Future<String> _status() async {
    String? status;
    try {
      status = await SunmiConfig.getStatus();
    } catch (_) {
      status = null;
    }
    if (status == null || status.isEmpty || status == 'null') {
      await SunmiPrinterPlusPlatform.instance.rebindPrinter();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      try {
        status = await SunmiConfig.getStatus();
      } catch (_) {
        status = null;
      }
    }
    return (status ?? 'UNKNOWN').toUpperCase();
  }

  /// Refuse with a reason the cashier can fix, or return when it can print.
  static void _check(String status) {
    if (status.contains('READY') || status.startsWith('WARN')) return;
    if (status.contains('PAPER_OUT')) {
      throw PrinterProblem(
        'The printer is out of paper. Load a new roll and try again.',
      );
    }
    if (status.contains('PAPER_JAM')) {
      throw PrinterProblem(
        'The paper is jammed. Open the printer, clear it and try again.',
      );
    }
    if (status.contains('COVER')) {
      throw PrinterProblem(
        'The printer cover is open. Close it and try again.',
      );
    }
    if (status.contains('HOT')) {
      throw PrinterProblem(
        'The printer is too hot. Wait a minute and try again.',
      );
    }
    if (status.contains('OFFLINE') ||
        status.contains('COMM') ||
        status.contains('UNKNOWN')) {
      throw PrinterProblem(
        'The built-in printer is not responding. Restart the device and try again.',
      );
    }
    throw PrinterProblem('The printer reported a problem ($status).');
  }

  /// Print the receipt as the web app laid it out (POSFO src/lib/printLayout.ts).
  ///
  /// The page measured every piece of text, rule and image; they are drawn
  /// here straight onto a picture the width of the print head. No hidden
  /// WebView and no PDF: on a SUNMI V2 that conversion took 18–20 s of a
  /// 23 s print, and drawing takes a fraction of a second.
  static Future<void> printLayout({
    required Map<String, dynamic> layout,
    String? baseUrl,
  }) async {
    _check(await _status());

    final paper = (await _safe(SunmiConfig.getPaper)) ?? '';
    final dots = paper.contains('80') ? 576 : 384;

    final Uint8List png;
    try {
      png = await drawLayout(layout, dots, baseUrl);
    } catch (error) {
      debugPrint('SUNMI layout: $error');
      throw LayoutFailed();
    }

    await SunmiPrinter.printImage(png, align: SunmiPrintAlign.CENTER);
    await SunmiPrinter.lineWrap(3);
    await SunmiPrinter.cutPaper();

    final after = await _status();
    if (after.contains('PAPER_OUT')) {
      throw PrinterProblem(
        'The paper ran out while printing. Load a new roll and print again.',
      );
    }
  }

  /// The layout drawn black on white, [dots] wide, as PNG.
  static Future<Uint8List> drawLayout(
    Map<String, dynamic> layout,
    int dots,
    String? baseUrl,
  ) async {
    double n(Object? v) => (v as num?)?.toDouble() ?? 0;

    final width = n(layout['width']);
    if (width <= 0) throw ArgumentError('Empty layout');
    final scale = dots / width;
    final height = (n(layout['height']) * scale).ceil() + 8;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    const ink = Color(0xFF000000);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, dots.toDouble(), height.toDouble()),
      Paint()..color = const Color(0xFFFFFFFF),
    );

    final pictures = <Rect>[];
    for (final raw in (layout['images'] as List? ?? const [])) {
      final image = raw as Map<String, dynamic>;
      final bytes = await _imageBytes(image['src'] as String? ?? '', baseUrl);
      if (bytes == null) continue;
      final codec = await ui.instantiateImageCodec(bytes);
      final picture = (await codec.getNextFrame()).image;
      final box = Rect.fromLTWH(
        n(image['x']) * scale,
        n(image['y']) * scale,
        n(image['w']) * scale,
        n(image['h']) * scale,
      );
      /* A code to be scanned (the ZATCA QR) is drawn without smoothing and
         left to the black-and-white pass with the text: a dithered, blurred
         module edge is what makes a QR hard to scan. A logo stays grey for
         the printer to dither. */
      final crisp = image['crisp'] == true;
      if (!crisp) pictures.add(box);
      paintImage(
        canvas: canvas,
        rect: box,
        image: picture,
        fit: BoxFit.contain,
        filterQuality: crisp ? FilterQuality.none : FilterQuality.medium,
      );
    }

    final gap = 3 * scale;
    final rule = Paint()
      ..color = ink
      ..strokeWidth = scale.clamp(1.5, 3.0);
    for (final raw in (layout['rules'] as List? ?? const [])) {
      final r = raw as Map<String, dynamic>;
      final y = n(r['y']) * scale + rule.strokeWidth / 2;
      final left = n(r['x']) * scale;
      final right = left + n(r['w']) * scale;
      if (r['dashed'] == true) {
        for (var x = left; x < right; x += 10) {
          canvas.drawLine(
            Offset(x, y),
            Offset((x + 6).clamp(left, right), y),
            rule,
          );
        }
      } else {
        canvas.drawLine(Offset(left, y), Offset(right, y), rule);
      }
    }

    final texts = [
      for (final raw in (layout['texts'] as List? ?? const []))
        if ((raw as Map<String, dynamic>)['text'] is String &&
            (raw['text'] as String).isNotEmpty)
          raw,
    ];
    Rect boxOf(Map<String, dynamic> t) => Rect.fromLTWH(
      n(t['x']) * scale,
      n(t['y']) * scale,
      n(t['w']) * scale,
      n(t['h']) * scale,
    );
    final boxes = texts.map(boxOf).toList();

    for (var i = 0; i < texts.length; i++) {
      final t = texts[i];
      final text = t['text'] as String;
      final box = boxes[i];

      /* The room it may take: up to the nearest text beside it on the same
         line, or the paper's edge. */
      var left = 0.0;
      var right = dots.toDouble();
      for (var j = 0; j < boxes.length; j++) {
        final other = boxes[j];
        if (j == i ||
            other.bottom <= box.top + box.height / 3 ||
            other.top >= box.bottom - box.height / 3) {
          continue;
        }
        if (other.right <= box.left + 1 && other.right + gap > left) {
          left = other.right + gap;
        }
        if (other.left >= box.right - 1 && other.left - gap < right) {
          right = other.left - gap;
        }
      }
      final room = switch (t['anchor']) {
        'right' => box.right - left,
        'center' =>
          box.width +
              2 *
                  [
                    box.left - left,
                    right - box.right,
                  ].reduce((a, b) => a < b ? a : b),
        _ => right - box.left,
      };

      TextPainter paint(double size) => TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            color: ink,
            fontSize: size,
            /* A step heavier than the screen: a thermal head prints a
               hairline stroke broken or not at all. */
            fontWeight: t['bold'] == true ? FontWeight.w800 : FontWeight.w600,
          ),
        ),
        textDirection: t['rtl'] == true ? TextDirection.rtl : TextDirection.ltr,
        maxLines: 1,
      )..layout();

      /* The browser's font and this one differ; a run that comes out wider
         than its room is shrunk rather than run into its neighbour. */
      final size = n(t['size']) * scale;
      var painter = paint(size);
      if (painter.width > room) {
        painter = paint(size * (room / painter.width).clamp(0.5, 1.0));
      }

      final x = switch (t['anchor']) {
        'right' => box.right - painter.width,
        'center' => box.center.dx - painter.width / 2,
        _ => box.left,
      };
      final y = box.top + (box.height - painter.height) / 2;
      final maxX = dots - painter.width;
      painter.paint(canvas, Offset(maxX <= 0 ? 0 : x.clamp(0, maxX), y));
    }

    final image = await recorder.endRecording().toImage(dots, height);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) throw StateError('Could not encode the receipt');
    return compute(_monochromeJob, (
      dots,
      height,
      data.buffer.asUint8List(),
      [for (final r in pictures) (r.left, r.top, r.right, r.bottom)],
    ));
  }

  static Uint8List _monochromeJob(
    (int, int, Uint8List, List<(double, double, double, double)>) job,
  ) {
    final (width, height, rgba, keep) = job;
    final image = im.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      bytesOffset: rgba.offsetInBytes,
      numChannels: 4,
      order: im.ChannelOrder.rgba,
    );
    return im.encodePng(monochrome(image, keep: keep));
  }

  /// Text as pure black on white.
  ///
  /// The SUNMI service prints a picture with dithering: every grey pixel
  /// becomes a scatter of dots. Text drawn on screen is grey at its edges,
  /// so dithered, thin strokes break up and parts of letters go missing on
  /// paper. A pixel darker than [threshold] is printed black and the rest
  /// white — slightly on the dark side, so a stroke comes out whole. Pictures
  /// (a logo) in [keep] are left grey for the printer to dither, which is
  /// what suits a picture.
  static im.Image monochrome(
    im.Image image, {
    List<(double, double, double, double)> keep = const [],
    int threshold = 170,
  }) {
    final out = im.Image(
      width: image.width,
      height: image.height,
      numChannels: 3,
    );
    bool kept(int x, int y) {
      for (final (l, t, r, b) in keep) {
        if (x >= l && x < r && y >= t && y < b) return true;
      }
      return false;
    }

    for (final p in image) {
      /* Transparent counts as white paper. */
      final a = p.a / p.maxChannelValue;
      final lum =
          (0.299 * p.r + 0.587 * p.g + 0.114 * p.b) * a + 255 * (1 - a);
      if (keep.isNotEmpty && kept(p.x, p.y)) {
        final v = lum.round().clamp(0, 255);
        out.setPixelRgb(p.x, p.y, v, v, v);
      } else {
        final v = lum < threshold ? 0 : 255;
        out.setPixelRgb(p.x, p.y, v, v, v);
      }
    }
    return out;
  }

  /// The logo, kept after the first fetch: it is the same on every receipt.
  static final Map<String, Uint8List> _images = {};

  static Future<Uint8List?> _imageBytes(String src, String? baseUrl) async {
    if (src.isEmpty) return null;
    final cached = _images[src];
    if (cached != null) return cached;
    try {
      final Uint8List bytes;
      if (src.startsWith('data:')) {
        bytes = UriData.parse(src).contentAsBytes();
      } else {
        final uri = baseUrl == null
            ? Uri.parse(src)
            : Uri.parse(baseUrl).resolve(src);
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 4);
        try {
          final request = await client.getUrl(uri);
          final response = await request.close().timeout(
            const Duration(seconds: 6),
          );
          if (response.statusCode != 200) return null;
          bytes = Uint8List.fromList(
            await response.fold<List<int>>(
              [],
              (all, chunk) => all..addAll(chunk),
            ),
          );
        } finally {
          client.close();
        }
      }
      /* A data: image is drawn on one receipt only (each sale's QR differs);
         keeping it would grow the cache with every sale. */
      if (src.startsWith('data:')) return bytes;
      return _images[src] = bytes;
    } catch (error) {
      /* A receipt without its logo beats no receipt. */
      debugPrint('SUNMI logo: $error');
      return null;
    }
  }

  /// Print the web app's receipt HTML on the built-in printer.
  static Future<void> printHtml({
    required String html,
    required String paperSize,
    String? baseUrl,
  }) async {
    _check(await _status());

    /* The print head's width in dots: 384 on a 58mm roll, 576 on 80mm. */
    final paper = (await _safe(SunmiConfig.getPaper)) ?? '';
    final dots = paper.contains('80') ? 576 : 384;

    /* The width the web app laid the receipt out at (see POSFO printService):
       48mm for a 58mm template, 72mm for 80mm. An 80mm template on a 58mm
       printer is scaled to fit — set the template to 58mm for a V2/V2s. */
    final widthMm = paperSize == '58mm' ? 48.0 : 72.0;

    // ignore: deprecated_member_use
    final pdf = await Printing.convertHtml(
      html: html,
      baseUrl: baseUrl,
      /* Tall enough for any receipt; the blank remainder is trimmed below. */
      format: PdfPageFormat(
        widthMm * PdfPageFormat.mm,
        1500 * PdfPageFormat.mm,
        marginAll: 0,
      ),
    );

    final dpi = dots * 25.4 / widthMm;
    final pages = <Uint8List>[];
    await for (final page in Printing.raster(pdf, dpi: dpi)) {
      final trimmed = await trimReceiptAside(
        page.width,
        page.height,
        page.pixels,
        dots,
      );
      if (trimmed != null) pages.add(trimmed);
    }
    if (pages.isEmpty) {
      throw PrinterProblem('The receipt came out blank. Try again.');
    }

    for (final png in pages) {
      await SunmiPrinter.printImage(png, align: SunmiPrintAlign.CENTER);
    }
    await SunmiPrinter.lineWrap(3);
    await SunmiPrinter.cutPaper();

    /* Paper can run out part way; say so rather than leave half a receipt
       looking like a whole one. */
    final after = await _status();
    if (after.contains('PAPER_OUT')) {
      throw PrinterProblem(
        'The paper ran out while printing. Load a new roll and print again.',
      );
    }
  }

  static Future<String?> _safe(Future<String?> Function() call) async {
    try {
      return await call();
    } catch (_) {
      return null;
    }
  }

  /// [trimReceipt] on a background isolate. Run on the app's main thread it
  /// held the whole screen — the till included — for seconds on a SUNMI V2:
  /// the pixel-by-pixel work blocks every touch until it is done.
  static Future<Uint8List?> trimReceiptAside(
    int width,
    int height,
    Uint8List rgba,
    int maxWidth,
  ) => compute(_trimJob, (width, height, rgba, maxWidth));

  static Uint8List? _trimJob((int, int, Uint8List, int) job) =>
      trimReceipt(job.$1, job.$2, job.$3, job.$4);

  /// White background, the blank tail cut off, at most [maxWidth] wide, as PNG.
  /// Also used for the system print dialog's roll receipts (native_bridge).
  static Uint8List? trimReceipt(
    int width,
    int height,
    Uint8List rgba,
    int maxWidth,
  ) {
    var image = im.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      bytesOffset: rgba.offsetInBytes,
      numChannels: 4,
      order: im.ChannelOrder.rgba,
    );

    /* Transparent → white: a thermal printer reads transparency as black. */
    final flat = im.Image(width: width, height: height, numChannels: 3)
      ..clear(im.ColorRgb8(255, 255, 255));
    im.compositeImage(flat, image);
    image = flat;

    var last = -1;
    for (var y = height - 1; y >= 0 && last < 0; y--) {
      for (var x = 0; x < width; x++) {
        final p = image.getPixel(x, y);
        if (p.r < 200 || p.g < 200 || p.b < 200) {
          last = y;
          break;
        }
      }
    }
    if (last < 0) return null;

    var cropped = im.copyCrop(
      image,
      x: 0,
      y: 0,
      width: width,
      height: last + 8,
    );
    if (cropped.width > maxWidth) {
      cropped = im.copyResize(cropped, width: maxWidth);
    }
    /* Black and white, or the printer's dithering breaks the text up. */
    cropped = monochrome(cropped);
    if (kDebugMode) {
      debugPrint('SUNMI receipt ${cropped.width}x${cropped.height}');
    }
    return im.encodePng(cropped);
  }
}
