import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:stevessr_generator/stevessr_generator.dart';

void main() {
  testWidgets('generator page retains the host-visible Chinese labels', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await tester.pumpWidget(
      const MaterialApp(home: StevessrGeneratorPage()),
    );
    await tester.pump();

    expect(find.text('表情包生成器'), findsOneWidget);
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('分享'), findsNothing);

    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('switching characters keeps the selected preview and SVG in sync',
      (
    tester,
  ) async {
    final defaults = img.encodeWebP(img.Image(width: 1, height: 1));
    final anAn = img.encodeWebP(
      img.Image(width: 1, height: 1)..clear(img.ColorRgb8(70, 20, 90)),
    );
    final delayedEma = Completer<Uint8List>();
    final reads = <String>[];
    final saved = <StevessrExportedImage>[];
    await tester.pumpWidget(MaterialApp(
      home: StevessrGeneratorPage(
        assetLoader: (path) async {
          reads.add(path);
          return switch (path) {
            'stevessr/neutral.webp' => defaults,
            'witch_judgment/樱羽艾玛.webp' => await delayedEma.future,
            'witch_judgment/夏目安安.webp' => anAn,
            _ => throw StateError(path),
          };
        },
        onSave: (image) async => saved.add(image),
      ),
    ));

    tester
        .widget<DropdownButtonFormField<StevessrCharacter>>(
          find.byType(DropdownButtonFormField<StevessrCharacter>),
        )
        .onChanged!(StevessrCharacter.witchJudgmentEma);
    await tester.pump();
    tester
        .widget<DropdownButtonFormField<StevessrCharacter>>(
          find.byType(DropdownButtonFormField<StevessrCharacter>),
        )
        .onChanged!(StevessrCharacter.witchJudgmentAnAn);
    await tester.pump();
    delayedEma.complete(defaults);
    await tester.pump();

    final characterImage = tester.widget<Image>(find.descendant(
      of: find.byType(StevessrCanvas),
      matching: find.byType(Image),
    ));
    expect((characterImage.image as MemoryImage).bytes, same(anAn));
    tester
        .widget<DropdownButtonFormField<StevessrFormat>>(
          find.byType(DropdownButtonFormField<StevessrFormat>),
        )
        .onChanged!(StevessrFormat.svg);
    await tester.pump();
    tester
        .widget<FilledButton>(find.ancestor(
          of: find.text('保存'),
          matching: find.bySubtype<FilledButton>(),
        ))
        .onPressed!();
    await tester.pump();

    expect(saved.single.mimeType, 'image/svg+xml');
    expect(utf8.decode(saved.single.bytes), contains(base64Encode(anAn)));
    expect(reads, [
      'stevessr/neutral.webp',
      'witch_judgment/樱羽艾玛.webp',
      'witch_judgment/夏目安安.webp',
    ]);
  });

  testWidgets('host callbacks control insert and Linux share actions', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await tester.pumpWidget(
      MaterialApp(
        home: StevessrGeneratorPage(
          onInsert: (_) async {},
          onShare: (_) async {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('生成并插入'), findsOneWidget);
    expect(find.text('分享'), findsOneWidget);

    debugDefaultTargetPlatformOverride = null;
  });
}
