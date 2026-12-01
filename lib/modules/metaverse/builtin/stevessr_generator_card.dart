import 'package:app_icons/app_icons.dart';
import 'package:common_ui/common_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/s.dart';
import '../core/metaverse_service.dart';
import 'stevessr_generator_service.dart';

/// StevesSR 表情包服务的已开启卡片。
class StevessrGeneratorCard extends StatelessWidget {
  const StevessrGeneratorCard({super.key, required this.host});

  final MetaverseCardHost host;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final l10n = context.l10n;
    final shape = RoundedSuperellipseBorder(
      borderRadius: context.shapes.borderRadius(24),
    );
    return Card(
      color: scheme.surfaceContainerHigh,
      shape: shape,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: ShapeDecoration(
                    color: scheme.tertiaryContainer,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: context.shapes.borderRadius(14),
                    ),
                  ),
                  child: Icon(
                    Symbols.emoji_emotions_rounded,
                    size: 24,
                    color: scheme.onTertiaryContainer,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.metaverse_stevessrService,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        l10n.metaverse_stevessrDesc,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: host.isProcessing
                    ? null
                    : () => StevessrGeneratorMetaverseService.open(context),
                icon: const Icon(Symbols.image_rounded, size: 18),
                label: Text(l10n.metaverse_stevessrOpen),
              ),
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: host.isProcessing ? null : host.onReauthorize,
                  child: Text(l10n.common_reAuth),
                ),
                const SizedBox(width: 4),
                TextButton(
                  onPressed: host.isProcessing ? null : host.onDisable,
                  child: Text(l10n.metaverse_pluginDisable),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
