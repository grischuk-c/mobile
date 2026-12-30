import 'dart:math' as math;

import 'package:chessground/chessground.dart';
import 'package:dartchess/dartchess.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/model/analysis/analysis_controller.dart';
import 'package:lichess_mobile/src/model/analysis/game_review.dart';
import 'package:lichess_mobile/src/model/analysis/game_review_controller.dart';
import 'package:lichess_mobile/src/model/common/uci.dart';
import 'package:lichess_mobile/src/styles/lichess_colors.dart';
import 'package:lichess_mobile/src/styles/styles.dart';
import 'package:material_ui/material_ui.dart';

/// Color associated with each [MoveQuality], matching chess-assistant's grading palette.
Color moveQualityColor(MoveQuality quality) => switch (quality) {
  .brilliant => const Color(0xFF00C7C7),
  .great => const Color(0xFF4C8CF2),
  .best => LichessColors.green,
  .excellent => const Color(0xFF66BA6B),
  .good => const Color(0xFF26A69A),
  .book => const Color(0xFFA88865),
  .inaccuracy => LichessColors.inaccuracy,
  .miss => const Color(0xFFF27333),
  .mistake => LichessColors.mistake,
  .blunder => LichessColors.blunder,
};

/// Chessground board [Annotation] for a [MoveQuality].
///
/// [MoveQuality.book] and [MoveQuality.excellent] use [moveQualityIconShape] instead so they can
/// render crisp vector icons.
Annotation? moveQualityAnnotation(MoveQuality quality) => quality == .book || quality == .excellent
    ? null
    : Annotation(symbol: quality.symbol, color: moveQualityColor(quality));

/// Optional vector icon for [MoveQuality] grades that render an icon badge instead of text.
IconData? moveQualityIcon(MoveQuality quality) => switch (quality) {
  .book => Icons.menu_book_rounded,
  .excellent => Icons.thumb_up_rounded,
  _ => null,
};

/// Chessground board badge rendering a white vector icon on a colored circle.
CustomShape moveQualityIconShape(Square square, MoveQuality quality) => CustomShape(
  orig: square,
  scale: 0.5,
  child: FractionalTranslation(
    translation: const Offset(0.82, -0.84),
    child: Container(
      decoration: BoxDecoration(color: moveQualityColor(quality), shape: .circle),
      padding: const EdgeInsets.all(6.0),
      child: FittedBox(
        child: Icon(
          moveQualityIcon(quality)!,
          color: Colors.white,
          semanticLabel: '${quality.label} move',
        ),
      ),
    ),
  ),
);

/// Maps mainline paths to lightweight annotation badges for `DebouncedPgnTreeView`.
IMap<UciPath, ({String symbol, Color color})> moveReviewBadgesFromSummary(
  GameReviewSummary summary,
) {
  return IMap({
    for (final entry in summary.reviewsByPath.entries)
      entry.key: (symbol: entry.value.quality.symbol, color: moveQualityColor(entry.value.quality)),
  });
}

const _displayedQualities = [
  MoveQuality.brilliant,
  MoveQuality.great,
  MoveQuality.best,
  MoveQuality.excellent,
  MoveQuality.good,
  MoveQuality.book,
  MoveQuality.inaccuracy,
  MoveQuality.mistake,
  MoveQuality.miss,
  MoveQuality.blunder,
];

/// Card displaying hybrid post-game review controls, progress, accuracy, and move grade counts.
class const GameReviewCard({required final AnalysisOptions options, super.key})
    extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final reviewState = ref.watch(gameReviewControllerProvider(options));
    final analysisState = ref.watch(analysisControllerProvider(options)).value;
    if (analysisState == null || !analysisState.isComputerAnalysisAllowed) {
      return const SizedBox.shrink();
    }

    final summary = reviewState.summary;
    final notifier = ref.read(gameReviewControllerProvider(options).notifier);
    final analysisNotifier = ref.read(analysisControllerProvider(options).notifier);

    void jumpToQuality(MoveQuality quality, bool isWhite) {
      if (summary == null) return;
      final matches =
          summary.reviewsByPath.values
              .where((r) => r.quality == quality && (r.mover == .white) == isWhite)
              .toList()
            ..sort((a, b) => a.ply.compareTo(b.ply));
      if (matches.isEmpty) return;

      final currentPly = analysisState.currentPosition.ply;
      final next = matches.firstWhere((r) => r.ply > currentPly, orElse: () => matches.first);
      analysisNotifier.userJump(next.path);
    }

    final modeLabel = summary == null
        ? (reviewState.isFullLocalFallback ? 'SF 19 local' : null)
        : (summary.usedServerAnalysis ? 'Server + SF 19' : 'SF 19 local');

    final progressLabel = reviewState.isFullLocalFallback
        ? 'Analyzing moves with Stockfish 19… ${reviewState.reviewedCount}/${reviewState.totalCount}'
        : 'Checking Great moves with Stockfish 19… ${reviewState.reviewedCount}/${reviewState.totalCount}';

    final subtleColor = textShade(context, Styles.subtitleOpacity);

    return Center(
      child: SizedBox(
        width: math.min(MediaQuery.widthOf(context), 500),
        child: Card(
          margin: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
          child: Padding(
            padding: const EdgeInsets.all(14.0),
            child: Column(
              crossAxisAlignment: .stretch,
              mainAxisSize: .min,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 20,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8.0),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: .start,
                        children: [
                          Text(
                            'Game Review',
                            style: Theme.of(
                              context,
                            ).textTheme.titleMedium?.copyWith(fontWeight: .bold),
                          ),
                          if (modeLabel != null)
                            Text(
                              modeLabel,
                              style: Theme.of(
                                context,
                              ).textTheme.bodySmall?.copyWith(color: subtleColor),
                            ),
                        ],
                      ),
                    ),
                    if (reviewState.isRunning)
                      TextButton(onPressed: notifier.cancel, child: const Text('Cancel'))
                    else ...[
                      if (summary != null)
                        IconButton(
                          tooltip: 'Clear review',
                          onPressed: notifier.clear,
                          icon: const Icon(Icons.close, size: 20),
                        ),
                      FilledButton.tonal(
                        onPressed: () => notifier.runReview(),
                        child: Text(summary == null ? 'Run review' : 'Re-run'),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 8.0),
                Row(
                  children: [
                    Text(
                      'Depth',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: subtleColor),
                    ),
                    Expanded(
                      child: Slider(
                        value: reviewState.depth.toDouble(),
                        min: kGameReviewMinDepth.toDouble(),
                        max: kGameReviewMaxDepth.toDouble(),
                        divisions: kGameReviewMaxDepth - kGameReviewMinDepth,
                        label: '${reviewState.depth}',
                        onChanged: reviewState.isRunning
                            ? null
                            : (value) => notifier.setDepth(value.round()),
                      ),
                    ),
                    SizedBox(
                      width: 28,
                      child: Text(
                        '${reviewState.depth}',
                        textAlign: .end,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontWeight: .bold),
                      ),
                    ),
                  ],
                ),
                if (reviewState.isRunning) ...[
                  const SizedBox(height: 10.0),
                  LinearProgressIndicator(value: reviewState.progress),
                  const SizedBox(height: 6.0),
                  Text(
                    progressLabel,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: subtleColor),
                  ),
                ],
                if (reviewState.status == .error && reviewState.errorMessage != null) ...[
                  const SizedBox(height: 8.0),
                  Text(
                    reviewState.errorMessage!,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.error),
                  ),
                ],
                if (summary != null) ...[
                  const SizedBox(height: 12.0),
                  const Divider(height: 1.0),
                  const SizedBox(height: 8.0),
                  Table(
                    defaultVerticalAlignment: .middle,
                    columnWidths: const {
                      0: FlexColumnWidth(1),
                      1: FlexColumnWidth(2),
                      2: FlexColumnWidth(1),
                    },
                    children: [
                      TableRow(
                        children: [
                          Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 3.0),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: const BorderRadius.all(Radius.circular(6.0)),
                                border: Border.all(color: Colors.grey.shade400),
                              ),
                              child: Text(
                                summary.white.accuracy != null
                                    ? '${summary.white.accuracy!.round()}%'
                                    : '—',
                                style: const TextStyle(
                                  fontWeight: .bold,
                                  fontSize: 15,
                                  color: Colors.black,
                                ),
                              ),
                            ),
                          ),
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6.0),
                              child: Text(
                                'Accuracy',
                                style: Theme.of(
                                  context,
                                ).textTheme.bodySmall?.copyWith(color: subtleColor),
                              ),
                            ),
                          ),
                          Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 3.0),
                              decoration: BoxDecoration(
                                color: Colors.black,
                                borderRadius: const BorderRadius.all(Radius.circular(6.0)),
                                border: Border.all(color: Colors.grey.shade700),
                              ),
                              child: Text(
                                summary.black.accuracy != null
                                    ? '${summary.black.accuracy!.round()}%'
                                    : '—',
                                style: const TextStyle(
                                  fontWeight: .bold,
                                  fontSize: 15,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      TableRow(
                        children: [
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.only(top: 6.0, bottom: 4.0),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10.0,
                                  vertical: 3.0,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: const BorderRadius.all(Radius.circular(6.0)),
                                  border: Border.all(color: Colors.grey.shade400),
                                ),
                                child: Text(
                                  summary.white.estimatedRating != null
                                      ? '${summary.white.estimatedRating}'
                                      : '—',
                                  style: const TextStyle(
                                    fontWeight: .bold,
                                    fontSize: 14,
                                    color: Colors.black,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6.0),
                              child: Text(
                                'Est. Rating',
                                style: Theme.of(
                                  context,
                                ).textTheme.bodySmall?.copyWith(color: subtleColor),
                              ),
                            ),
                          ),
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.only(top: 6.0, bottom: 4.0),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10.0,
                                  vertical: 3.0,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black,
                                  borderRadius: const BorderRadius.all(Radius.circular(6.0)),
                                  border: Border.all(color: Colors.grey.shade700),
                                ),
                                child: Text(
                                  summary.black.estimatedRating != null
                                      ? '${summary.black.estimatedRating}'
                                      : '—',
                                  style: const TextStyle(
                                    fontWeight: .bold,
                                    fontSize: 14,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      for (final quality in _displayedQualities)
                        TableRow(
                            children: [
                              InkWell(
                                borderRadius: const BorderRadius.all(Radius.circular(6.0)),
                                onTap: summary.white.countOf(quality) > 0
                                    ? () => jumpToQuality(quality, true)
                                    : null,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 6.0),
                                  child: Center(
                                    child: Text(
                                      '${summary.white.countOf(quality)}',
                                      style: TextStyle(
                                        fontWeight: summary.white.countOf(quality) > 0
                                            ? .bold
                                            : .normal,
                                        color: summary.white.countOf(quality) > 0
                                            ? moveQualityColor(quality)
                                            : subtleColor,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 4.0),
                                child: Row(
                                  mainAxisAlignment: .center,
                                  children: [
                                    Container(
                                      width: 24,
                                      height: 20,
                                      alignment: .center,
                                      decoration: BoxDecoration(
                                        color: moveQualityColor(quality),
                                        borderRadius: const BorderRadius.all(Radius.circular(10.0)),
                                      ),
                                      child: moveQualityIcon(quality) != null
                                          ? Icon(
                                              moveQualityIcon(quality)!,
                                              color: Colors.white,
                                              size: 13,
                                            )
                                          : Text(
                                              quality.symbol,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 11,
                                                fontWeight: .bold,
                                              ),
                                            ),
                                    ),
                                    const SizedBox(width: 8.0),
                                    SizedBox(
                                      width: 78,
                                      child: Text(
                                        quality.label,
                                        overflow: .ellipsis,
                                        style: Theme.of(context).textTheme.bodyMedium,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              InkWell(
                                borderRadius: const BorderRadius.all(Radius.circular(6.0)),
                                onTap: summary.black.countOf(quality) > 0
                                    ? () => jumpToQuality(quality, false)
                                    : null,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 6.0),
                                  child: Center(
                                    child: Text(
                                      '${summary.black.countOf(quality)}',
                                      style: TextStyle(
                                        fontWeight: summary.black.countOf(quality) > 0
                                            ? .bold
                                            : .normal,
                                        color: summary.black.countOf(quality) > 0
                                            ? moveQualityColor(quality)
                                            : subtleColor,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                    ],
                  ),
                ] else if (!reviewState.isRunning) ...[
                  const SizedBox(height: 6.0),
                  Text(
                    'Grades every move from Brilliant to Blunder using Lichess server analysis '
                    'and targeted Stockfish 19 checks.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: subtleColor),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
