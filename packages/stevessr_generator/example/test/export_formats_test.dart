import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:stevessr_generator/stevessr_generator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Uint8List makePng({required bool transparent}) {
    final image = img.Image(width: 24, height: 20, numChannels: 4);
    for (var y = 0; y < image.height; y++) {
      for (var x = 0; x < image.width; x++) {
        image.setPixelRgba(
          x,
          y,
          100 + x,
          60 + y,
          200,
          transparent && x < 8 ? 0 : 255,
        );
      }
    }
    return Uint8List.fromList(img.encodePng(image));
  }

  test('default format remains PNG and supports AVIF/JPEG', () {
    expect(StevessrRenderParams.defaults().format, StevessrFormat.png);
    expect(StevessrFormat.values, contains(StevessrFormat.avif));
    expect(StevessrFormat.values, contains(StevessrFormat.jpeg));
    expect(
      StevessrRenderParams.defaults()
          .copyWith(format: StevessrFormat.avif)
          .normalized()
          .format,
      StevessrFormat.avif,
    );
  });

  test('JPEG encoder emits decodable dimensions', () async {
    final bytes = await StevessrExportService.encodeJpegPng(
      makePng(transparent: false),
      quality: 88,
    );
    expect(bytes.sublist(0, 2), [0xff, 0xd8]);
    expect(bytes.sublist(bytes.length - 2), [0xff, 0xd9]);
    final decoded = img.decodeJpg(bytes);
    expect(decoded, isNotNull);
    expect(decoded!.width, 24);
    expect(decoded.height, 20);
  });

  test('JPEG encoder rejects transparent PNG input', () async {
    await expectLater(
      StevessrExportService.encodeJpegPng(
        makePng(transparent: true),
        quality: 80,
      ),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        contains('JPEG 不支持透明像素'),
      )),
    );
  });

  test('SVG export embeds the original character art', () async {
    final params = StevessrRenderParams.defaults().copyWith(
      format: StevessrFormat.svg,
    );
    final result = await StevessrExportService.render(
      params: params,
      repaintBoundaryKey: GlobalKey(),
    );
    final svg = String.fromCharCodes(result.bytes);
    expect(result.mimeType, 'image/svg+xml');
    expect(result.extension, 'svg');
    expect(svg, startsWith('<svg'));
    expect(svg, contains('data:image/webp;base64,'));
  });

  test('SVG restores a delta using the supplied manifest, base and patch',
      () async {
    final base = img.encodeWebP(
      img.Image(width: 2, height: 2)..clear(img.ColorRgb8(40, 50, 60)),
      lossless: true,
    );
    final patch = img.encodeWebP(
      img.Image(width: 1, height: 1)..clear(img.ColorRgb8(90, 80, 70)),
      lossless: true,
    );
    final files = {
      'llm/claude.webp': base,
      'llm/test_patch.webp': patch,
      'llm/manifest.json': Uint8List.fromList(utf8.encode(jsonEncode({
        'characters': {
          'claude': {
            'expressions': {
              'happy': {'asset': 'test_patch.webp', 'x': 1, 'y': 1},
            },
          },
        },
      }))),
    };
    final reads = <String>[];
    final assets = StevessrCharacterAssets(assetLoader: (path) async {
      reads.add(path);
      return files[path]!;
    });
    final params = StevessrRenderParams.defaults().copyWith(
      character: StevessrCharacter.claude,
      expression: StevessrExpression.happy,
      format: StevessrFormat.svg,
    );

    final result = await StevessrExportService.render(
      params: params,
      repaintBoundaryKey: GlobalKey(),
      characterAssets: assets,
    );

    final match = RegExp(r'data:image/png;base64,([^"]+)').firstMatch(
      utf8.decode(result.bytes),
    );
    expect(match, isNotNull);
    final restored = img.decodePng(base64Decode(match!.group(1)!))!;
    expect(restored.getPixel(0, 0).r, 40);
    expect(restored.getPixel(1, 1).r, 90);
    expect(reads, unorderedEquals(files.keys));
  });

  test('WebP output is decodable and preserves alpha', () async {
    final bytes = await StevessrExportService.encodeWebpPng(
      makePng(transparent: true),
      quality: 85,
    );
    final decoded = img.decodeWebP(bytes);
    expect(decoded, isNotNull);
    expect(decoded!.width, 24);
    expect(decoded.getPixel(0, 0).a.toInt(), 0);
    expect(decoded.getPixel(12, 0).a.toInt(), 255);
  });
}
