import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:stevessr_generator/stevessr_generator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('transparent PNG export waits for the supplied character art', (
    tester,
  ) async {
    final boundaryKey = GlobalKey();
    final artwork = img.encodeWebP(
      img.Image(width: 2, height: 2)..clear(img.ColorRgb8(12, 180, 62)),
      lossless: true,
    );
    final reads = <String>[];
    final pending = Completer<Uint8List>();
    final assets = StevessrCharacterAssets(assetLoader: (path) {
      reads.add(path);
      return pending.future;
    });
    final params = StevessrRenderParams.defaults().copyWith(
      width: 256,
      height: 256,
      character: StevessrCharacter.witchJudgmentAnAn,
      characterRect: const StevessrRect(x: 80, y: 80, width: 120, height: 120),
      transparent: true,
      format: StevessrFormat.png,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: StevessrCanvas(
              params: params,
              logicalWidth: 320,
              repaintBoundaryKey: boundaryKey,
              characterAssets: assets,
            ),
          ),
        ),
      ),
    );
    late Future<StevessrExportedImage> export;
    await tester.runAsync(() async {
      // 让测试绑定在真实异步环境中完成图片解码。
      await precacheImage(MemoryImage(artwork), boundaryKey.currentContext!);
      export = StevessrExportService.render(
        params: params,
        repaintBoundaryKey: boundaryKey,
        characterAssets: assets,
      );
    });
    pending.complete(artwork);
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    final exported = await tester.runAsync(() => export);
    expect(exported, isNotNull);
    final png = img.decodePng(exported!.bytes);
    expect(png, isNotNull);
    expect(png!.numChannels, 4);
    expect(png.getPixel(0, 0).a.toInt(), 0);
    final rect = params.characterRect;
    final pixel = png.getPixel(
      (rect.x + rect.width / 2).floor(),
      (rect.y + rect.height / 2).floor(),
    );
    expect([pixel.r, pixel.g, pixel.b, pixel.a], [12, 180, 62, 255]);
    expect(reads, ['witch_judgment/夏目安安.webp']);
  });
}
