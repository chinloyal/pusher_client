import 'package:flutter_test/flutter_test.dart';
import 'package:pusher_client/src/options.dart';

void main() {
  group('normalizeWebsocketPath', () {
    const ok = <String?, String?>{
      null: null,
      '': null,
      '/': null,
      '/ws': '/ws',
      'ws': '/ws',
      'ws/': '/ws',
      '/ws/': '/ws',
      '/a/b/': '/a/b',
      'a/b': '/a/b',
      '/a/b//': '/a/b',
      '/v1.2/x_y-z~': '/v1.2/x_y-z~',
      "/!\$&'()*+,;=:@": "/!\$&'()*+,;=:@",
    };
    ok.forEach((input, expected) {
      test('accepts ${input == null ? 'null' : "'$input'"}', () {
        expect(normalizeWebsocketPath(input), expected);
      });
    });

    const bad = [
      '/a?b',
      '/a#b',
      '/a%2Fb',
      '/a b',
      'http://x',
      '//',
      '///',
      '/a//b',
      '//a',
      '/.',
      '/..',
      '/a/./b',
      '/a/../b',
      '/é',
      '/a\\b',
    ];
    for (final input in bad) {
      test('rejects $input', () {
        expect(() => normalizeWebsocketPath(input), throwsArgumentError);
      });
    }
  });
}
