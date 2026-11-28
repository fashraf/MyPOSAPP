import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as im;
import 'package:nazad_pos/bridge/sunmi_receipt_printer.dart';

void main() {
  testWidgets('a measured layout is drawn at the print head width', (
    tester,
  ) async {
    final layout = <String, dynamic>{
      'width': 181.4,
      'height': 60.0,
      'texts': [
        {
          'x': 60.0,
          'y': 4.0,
          'w': 61.0,
          'h': 19.0,
          'text': 'مقهى نزاد',
          'size': 17,
          'bold': true,
          'rtl': true,
          'anchor': 'center',
        },
        {
          'x': 0.0,
          'y': 30.0,
          'w': 40.0,
          'h': 14.0,
          'text': '39.50',
          'size': 12,
          'bold': false,
          'rtl': false,
          'anchor': 'left',
        },
      ],
      'rules': [
        {'x': 0.0, 'y': 26.0, 'w': 181.4, 'dashed': true},
      ],
      'images': <Object>[],
    };

    final png = await tester.runAsync(
      () => SunmiReceiptPrinter.drawLayout(layout, 384, null),
    );
    final image = im.decodePng(png!)!;
    expect(image.width, 384);
    expect(image.height, greaterThan(60 * 384 / 181.4));

    /* Ink where the dashed rule is, paper at the right edge of the header. */
    final ruleY = (26 * 384 / 181.4).round() + 1;
    expect(image.getPixel(2, ruleY).r, lessThan(128));
    expect(image.getPixel(383, 5).r, greaterThan(200));

    /* Pure black and white, with real ink: no grey for the printer's
       dithering to break the letters up with. */
    var black = 0;
    for (final p in image) {
      expect(p.r == 0 || p.r == 255, isTrue, reason: 'grey at ${p.x},${p.y}');
      if (p.r == 0) black++;
    }
    expect(black, greaterThan(500));
  });

  test('monochrome keeps a picture grey and makes the rest black or white', () {
    final grey = im.Image(width: 20, height: 10, numChannels: 3)
      ..clear(im.ColorRgb8(120, 120, 120));
    final out = SunmiReceiptPrinter.monochrome(grey, keep: [(0, 0, 10, 10)]);
    expect(out.getPixel(5, 5).r, 120); // inside the picture
    expect(out.getPixel(15, 5).r, 0); // text-grey, printed black
  });
}
