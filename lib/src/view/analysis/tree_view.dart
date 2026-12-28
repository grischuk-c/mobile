import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/model/analysis/analysis_controller.dart';
import 'package:lichess_mobile/src/model/analysis/analysis_preferences.dart';
import 'package:lichess_mobile/src/model/analysis/game_review_controller.dart';
import 'package:lichess_mobile/src/view/analysis/game_review_view.dart';
import 'package:lichess_mobile/src/view/game/game_result_dialog.dart';
import 'package:lichess_mobile/src/widgets/pgn.dart';
import 'package:lichess_mobile/src/widgets/variations_bar.dart';
import 'package:material_ui/material_ui.dart';

class const AnalysisTreeView(final AnalysisOptions options) extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctrlProvider = analysisControllerProvider(options);

    final analysisState = ref.watch(ctrlProvider).requireValue;
    final prefs = ref.watch(analysisPreferencesProvider);
    final reviewSummary = ref.watch(
      gameReviewControllerProvider(options).select((s) => s.summary),
    );
    // enable computer analysis takes effect here only if it's a lichess game
    final enableServerAnalysis = !options.isLichessGameAnalysis || prefs.enableServerAnalysis;
    final showAnnotations = (enableServerAnalysis || reviewSummary != null) && prefs.showAnnotations;
    final currentNode =
        analysisState.root.branchesOn(analysisState.currentPath).lastOrNull ?? analysisState.root;
    return MovesWithVariationsBar(
      currentNode: currentNode,
      currentPath: analysisState.currentPath,
      showAnnotations: showAnnotations,
      onJump: (path) => ref.read(ctrlProvider.notifier).userJump(path),
      movesBuilder: (context, bottomPadding) => SingleChildScrollView(
        padding: EdgeInsets.only(bottom: bottomPadding),
        child: Column(
          children: [
            DebouncedPgnTreeView(
              root: analysisState.root,
              currentPath: analysisState.currentPath,
              livePath: analysisState.pathToLiveMove,
              pgnRootComments: analysisState.pgnRootComments,
              notifier: ref.read(ctrlProvider.notifier),
              // Avoid overlap with the divider of the analysis tab bar
              showTopDivider: false,
              shouldShowComputerAnalysis: enableServerAnalysis,
              shouldShowComments: enableServerAnalysis && prefs.showPgnComments,
              shouldShowAnnotations: showAnnotations,
              moveReviewBadges: reviewSummary != null
                  ? moveReviewBadgesFromSummary(reviewSummary)
                  : null,
              premovePaths: analysisState.forecast?.lines,
              displayMode: prefs.inlineNotation ? .inlineNotation : .twoColumn,
            ),
            if (analysisState.archivedGame != null)
              Padding(
                padding: const EdgeInsets.all(8.0),
                child: GameResult(game: analysisState.archivedGame!),
              ),
          ],
        ),
      ),
    );
  }
}
