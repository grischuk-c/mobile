import 'dart:math' as math;

import 'package:dartchess/dartchess.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:lichess_mobile/src/model/common/eval.dart';
import 'package:lichess_mobile/src/model/common/node.dart';
import 'package:lichess_mobile/src/model/common/uci.dart';
import 'package:meta/meta.dart';

/// Move quality grades modeled after chess-assistant's move classification.
enum MoveQuality(final String label, final String symbol) {
  brilliant('Brilliant', '!!'),
  great('Great', '!'),
  best('Best', '★'),
  excellent('Excellent', '✓'),
  good('Good', '•'),
  inaccuracy('Inaccuracy', '?!'),
  miss('Miss', '✗'),
  mistake('Mistake', '?'),
  blunder('Blunder', '??');
}

/// Converts a centipawn/mate evaluation from a player's POV into a win percentage in `[0, 100]`.
///
/// Mirrors `evalToWinPct` from chess-assistant:
/// `50 + 50 * (2 / (1 + exp(-0.00368208 * cp)) - 1)`.
double evalToWinPct(int? cp, int? mate) {
  if (mate != null) {
    return mate > 0 ? 100.0 : 0.0;
  }
  final score = (cp ?? 0).toDouble();
  final w = 50.0 + 50.0 * (2.0 / (1.0 + math.exp(-0.00368208 * score)) - 1.0);
  return w.clamp(0.0, 100.0);
}

/// Returns the win percentage of [eval] from [side]'s point of view.
double evalWinPctForSide(Eval eval, Side side) {
  final sign = side == .white ? 1 : -1;
  final cp = eval.cp != null ? eval.cp! * sign : null;
  final mate = eval.mate != null ? eval.mate! * sign : null;
  return evalToWinPct(cp, mate);
}

/// Converts [eval] into pawns from [side]'s point of view for threshold comparisons.
///
/// Mate scores map to a large finite magnitude so mate vs non-mate comparisons stay monotonic.
double evalPawnsForSide(Eval eval, Side side) {
  final sign = side == .white ? 1.0 : -1.0;
  if (eval.mate case final mate?) {
    return mate > 0 ? 100.0 * sign : -100.0 * sign;
  }
  return ((eval.cp ?? 0) / 100.0) * sign;
}

/// Computes chess.com-style per-move accuracy in `[0, 100]` from win percentages before and after.
///
/// Mirrors `moveAccuracy` from chess-assistant:
/// `103.1668 * exp(-0.04354 * winLoss) - 3.1669`.
double moveAccuracy(double winBefore, double winAfter) {
  final winLoss = math.max(0.0, winBefore - winAfter);
  final acc = 103.1668 * math.exp(-0.04354 * winLoss) - 3.1669;
  return acc.clamp(0.0, 100.0);
}

/// Returns the standard material count (P=1, N/B=3, R=5, Q=9) for [side] in [position].
int sideMaterial(Position position, Side side) {
  final board = position.board;
  return board.piecesOf(side, .pawn).size * 1 +
      board.piecesOf(side, .knight).size * 3 +
      board.piecesOf(side, .bishop).size * 3 +
      board.piecesOf(side, .rook).size * 5 +
      board.piecesOf(side, .queen).size * 9;
}

/// Classifies a move based on win-% loss and tactical/material flags.
///
/// Mirrors `classifyMove` from chess-assistant.
MoveQuality classifyMove({
  required double winLoss,
  required bool playedBest,
  required bool onlyGood,
  required bool sacrificed,
}) {
  if (playedBest && sacrificed) return .brilliant;
  if (playedBest && onlyGood) return .great;
  if (winLoss <= 0.5) return .best;
  if (winLoss <= 2.0) return .excellent;
  if (winLoss <= 5.0) return .good;
  if (winLoss <= 10.0) return .inaccuracy;
  if (winLoss <= 20.0) return .mistake;
  return .blunder;
}

/// Whether [evalBefore] is sufficiently better than [secondBestEvalBefore] to count as an
/// "only good move" (the condition for [MoveQuality.great]).
bool isOnlyGoodMove({
  required Eval evalBefore,
  required Eval? secondBestEvalBefore,
  required Side mover,
}) {
  if (secondBestEvalBefore == null) return false;
  final bestPawns = evalPawnsForSide(evalBefore, mover);
  final secondPawns = evalPawnsForSide(secondBestEvalBefore, mover);
  return (bestPawns - secondPawns) >= 1.5;
}

/// Whether the move played from [beforePosition] to [afterPosition] sacrificed material.
///
/// Because a player's own move cannot lose their own pieces immediately, this checks the material
/// balance after the opponent's reply ([afterReplyPosition]) when available — mirroring
/// chess-assistant's `(dAfter <= -2) && (dAfter < dBefore)` condition on real game lines.
bool isMaterialSacrifice({
  required Position beforePosition,
  required Position afterPosition,
  Position? afterReplyPosition,
  required Side mover,
}) {
  final opponent = mover.opposite;
  final diffBefore = sideMaterial(beforePosition, mover) - sideMaterial(beforePosition, opponent);
  final checkPos = afterReplyPosition ?? afterPosition;
  final diffAfter = sideMaterial(checkPos, mover) - sideMaterial(checkPos, opponent);
  return diffAfter <= -2 && diffAfter < diffBefore;
}

/// One reviewed mainline move.
@immutable
class MoveReview {
  const MoveReview({
    required this.ply,
    required this.path,
    required this.san,
    required this.mover,
    required this.quality,
    required this.winBefore,
    required this.winAfter,
    required this.winLoss,
    required this.accuracy,
    this.bestMove,
    this.checkedSecondBest = false,
  });

  final int ply;
  final UciPath path;
  final String san;
  final Side mover;
  final MoveQuality quality;
  final double winBefore;
  final double winAfter;
  final double winLoss;
  final double accuracy;
  final String? bestMove;
  final bool checkedSecondBest;
}

/// Grades a single move from its before/after positions and evaluations.
MoveReview gradeMove({
  required int ply,
  required UciPath path,
  required String san,
  required Position beforePosition,
  required Position afterPosition,
  Position? afterReplyPosition,
  required Side mover,
  required Eval evalBefore,
  required Eval evalAfter,
  Eval? bestEvalForOnlyGood,
  Eval? secondBestEvalBefore,
  String? bestMove,
}) {
  final winBefore = evalWinPctForSide(evalBefore, mover);
  final winAfter = evalWinPctForSide(evalAfter, mover);
  final winLoss = math.max(0.0, winBefore - winAfter);

  final playedBest = winLoss <= 0.5;
  final onlyGood = isOnlyGoodMove(
    evalBefore: bestEvalForOnlyGood ?? evalBefore,
    secondBestEvalBefore: secondBestEvalBefore,
    mover: mover,
  );
  final sacrificed = isMaterialSacrifice(
    beforePosition: beforePosition,
    afterPosition: afterPosition,
    afterReplyPosition: afterReplyPosition,
    mover: mover,
  );

  final quality = classifyMove(
    winLoss: winLoss,
    playedBest: playedBest,
    onlyGood: onlyGood,
    sacrificed: sacrificed,
  );

  return MoveReview(
    ply: ply,
    path: path,
    san: san,
    mover: mover,
    quality: quality,
    winBefore: winBefore,
    winAfter: winAfter,
    winLoss: winLoss,
    accuracy: moveAccuracy(winBefore, winAfter),
    bestMove: bestMove,
    checkedSecondBest: secondBestEvalBefore != null,
  );
}

/// Aggregated review statistics for one side.
@immutable
class SideReviewSummary {
  const SideReviewSummary({
    required this.counts,
    required this.accuracy,
    required this.totalMoves,
  });

  final IMap<MoveQuality, int> counts;
  final double? accuracy;
  final int totalMoves;

  int countOf(MoveQuality quality) => counts[quality] ?? 0;

  static SideReviewSummary fromReviews(Iterable<MoveReview> reviews) {
    final counts = <MoveQuality, int>{};
    double accSum = 0.0;
    int total = 0;

    for (final review in reviews) {
      counts[review.quality] = (counts[review.quality] ?? 0) + 1;
      accSum += review.accuracy;
      total++;
    }

    return SideReviewSummary(
      counts: counts.lock,
      accuracy: total > 0 ? accSum / total : null,
      totalMoves: total,
    );
  }
}

/// Complete post-game review summary across the mainline.
@immutable
class GameReviewSummary {
  const GameReviewSummary({
    required this.white,
    required this.black,
    required this.reviewsByPath,
    required this.usedServerAnalysis,
  });

  final SideReviewSummary white;
  final SideReviewSummary black;
  final IMap<UciPath, MoveReview> reviewsByPath;
  final bool usedServerAnalysis;

  factory GameReviewSummary.fromReviews(
    Iterable<MoveReview> reviews, {
    required bool usedServerAnalysis,
  }) {
    final byPath = <UciPath, MoveReview>{};
    final whiteReviews = <MoveReview>[];
    final blackReviews = <MoveReview>[];

    for (final review in reviews) {
      byPath[review.path] = review;
      if (review.mover == .white) {
        whiteReviews.add(review);
      } else {
        blackReviews.add(review);
      }
    }

    return GameReviewSummary(
      white: SideReviewSummary.fromReviews(whiteReviews),
      black: SideReviewSummary.fromReviews(blackReviews),
      reviewsByPath: byPath.lock,
      usedServerAnalysis: usedServerAnalysis,
    );
  }
}

/// A mainline move paired with its tree path and positions before and after the move.
@immutable
class MainlineStep {
  const MainlineStep({
    required this.ply,
    required this.path,
    required this.branch,
    required this.beforePosition,
    required this.afterPosition,
    required this.mover,
  });

  final int ply;
  final UciPath path;
  final ViewBranch branch;
  final Position beforePosition;
  final Position afterPosition;
  final Side mover;
}

/// Extracts the ordered mainline steps from [root].
List<MainlineStep> collectMainlineSteps(ViewRoot root) {
  final steps = <MainlineStep>[];
  Position before = root.position;
  UciPath path = UciPath.empty;

  for (final branch in root.mainline) {
    final nextPath = path + branch.id;
    steps.add(
      MainlineStep(
        ply: branch.position.ply,
        path: nextPath,
        branch: branch,
        beforePosition: before,
        afterPosition: branch.position,
        mover: before.turn,
      ),
    );
    before = branch.position;
    path = nextPath;
  }

  return steps;
}

/// Result of the instant server-analysis pass.
@immutable
class ServerEvalPassResult {
  const ServerEvalPassResult({
    required this.reviews,
    required this.hasServerEvals,
    required this.greatCandidateIndices,
    required this.missingEvalIndices,
  });

  final IMap<UciPath, MoveReview> reviews;
  final bool hasServerEvals;

  /// Indices into [collectMainlineSteps] where the move qualified as `best` and should be checked
  /// with local Stockfish (`multiPv: 2`) to detect [MoveQuality.great].
  final IList<int> greatCandidateIndices;

  /// Indices into [collectMainlineSteps] whose before or after evaluation is missing.
  final IList<int> missingEvalIndices;
}

/// Extracts an [ExternalEval] for a mainline node, synthesizing checkmate evals when omitted.
ExternalEval? serverEvalForPosition(ViewBranch branch) {
  final eval = branch.serverEval;
  if (eval != null && eval.hasEval) return eval;
  if (branch.position.isCheckmate) {
    return ExternalEval(cp: null, mate: branch.position.turn == .white ? -1 : 1);
  }
  if (branch.position.isStalemate || branch.position.isInsufficientMaterial) {
    return const ExternalEval(cp: 0, mate: null);
  }
  return null;
}

/// Performs the instant Pass 1 classification using Lichess server evaluations on [steps].
///
/// The initial position (before ply 1) rarely carries a server eval in PGN comments, so a mild
/// opening baseline (`+0.25` for White, matching Lichess's standard starting eval) is used when
/// step 0 starts from [Chess.initial] and at least one server eval exists in the game.
ServerEvalPassResult buildServerEvalPass(List<MainlineStep> steps) {
  final hasServerEvals = steps.any((step) => step.branch.serverEval?.hasEval == true);
  if (!hasServerEvals) {
    return ServerEvalPassResult(
      reviews: const IMapConst({}),
      hasServerEvals: false,
      greatCandidateIndices: const IListConst([]),
      missingEvalIndices: List<int>.generate(steps.length, (i) => i).lock,
    );
  }

  final reviews = <UciPath, MoveReview>{};
  final greatCandidates = <int>[];
  final missingEvals = <int>[];

  for (int i = 0; i < steps.length; i++) {
    final step = steps[i];
    final evalBefore = i == 0
        ? (step.beforePosition == Chess.initial ? const ExternalEval(cp: 25, mate: null) : null)
        : serverEvalForPosition(steps[i - 1].branch);
    final evalAfter = serverEvalForPosition(step.branch);

    if (evalBefore == null || evalAfter == null) {
      missingEvals.add(i);
      continue;
    }

    final review = gradeMove(
      ply: step.ply,
      path: step.path,
      san: step.branch.sanMove.san,
      beforePosition: step.beforePosition,
      afterPosition: step.afterPosition,
      afterReplyPosition: i + 1 < steps.length ? steps[i + 1].afterPosition : null,
      mover: step.mover,
      evalBefore: evalBefore,
      evalAfter: evalAfter,
      bestMove: evalBefore.bestMove,
    );

    reviews[step.path] = review;
    if (review.quality == .best) {
      greatCandidates.add(i);
    }
  }

  return ServerEvalPassResult(
    reviews: reviews.lock,
    hasServerEvals: true,
    greatCandidateIndices: greatCandidates.lock,
    missingEvalIndices: missingEvals.lock,
  );
}
