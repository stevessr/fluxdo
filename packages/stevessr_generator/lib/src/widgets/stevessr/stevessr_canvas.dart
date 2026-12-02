import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../models/stevessr_render_params.dart';
import '../../services/stevessr_character_assets.dart';
import 'stevessr_bubble_shape.dart';
import 'stevessr_painter.dart';

/// StevesSR 预览和截图用画布。
class StevessrCanvas extends StatelessWidget {
  const StevessrCanvas({
    super.key,
    required this.params,
    required this.logicalWidth,
    this.repaintBoundaryKey,
    this.characterAssets,
  });

  final StevessrRenderParams params;
  final double logicalWidth;
  final GlobalKey? repaintBoundaryKey;

  final StevessrCharacterAssets? characterAssets;

  @override
  Widget build(BuildContext context) {
    final p = params.normalized();
    final logicalHeight = logicalWidth * p.height / p.width;
    final scaleX = logicalWidth / p.width;
    final scaleY = logicalHeight / p.height;
    final character = p.characterRect;
    final usesBubbleImage = p.usesBubbleImage;

    final content = SizedBox(
      width: logicalWidth,
      height: logicalHeight,
      child: CustomPaint(
        painter: StevessrPainter(
          params: p,
          drawBubbleStroke: !usesBubbleImage,
          drawText: !usesBubbleImage,
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (usesBubbleImage) _buildBubbleImage(p, scaleX, scaleY),
            if (usesBubbleImage)
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: StevessrPainter(
                      params: p,
                      drawBackground: false,
                      drawBubbleFill: false,
                      drawText: false,
                    ),
                  ),
                ),
              ),
            Positioned(
              left: character.x * scaleX,
              top: character.y * scaleY,
              width: character.width * scaleX,
              height: character.height * scaleY,
              child: _buildCharacter(p),
            ),
          ],
        ),
      ),
    );

    return RepaintBoundary(key: repaintBoundaryKey, child: content);
  }

  Widget _buildCharacter(StevessrRenderParams p) {
    final assets = characterAssets ?? StevessrCharacterAssets.bundled;
    final future = assets.loadCharacter(p.character, p.expression);
    return FutureBuilder<Uint8List>(
      key: ObjectKey(future),
      future: future,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null) return const SizedBox();
        return Image.memory(
          bytes,
          fit: BoxFit.fill,
          filterQuality: FilterQuality.high,
          gaplessPlayback: true,
          errorBuilder: (context, error, stackTrace) => const SizedBox(),
        );
      },
    );
  }

  Widget _buildBubbleImage(
    StevessrRenderParams p,
    double scaleX,
    double scaleY,
  ) {
    final r = p.bubbleRect;
    final inset = math.max(8.0, p.bubbleStrokeWidth * 1.25);
    final width = math.max(1.0, r.width - inset * 2);
    final height = math.max(1.0, r.height - inset * 2);
    return Positioned(
      left: (r.x + inset) * scaleX,
      top: (r.y + inset) * scaleY,
      width: width * scaleX,
      height: height * scaleY,
      child: ClipPath(
        clipper: StevessrBubbleClipper(p.bubble),
        child: Image.memory(
          p.bubbleImageBytes!,
          fit: BoxFit.contain,
          alignment: Alignment.center,
          filterQuality: FilterQuality.high,
          gaplessPlayback: true,
          errorBuilder: (context, error, stackTrace) => const SizedBox(),
        ),
      ),
    );
  }
}
