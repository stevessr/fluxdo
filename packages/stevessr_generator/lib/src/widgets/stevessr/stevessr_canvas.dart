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
  });

  final StevessrRenderParams params;
  final double logicalWidth;
  final GlobalKey? repaintBoundaryKey;

  static const _assetRoot = 'packages/stevessr_generator/assets/images/avater/';

  /// 角色立绘资产路径：original 渲染表情素材（表情由 expression 决定），
  /// 其余角色渲染对应目录下的固定立绘。
  String get _expressionAsset {
    final character = params.character;
    return '$_assetRoot${character.assetPath(emotion: params.expression)}';
  }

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
    // 统一走 StevessrCharacterAssets.load：注入解析器（Android 资源包）时
    // 非 delta 主图同样从资源包读取；无解析器时回退包内资产。
    return FutureBuilder<Uint8List>(
      key: ValueKey('${p.character.name}/${p.expression.key}'),
      future: StevessrCharacterAssets.load(p.character, p.expression),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null) {
          // 加载中或失败：无 delta 的主图仍可直接用 asset 过渡显示。
          if (snapshot.hasError ||
              !StevessrCharacterAssets.usesDelta(p.character, p.expression)) {
            return Image.asset(
              _expressionAsset,
              fit: BoxFit.fill,
              filterQuality: FilterQuality.high,
              gaplessPlayback: true,
              errorBuilder: (context, error, stackTrace) => const SizedBox(),
            );
          }
          return const SizedBox();
        }
        return Image.memory(
          bytes,
          fit: BoxFit.fill,
          filterQuality: FilterQuality.high,
          gaplessPlayback: true,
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
