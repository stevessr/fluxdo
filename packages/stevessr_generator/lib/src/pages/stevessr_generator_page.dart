import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:common_ui/common_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/s.dart';
import '../models/stevessr_render_params.dart';
import '../services/stevessr_character_assets.dart';
import '../services/stevessr_export_service.dart';
import '../widgets/stevessr/stevessr_interactive_preview.dart';

/// StevesSR 离线图片生成器。
class StevessrGeneratorPage extends StatefulWidget {
  const StevessrGeneratorPage({
    super.key,
    this.assetLoader,
    this.onInsert,
    this.onSave,
    this.onShare,
  });

  /// 读取相对 `assets/images/avater/` 的路径，未指定时读取内置 artwork 包。
  final Future<Uint8List> Function(String relativePath)? assetLoader;

  /// 宿主编辑器可在此接管“生成并插入”；为空时隐藏插入按钮。
  final Future<void> Function(StevessrExportedImage image)? onInsert;

  /// 宿主可选的保存处理；为空时保存到应用文档目录。
  final Future<void> Function(StevessrExportedImage image)? onSave;

  /// 宿主可选的分享处理；为空时调用系统分享面板。
  final Future<void> Function(StevessrExportedImage image)? onShare;

  @override
  State<StevessrGeneratorPage> createState() => _StevessrGeneratorPageState();
}

class _StevessrGeneratorPageState extends State<StevessrGeneratorPage> {
  static const _maxBubbleImageBytes = 12 * 1024 * 1024;
  static const _minCanvasDimension = 128;
  static const _maxCanvasDimension = 2048;
  static const _sizePresets = <(int, int)>[
    (128, 128),
    (256, 256),
    (512, 512),
    (1024, 1024),
    (1254, 1254),
    (2048, 2048),
    (1024, 768),
    (1080, 1920),
  ];

  GlobalKey _repaintBoundaryKey = GlobalKey();
  late StevessrCharacterAssets _characterAssets;
  late final TextEditingController _textController;
  late final TextEditingController _widthController;
  late final TextEditingController _heightController;
  late final TextEditingController _bubbleXController;
  late final TextEditingController _bubbleYController;
  late final TextEditingController _bubbleWidthController;
  late final TextEditingController _bubbleHeightController;
  late final TextEditingController _characterXController;
  late final TextEditingController _characterYController;
  late final TextEditingController _characterWidthController;
  late final TextEditingController _characterHeightController;
  late final TextEditingController _strokeWidthController;
  late final TextEditingController _fontMinController;
  late final TextEditingController _fontMaxController;
  late final TextEditingController _lineHeightController;
  late final TextEditingController _paddingController;
  late final TextEditingController _backgroundController;
  late final TextEditingController _bubbleFillController;
  late final TextEditingController _bubbleStrokeController;
  late final TextEditingController _textColorController;

  StevessrRenderParams _params = StevessrRenderParams.defaults();
  bool _isExporting = false;

  @override
  void initState() {
    super.initState();
    _characterAssets = StevessrCharacterAssets(assetLoader: widget.assetLoader);
    final p = _params;
    _textController = TextEditingController(text: p.text);
    _widthController = TextEditingController(text: '${p.width}');
    _heightController = TextEditingController(text: '${p.height}');
    _bubbleXController = _numberController(p.bubbleRect.x);
    _bubbleYController = _numberController(p.bubbleRect.y);
    _bubbleWidthController = _numberController(p.bubbleRect.width);
    _bubbleHeightController = _numberController(p.bubbleRect.height);
    _characterXController = _numberController(p.characterRect.x);
    _characterYController = _numberController(p.characterRect.y);
    _characterWidthController = _numberController(p.characterRect.width);
    _characterHeightController = _numberController(p.characterRect.height);
    _strokeWidthController = _numberController(p.bubbleStrokeWidth);
    _fontMinController = TextEditingController(text: '${p.fontMin}');
    _fontMaxController = TextEditingController(text: '${p.fontMax}');
    _lineHeightController = _numberController(p.lineHeight);
    _paddingController = _numberController(p.padding);
    _backgroundController = TextEditingController(
      text: _colorHex(p.background),
    );
    _bubbleFillController = TextEditingController(
      text: _colorHex(p.bubbleFill),
    );
    _bubbleStrokeController = TextEditingController(
      text: _colorHex(p.bubbleStroke),
    );
    _textColorController = TextEditingController(text: _colorHex(p.textColor));
  }

  @override
  void didUpdateWidget(StevessrGeneratorPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetLoader != widget.assetLoader) {
      _characterAssets = StevessrCharacterAssets(assetLoader: widget.assetLoader);
      _repaintBoundaryKey = GlobalKey();
    }
  }

  TextEditingController _numberController(num value) {
    return TextEditingController(text: _formatNumber(value.toDouble()));
  }

  @override
  void dispose() {
    for (final controller in [
      _textController,
      _widthController,
      _heightController,
      _bubbleXController,
      _bubbleYController,
      _bubbleWidthController,
      _bubbleHeightController,
      _characterXController,
      _characterYController,
      _characterWidthController,
      _characterHeightController,
      _strokeWidthController,
      _fontMinController,
      _fontMaxController,
      _lineHeightController,
      _paddingController,
      _backgroundController,
      _bubbleFillController,
      _bubbleStrokeController,
      _textColorController,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _setParams(StevessrRenderParams params) {
    // JPEG cannot preserve alpha. Switching to a transparent canvas/background
    // keeps the user's transparent image instead of silently flattening it.
    final normalized = params.normalized();
    final safe =
        normalized.format == StevessrFormat.jpeg &&
            (normalized.transparent || normalized.background.a < 1)
        ? normalized.copyWith(format: StevessrFormat.png)
        : normalized;
    setState(() {
      if (safe.character != _params.character ||
          safe.expression != _params.expression) {
        // 切换立绘时让等待中的截图失效，避免截取另一角色或表情。
        _repaintBoundaryKey = GlobalKey();
      }
      _params = safe;
    });
  }

  void _setText(String value) {
    _setParams(_params.copyWith(text: value));
  }

  void _setBubbleContent(StevessrBubbleContent value) {
    final hasImage =
        _params.bubbleImageBytes != null &&
        _params.bubbleImageBytes!.isNotEmpty;
    if (value == StevessrBubbleContent.image && !hasImage) {
      _pickBubbleImage();
      return;
    }
    _setParams(_params.copyWith(bubbleContent: value));
  }

  Future<void> _pickBubbleImage() async {
    PlatformFile? file;
    try {
      file = await FilePicker.pickFile(type: FileType.image);
    } catch (error) {
      if (mounted) {
        _showMessage('${context.l10n.imageLoadFailed}: $error');
      }
      return;
    }
    if (!mounted) return;
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    if (bytes.isEmpty || bytes.length > _maxBubbleImageBytes) {
      _showMessage(bytes.isEmpty
          ? context.l10n.imageLoadFailed
          : context.l10n.imageTooLarge);
      return;
    }

    _setParams(
      _params.copyWith(
        bubbleContent: StevessrBubbleContent.image,
        bubbleImageBytes: bytes,
        bubbleImageMimeType: _imageMimeType(file.extension),
      ),
    );
  }

  void _removeBubbleImage() {
    _setParams(
      _params.copyWith(
        bubbleContent: StevessrBubbleContent.text,
        clearBubbleImage: true,
      ),
    );
  }

  String _imageMimeType(String? extension) {
    return switch (extension?.toLowerCase()) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      'bmp' => 'image/bmp',
      _ => 'image/png',
    };
  }

  Color? _parseColor(String value) {
    var hex = value.trim().replaceFirst('#', '');
    if (hex.length == 6) hex = 'ff$hex';
    if (hex.length != 8) return null;
    final parsed = int.tryParse(hex, radix: 16);
    return parsed == null ? null : Color(parsed);
  }

  String _colorHex(Color color) {
    int channel(double value) => (value * 255).round().clamp(0, 255).toInt();
    String hex(int value) => value.toRadixString(16).padLeft(2, '0');
    return '#${hex(channel(color.a))}${hex(channel(color.r))}${hex(channel(color.g))}${hex(channel(color.b))}';
  }

  String _formatNumber(double value) {
    if (value == value.roundToDouble()) return value.toInt().toString();
    return value.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');
  }

  int? _parseInt(String value) => int.tryParse(value.trim());

  double? _parseDouble(String value) => double.tryParse(value.trim());

  // Pixel-size changes preserve the composition and both objects' aspect
  // ratios. Letterbox the old canvas when the target aspect ratio changes.
  // Viewport zoom/pan is intentionally not part of the export parameters.
  StevessrRect _scaledRect(
    StevessrRect rect,
    double scale,
    double offsetX,
    double offsetY,
  ) {
    return StevessrRect(
      x: rect.x * scale + offsetX,
      y: rect.y * scale + offsetY,
      width: rect.width * scale,
      height: rect.height * scale,
    );
  }

  void _resizeCanvas(int width, int height, {bool syncSizeFields = false}) {
    if (width < _minCanvasDimension ||
        height < _minCanvasDimension ||
        width > _maxCanvasDimension ||
        height > _maxCanvasDimension) {
      return;
    }
    final previous = _params;
    if (previous.width == width && previous.height == height) {
      if (syncSizeFields) _syncSizeFields();
      return;
    }
    final scale = math.min(width / previous.width, height / previous.height);
    final offsetX = (width - previous.width * scale) / 2;
    final offsetY = (height - previous.height * scale) / 2;
    _setParams(
      previous.copyWith(
        width: width,
        height: height,
        bubbleRect: _scaledRect(previous.bubbleRect, scale, offsetX, offsetY),
        characterRect: _scaledRect(
          previous.characterRect,
          scale,
          offsetX,
          offsetY,
        ),
        bubbleStrokeWidth: previous.bubbleStrokeWidth * scale,
        padding: previous.padding * scale,
        fontMin: (previous.fontMin * scale).round(),
        fontMax: (previous.fontMax * scale).round(),
      ),
    );
    _syncRectFields();
    _syncController(
      _strokeWidthController,
      _formatNumber(_params.bubbleStrokeWidth),
    );
    _syncController(_paddingController, _formatNumber(_params.padding));
    _syncController(_fontMinController, '${_params.fontMin}');
    _syncController(_fontMaxController, '${_params.fontMax}');
    if (syncSizeFields) _syncSizeFields();
  }

  void _updateSize({int? width, int? height}) {
    if (width == null && height == null) return;
    _resizeCanvas(width ?? _params.width, height ?? _params.height);
  }

  void _syncController(TextEditingController controller, String value) {
    if (controller.text == value) return;
    controller.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  void _syncSizeFields() {
    _syncController(_widthController, '${_params.width}');
    _syncController(_heightController, '${_params.height}');
  }

  void _syncRectFields() {
    final bubble = _params.bubbleRect;
    final character = _params.characterRect;
    _syncController(_bubbleXController, _formatNumber(bubble.x));
    _syncController(_bubbleYController, _formatNumber(bubble.y));
    _syncController(_bubbleWidthController, _formatNumber(bubble.width));
    _syncController(_bubbleHeightController, _formatNumber(bubble.height));
    _syncController(_characterXController, _formatNumber(character.x));
    _syncController(_characterYController, _formatNumber(character.y));
    _syncController(_characterWidthController, _formatNumber(character.width));
    _syncController(
      _characterHeightController,
      _formatNumber(character.height),
    );
  }

  void _dragBubble(StevessrRect rect) {
    _setParams(_params.copyWith(bubbleRect: rect));
    _syncRectFields();
  }

  void _dragCharacter(StevessrRect rect) {
    _setParams(_params.copyWith(characterRect: rect));
    _syncRectFields();
  }

  Widget _buildSizePresetSelector() {
    final current = '${_params.width}x${_params.height}';
    final presetKeys = _sizePresets
        .map((size) => '${size.$1}x${size.$2}')
        .toSet();
    return DropdownButtonFormField<String>(
      key: ValueKey('size-preset-$current'),
      initialValue: presetKeys.contains(current) ? current : 'custom',
      decoration: const InputDecoration(
        labelText: '生成尺寸（像素）',
      ),
      items: [
        for (final size in _sizePresets)
          DropdownMenuItem(
            value: '${size.$1}x${size.$2}',
            child: Text('${size.$1} × ${size.$2}'),
          ),
        const DropdownMenuItem(value: 'custom', child: Text('自定义尺寸（使用下方宽高）')),
      ],
      onChanged: (value) {
        if (value == null || value == 'custom') return;
        final parts = value.split('x');
        _resizeCanvas(
          int.parse(parts[0]),
          int.parse(parts[1]),
          syncSizeFields: true,
        );
      },
    );
  }

  void _updateBubbleRect() {
    final rect = _params.bubbleRect.copyWith(
      x: _parseDouble(_bubbleXController.text),
      y: _parseDouble(_bubbleYController.text),
      width: _parseDouble(_bubbleWidthController.text),
      height: _parseDouble(_bubbleHeightController.text),
    );
    _setParams(_params.copyWith(bubbleRect: rect));
  }

  void _updateCharacterRect() {
    final rect = _params.characterRect.copyWith(
      x: _parseDouble(_characterXController.text),
      y: _parseDouble(_characterYController.text),
      width: _parseDouble(_characterWidthController.text),
      height: _parseDouble(_characterHeightController.text),
    );
    _setParams(_params.copyWith(characterRect: rect));
  }

  Future<void> _save() async {
    await _export(save: true);
  }

  Future<void> _share() async {
    await _export(save: false);
  }

  Future<void> _insert() async {
    await _export(insert: true);
  }

  Future<void> _export({bool save = false, bool insert = false}) async {
    if (_isExporting) return;
    setState(() => _isExporting = true);
    try {
      final image = await StevessrExportService.render(
        // Direct insertion uses PNG regardless of export preference:
        // Discourse upload allowlists may reject SVG or AVIF, and PNG keeps alpha.
        params: insert ? _params.copyWith(format: StevessrFormat.png) : _params,
        repaintBoundaryKey: _repaintBoundaryKey,
        characterAssets: _characterAssets,
      );
      if (insert && widget.onInsert != null) {
        await widget.onInsert!(image);
        return;
      }
      if (save) {
        final callback = widget.onSave;
        if (callback != null) {
          await callback(image);
        } else {
          await StevessrExportService.save(image);
        }
      } else {
        final callback = widget.onShare;
        if (callback != null) {
          await callback(image);
        } else {
          await StevessrExportService.share(image);
        }
      }
    } catch (error) {
      if (mounted) {
        _showMessage('${context.l10n.renderFailed}: $error');
      }
    } finally {
      if (mounted) setState(() => _isExporting = false);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.title)),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 820;
          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: _buildPreviewArea(constraints.maxWidth * .58)),
                SizedBox(
                  width: math.min(420, constraints.maxWidth * .42),
                  child: _buildControls(),
                ),
              ],
            );
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 24),
            child: Column(
              children: [
                _buildPreviewArea(constraints.maxWidth),
                _buildControls(),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildPreviewArea(double availableWidth) {
    final previewWidth = math.min(math.max(240.0, availableWidth - 64), 560.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight.isFinite
            ? math.max(1.0, constraints.maxHeight - 48)
            : 480.0;
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Card(
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              height: height,
              child: StevessrInteractivePreview(
                params: _params,
                logicalWidth: previewWidth,
                repaintBoundaryKey: _repaintBoundaryKey,
                characterAssets: _characterAssets,
                onCharacterRectChanged: _dragCharacter,
                onBubbleRectChanged: _dragBubble,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildControls() {
    final l10n = context.l10n;
    return Card(
      margin: const EdgeInsets.fromLTRB(0, 16, 16, 16),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.description,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            InputFieldShell(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: TextField(
                controller: _textController,
                enabled: _params.bubbleContent == StevessrBubbleContent.text,
                minLines: 3,
                maxLines: 8,
                maxLength: 500,
                decoration: InputDecoration(labelText: l10n.text).withoutBorder(),
                onChanged: _setText,
              ),
            ),
            const SizedBox(height: 8),
            _buildBubbleContentControls(),
            _buildEnumDropdown<StevessrCharacter>(
              label: l10n.character,
              value: _params.character,
              values: StevessrCharacter.values,
              labelBuilder: (value) => value == StevessrCharacter.original
                  ? l10n.originalCharacter
                  : value.displayName,
              onChanged: (value) =>
                  _setParams(_params.copyWith(character: value)),
            ),
            const SizedBox(height: 8),
            if (_params.character.supportsExpression) ...[
              _buildEnumDropdown<StevessrExpression>(
                label: l10n.expression,
                value: _params.expression,
                values: _params.character.expressions,
                labelBuilder: _enumLabel,
                onChanged: (value) =>
                    _setParams(_params.copyWith(expression: value)),
              ),
              const SizedBox(height: 8),
            ],
            _buildEnumDropdown<StevessrBubble>(
              label: l10n.bubble,
              value: _params.bubble,
              values: StevessrBubble.values,
              labelBuilder: _enumLabel,
              onChanged: (value) => _setParams(_params.copyWith(bubble: value)),
            ),
            const SizedBox(height: 8),
            _buildEnumDropdown<StevessrFormat>(
              label: l10n.format,
              value: _params.format,
              values: StevessrFormat.values
                  .where(
                    (format) =>
                        format != StevessrFormat.jpeg ||
                        (!_params.transparent && _params.background.a == 1),
                  )
                  .toList(),
              labelBuilder: (value) => switch (value) {
                StevessrFormat.png => l10n.png,
                StevessrFormat.webp => l10n.webp,
                StevessrFormat.avif => 'AVIF',
                StevessrFormat.jpeg => 'JPEG',
                StevessrFormat.svg => l10n.svg,
              },
              onChanged: (value) => _setParams(_params.copyWith(format: value)),
            ),
            if (_params.format == StevessrFormat.webp ||
                _params.format == StevessrFormat.avif ||
                _params.format == StevessrFormat.jpeg) ...[
              const SizedBox(height: 8),
              Text('${l10n.quality}: ${_params.quality}%'),
              Slider(
                value: _params.quality.toDouble(),
                min: 20,
                max: 100,
                divisions: 80,
                label: '${_params.quality}%',
                onChanged: (value) =>
                    _setParams(_params.copyWith(quality: value.round())),
              ),
            ],
            const SizedBox(height: 8),
            _buildSizePresetSelector(),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildIntField(
                    controller: _widthController,
                    label: l10n.width,
                    onChanged: (value) => _updateSize(width: value),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildIntField(
                    controller: _heightController,
                    label: l10n.height,
                    onChanged: (value) => _updateSize(height: value),
                  ),
                ),
              ],
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.transparent),
              value: _params.transparent,
              onChanged: (value) =>
                  _setParams(_params.copyWith(transparent: value)),
            ),
            _buildColorField(
              controller: _backgroundController,
              label: l10n.background,
              onChanged: (value) => _changeColor(value, (color) {
                _setParams(_params.copyWith(background: color));
              }),
            ),
            _buildColorField(
              controller: _bubbleFillController,
              label: l10n.bubbleFill,
              onChanged: (value) => _changeColor(value, (color) {
                _setParams(_params.copyWith(bubbleFill: color));
              }),
            ),
            _buildColorField(
              controller: _bubbleStrokeController,
              label: l10n.bubbleStroke,
              onChanged: (value) => _changeColor(value, (color) {
                _setParams(_params.copyWith(bubbleStroke: color));
              }),
            ),
            _buildColorField(
              controller: _textColorController,
              label: l10n.textColor,
              onChanged: (value) => _changeColor(value, (color) {
                _setParams(_params.copyWith(textColor: color));
              }),
            ),
            _buildDoubleField(
              controller: _strokeWidthController,
              label: l10n.bubbleStroke,
              onChanged: (value) =>
                  _setParams(_params.copyWith(bubbleStrokeWidth: value)),
            ),
            const SizedBox(height: 8),
            _buildEnumDropdown<StevessrTail>(
              label: l10n.tail,
              value: _params.tail,
              values: StevessrTail.values,
              labelBuilder: (value) => switch (value) {
                StevessrTail.left => l10n.left,
                StevessrTail.right => l10n.right,
                StevessrTail.none => l10n.none,
              },
              onChanged: (value) => _setParams(_params.copyWith(tail: value)),
            ),
            const SizedBox(height: 8),
            _buildEnumDropdown<StevessrFont>(
              label: l10n.font,
              value: _params.font,
              values: StevessrFont.values,
              labelBuilder: (value) => switch (value) {
                StevessrFont.sans => l10n.sans,
                StevessrFont.serif => l10n.serif,
                StevessrFont.mono => l10n.mono,
                StevessrFont.rounded => l10n.rounded,
              },
              onChanged: (value) => _setParams(_params.copyWith(font: value)),
            ),
            const SizedBox(height: 8),
            _buildEnumDropdown<StevessrTextAlign>(
              label: l10n.align,
              value: _params.align,
              values: StevessrTextAlign.values,
              labelBuilder: (value) => switch (value) {
                StevessrTextAlign.left => l10n.left,
                StevessrTextAlign.center => l10n.center,
                StevessrTextAlign.right => l10n.right,
              },
              onChanged: (value) => _setParams(_params.copyWith(align: value)),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildIntField(
                    controller: _fontMinController,
                    label: l10n.fontMin,
                    onChanged: (value) =>
                        _setParams(_params.copyWith(fontMin: value)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildIntField(
                    controller: _fontMaxController,
                    label: l10n.fontMax,
                    onChanged: (value) =>
                        _setParams(_params.copyWith(fontMax: value)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildDoubleField(
                    controller: _lineHeightController,
                    label: l10n.lineHeight,
                    onChanged: (value) =>
                        _setParams(_params.copyWith(lineHeight: value)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildDoubleField(
                    controller: _paddingController,
                    label: l10n.padding,
                    onChanged: (value) =>
                        _setParams(_params.copyWith(padding: value)),
                  ),
                ),
              ],
            ),
            _buildPositionSection(),
            const SizedBox(height: 16),
            if (widget.onInsert != null) ...[
              FilledButton.icon(
                onPressed: _isExporting ? null : _insert,
                icon: const Icon(Icons.add_photo_alternate_rounded),
                label: Text(l10n.insert),
              ),
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _isExporting ? null : _save,
                    icon: const Icon(Icons.save_rounded),
                    label: Text(
                      _params.format == StevessrFormat.avif
                          ? '${l10n.save} (.avif)'
                          : l10n.save,
                    ),
                  ),
                ),
                if (widget.onShare != null ||
                    StevessrExportService.canShareFiles) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _isExporting ? null : _share,
                      icon: const Icon(Icons.share_rounded),
                      label: Text(l10n.share),
                    ),
                  ),
                ],
              ],
            ),
            if (_isExporting) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
              const SizedBox(height: 4),
              Center(child: Text(l10n.rendering)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBubbleContentControls() {
    final l10n = context.l10n;
    final imageBytes = _params.bubbleImageBytes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildEnumDropdown<StevessrBubbleContent>(
          label: l10n.bubbleContent,
          value: _params.bubbleContent,
          values: StevessrBubbleContent.values,
          labelBuilder: (value) => switch (value) {
            StevessrBubbleContent.text => l10n.text,
            StevessrBubbleContent.image => l10n.bubbleImage,
          },
          onChanged: _setBubbleContent,
        ),
        if (_params.bubbleContent == StevessrBubbleContent.image) ...[
          const SizedBox(height: 8),
          if (imageBytes != null && imageBytes.isNotEmpty)
            Container(
              height: 180,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
                borderRadius: context.shapes.borderRadius(12),
              ),
              child: Image.memory(
                imageBytes,
                fit: BoxFit.contain,
                errorBuilder: (context, error, stackTrace) =>
                    Center(child: Text(l10n.imageLoadFailed)),
              ),
            ),
          if (imageBytes != null && imageBytes.isNotEmpty)
            const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _isExporting ? null : _pickBubbleImage,
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  label: Text(
                    imageBytes == null || imageBytes.isEmpty
                        ? l10n.chooseImage
                        : l10n.replaceImage,
                  ),
                ),
              ),
              if (imageBytes != null && imageBytes.isNotEmpty) ...[
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: _isExporting ? null : _removeBubbleImage,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(l10n.removeImage),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildPositionSection() {
    final l10n = context.l10n;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(l10n.position),
      children: [
        _buildRectFields(
          title: l10n.bubble,
          xController: _bubbleXController,
          yController: _bubbleYController,
          widthController: _bubbleWidthController,
          heightController: _bubbleHeightController,
          onChanged: _updateBubbleRect,
        ),
        const SizedBox(height: 8),
        _buildRectFields(
          title: l10n.expression,
          xController: _characterXController,
          yController: _characterYController,
          widthController: _characterWidthController,
          heightController: _characterHeightController,
          onChanged: _updateCharacterRect,
        ),
      ],
    );
  }

  Widget _buildRectFields({
    required String title,
    required TextEditingController xController,
    required TextEditingController yController,
    required TextEditingController widthController,
    required TextEditingController heightController,
    required VoidCallback onChanged,
  }) {
    final l10n = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _buildDoubleField(
                controller: xController,
                label: l10n.bubbleX,
                onChanged: (_) => onChanged(),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildDoubleField(
                controller: yController,
                label: l10n.bubbleY,
                onChanged: (_) => onChanged(),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _buildDoubleField(
                controller: widthController,
                label: l10n.bubbleWidth,
                onChanged: (_) => onChanged(),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildDoubleField(
                controller: heightController,
                label: l10n.bubbleHeight,
                onChanged: (_) => onChanged(),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildColorField({
    required TextEditingController controller,
    required String label,
    required ValueChanged<String> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TextField(
        controller: controller,
        decoration: InputDecoration(
          labelText: label,
          prefixIcon: const Icon(Icons.palette_outlined),
        ),
        onChanged: onChanged,
      ),
    );
  }

  void _changeColor(String value, void Function(Color color) onValid) {
    final color = _parseColor(value);
    if (color != null) onValid(color);
  }

  Widget _buildIntField({
    required TextEditingController controller,
    required String label,
    required ValueChanged<int?> onChanged,
  }) {
    return TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(
        labelText: label,
      ),
      onChanged: (value) => onChanged(_parseInt(value)),
    );
  }

  Widget _buildDoubleField({
    required TextEditingController controller,
    required String label,
    required ValueChanged<double?> onChanged,
  }) {
    return TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(
        labelText: label,
      ),
      onChanged: (value) => onChanged(_parseDouble(value)),
    );
  }

  Widget _buildEnumDropdown<T>({
    required String label,
    required T value,
    required List<T> values,
    required String Function(T value) labelBuilder,
    required ValueChanged<T> onChanged,
  }) {
    return DropdownButtonFormField<T>(
      initialValue: value,
      decoration: InputDecoration(
        labelText: label,
      ),
      items: [
        for (final item in values)
          DropdownMenuItem<T>(value: item, child: Text(labelBuilder(item))),
      ],
      onChanged: (item) {
        if (item != null) onChanged(item);
      },
    );
  }

  String _enumLabel(Object value) {
    final name = value.toString().split('.').last;
    return name[0].toUpperCase() + name.substring(1);
  }
}
