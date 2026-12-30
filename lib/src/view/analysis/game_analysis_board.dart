import 'package:chessground/chessground.dart';
import 'package:dartchess/dartchess.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/model/analysis/analysis_controller.dart';
import 'package:lichess_mobile/src/model/analysis/analysis_preferences.dart';
import 'package:lichess_mobile/src/model/analysis/game_review_controller.dart';
import 'package:lichess_mobile/src/model/engine/position_evaluator.dart';
import 'package:lichess_mobile/src/model/settings/board_preferences.dart';
import 'package:lichess_mobile/src/view/analysis/analysis_board.dart';
import 'package:lichess_mobile/src/view/analysis/game_review_view.dart';

class const GameAnalysisBoard({
  required final AnalysisOptions options,
  required super.boardSize,
  super.boardRadius,
  final bool shouldReplaceChildOnUserMove = false,
}) extends AnalysisBoard {
  @override
  ConsumerState<GameAnalysisBoard> createState() => _GameAnalysisBoardState();
}

class _GameAnalysisBoardState()
    extends AnalysisBoardState<GameAnalysisBoard, AnalysisState, AnalysisPrefs> {
  @override
  AnalysisState? readCurrentState() => ref.read(analysisControllerProvider(widget.options)).value;

  @override
  void listenToStateChanges(void Function(AnalysisState? prev, AnalysisState? next) listener) =>
      ref.listenManual<AnalysisState?>(
        analysisControllerProvider(widget.options).select((v) => v.value),
        listener,
      );

  @override
  AnalysisState get analysisState =>
      ref.watch(analysisControllerProvider(widget.options)).requireValue;

  @override
  EngineEvaluationFilters get engineEvaluationFilters =>
      (context: analysisState.evaluationContext, path: analysisState.currentPath);

  @override
  String computeFen(AnalysisState state) => state.currentPosition.fen;

  @override
  AnalysisPrefs get analysisPrefs => ref.watch(analysisPreferencesProvider);

  @override
  bool get showEndgameGlyphs => !analysisState.currentNode.hasChild;

  @override
  bool get showAnnotations =>
      analysisState.isComputerAnalysisAllowed &&
      analysisState.isServerAnalysisEnabled &&
      analysisPrefs.showAnnotations;

  @override
  bool get suppressNagAnnotation {
    if (!analysisState.isComputerAnalysisAllowed || !analysisPrefs.showAnnotations) return false;
    final review = ref.watch(
      gameReviewControllerProvider(
        widget.options,
      ).select((s) => s.summary?.reviewsByPath[analysisState.currentPath]),
    );
    return review != null && moveQualityIcon(review.quality) != null;
  }

  @override
  Annotation? get extraAnnotation {
    if (!analysisState.isComputerAnalysisAllowed || !analysisPrefs.showAnnotations) return null;
    final review = ref.watch(
      gameReviewControllerProvider(
        widget.options,
      ).select((s) => s.summary?.reviewsByPath[analysisState.currentPath]),
    );
    return review != null ? moveQualityAnnotation(review.quality) : null;
  }

  @override
  void onUserMove(Move move) => ref
      .read(analysisControllerProvider(widget.options).notifier)
      .onUserMove(move, shouldReplace: widget.shouldReplaceChildOnUserMove);

  @override
  ISet<Shape> get extraShapes {
    final analysisState = ref.watch(analysisControllerProvider(widget.options)).requireValue;
    final pgnShapes = analysisState.pgnShapes.map((shape) => shape.chessground);
    final review = analysisState.isComputerAnalysisAllowed && analysisPrefs.showAnnotations
        ? ref.watch(
            gameReviewControllerProvider(
              widget.options,
            ).select((s) => s.summary?.reviewsByPath[analysisState.currentPath]),
          )
        : null;
    final sanMove = analysisState.currentNode.sanMove;
    final position = analysisState.currentPosition;
    final castleDestination = sanMove != null && sanMove.isCastles && position != null
        ? position.board.kingOf(position.turn.opposite)
        : null;
    final iconShape =
        review != null && moveQualityIcon(review.quality) != null && sanMove != null
        ? moveQualityIconShape(castleDestination ?? sanMove.move.to, review.quality)
        : null;
    return ISet({...pgnShapes, ?iconShape});
  }
}

extension on PgnCommentShape {
  Shape get chessground {
    final shapeColor = switch (color) {
      CommentShapeColor.green => ShapeColor.green,
      CommentShapeColor.red => ShapeColor.red,
      CommentShapeColor.blue => ShapeColor.blue,
      CommentShapeColor.yellow => ShapeColor.yellow,
    };
    return from != to
        ? Arrow(color: shapeColor.color, orig: from, dest: to)
        : Circle(color: shapeColor.color, orig: from);
  }
}
