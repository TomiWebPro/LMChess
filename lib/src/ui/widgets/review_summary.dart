import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../review/quality.dart';
import '../../review/wintr_review.dart' show ReviewReport;
import '../backend/review_resolver.dart' show qualityMarkFor;
import 'boards.dart' show qualityColorFor;

/// Compares accuracy and move ratings across the two sides.
class ReviewSummary extends StatelessWidget {
  const ReviewSummary({super.key, required this.report});

  final ReviewReport report;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final whiteCounts = <MoveQuality, int>{};
    final blackCounts = <MoveQuality, int>{};
    for (final move in report.moves) {
      final quality = move.assessment.quality;
      if (!move.supported || quality == MoveQuality.unsupported) continue;
      final counts = move.moverIsWhite ? whiteCounts : blackCounts;
      counts.update(quality, (count) => count + 1, ifAbsent: () => 1);
    }
    final tiers = [
      for (final quality in MoveQuality.values)
        if (whiteCounts.containsKey(quality) ||
            blackCounts.containsKey(quality))
          (
            quality: quality,
            white: whiteCounts[quality] ?? 0,
            black: blackCounts[quality] ?? 0,
          ),
    ];
    final rated = tiers.fold(
      0,
      (total, tier) => total + tier.white + tier.black,
    );
    final largestCount = tiers.fold(
      1,
      (largest, tier) => math.max(largest, math.max(tier.white, tier.black)),
    );
    final total = report.moves.length;
    final coverage = rated == 0
        ? 'No rated moves'
        : rated == total
        ? '$rated ${rated == 1 ? 'move' : 'moves'} rated'
        : '$rated of $total moves rated';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: LayoutBuilder(
          builder: (context, region) {
            final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
            final drawBars = region.maxWidth >= 320 * scale;
            final labelWidth = math.min(region.maxWidth * 0.48, 134 * scale);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('Summary', style: theme.textTheme.titleSmall),
                    Text(
                      coverage,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                if (tiers.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.surfaceContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          Expanded(child: _accuracy(context, white: true)),
                          SizedBox(
                            width: labelWidth,
                            child: Text(
                              'Accuracy',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.labelLarge,
                            ),
                          ),
                          Expanded(child: _accuracy(context, white: false)),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  for (final (index, tier) in tiers.indexed)
                    Semantics(
                      container: true,
                      excludeSemantics: true,
                      label:
                          '${qualityDisplayName(tier.quality)}, '
                          'White ${tier.white}, Black ${tier.black}',
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: index.isOdd ? colors.surfaceContainer : null,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: _count(
                                  context,
                                  tier.quality,
                                  tier.white,
                                  largestCount,
                                  white: true,
                                  drawBar: drawBars,
                                ),
                              ),
                              SizedBox(
                                width: math.max(0, labelWidth - 16),
                                child: Text(
                                  qualityDisplayName(tier.quality),
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.labelLarge,
                                ),
                              ),
                              Expanded(
                                child: _count(
                                  context,
                                  tier.quality,
                                  tier.black,
                                  largestCount,
                                  white: false,
                                  drawBar: drawBars,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _accuracy(BuildContext context, {required bool white}) {
    final theme = Theme.of(context);
    final side = white ? 'White' : 'Black';
    final score = white ? report.whiteAccuracy : report.blackAccuracy;
    final value = score == null ? '—' : '${score.toStringAsFixed(1)}%';
    return Semantics(
      label: '$side accuracy, ${score == null ? 'unavailable' : value}',
      excludeSemantics: true,
      child: Column(
        children: [
          Text(side, style: theme.textTheme.labelMedium),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _count(
    BuildContext context,
    MoveQuality quality,
    int count,
    int largestCount, {
    required bool white,
    required bool drawBar,
  }) {
    final theme = Theme.of(context);
    final color = qualityColorFor(
      qualityMarkFor(quality),
      brightness: theme.brightness,
    );
    final value = Text(
      '$count',
      style: theme.textTheme.labelMedium?.copyWith(
        color: drawBar ? null : color,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    if (!drawBar) {
      return Center(
        child: FittedBox(fit: BoxFit.scaleDown, child: value),
      );
    }
    return Row(
      textDirection: white ? TextDirection.rtl : TextDirection.ltr,
      children: [
        value,
        const SizedBox(width: 8),
        Expanded(
          child: FractionallySizedBox(
            alignment: white ? Alignment.centerRight : Alignment.centerLeft,
            widthFactor: count / largestCount,
            child: Container(
              height: 6,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
      ],
    );
  }
}
