import 'package:flutter_test/flutter_test.dart';
import 'package:nazad_pos/app_config.dart';

void main() {
  group('ServerSettings.normalize', () {
    test('adds https when no scheme is given', () {
      expect(
        ServerSettings.normalize('pos.example.com'),
        'https://pos.example.com',
      );
    });

    test('keeps http and a port, drops the trailing slash', () {
      expect(
        ServerSettings.normalize(' http://144.91.103.111:5001/ '),
        'http://144.91.103.111:5001',
      );
    });

    test('refuses what cannot be a web address', () {
      expect(ServerSettings.normalize(''), isNull);
      expect(ServerSettings.normalize('ftp://files.example.com'), isNull);
      expect(ServerSettings.normalize('https://'), isNull);
    });
  });
}
