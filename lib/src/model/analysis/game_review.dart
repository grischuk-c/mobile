import 'dart:math' as math;

import 'package:dartchess/dartchess.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:lichess_mobile/src/model/common/eval.dart';
import 'package:lichess_mobile/src/model/common/node.dart';
import 'package:lichess_mobile/src/model/common/uci.dart';
import 'package:meta/meta.dart';

/// Move quality grades modeled after Chess.com / chess-assistant move classification.
enum MoveQuality(final String label, final String symbol) {
  brilliant('Brilliant', '!!'),
  great('Great', '!'),
  best('Best', '★'),
  excellent('Excellent', '👍'),
  good('Good', '✓'),
  book('Book', 'B'),
  inaccuracy('Inaccuracy', '?!'),
  mistake('Mistake', '?'),
  miss('Miss', '✗'),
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

/// Standard piece value used for material and sacrifice checks.
int roleValue(Role role) => switch (role) {
  .pawn => 1,
  .knight => 3,
  .bishop => 3,
  .rook => 5,
  .queen => 9,
  .king => 0,
};

/// Returns the standard material count (P=1, N/B=3, R=5, Q=9) for [side] in [position].
int sideMaterial(Position position, Side side) {
  final board = position.board;
  return board.piecesOf(side, .pawn).size * 1 +
      board.piecesOf(side, .knight).size * 3 +
      board.piecesOf(side, .bishop).size * 3 +
      board.piecesOf(side, .rook).size * 5 +
      board.piecesOf(side, .queen).size * 9;
}

/// Returns the total number of legal moves available in [position].
int legalMoveCount(Position position) =>
    position.legalMoves.values.fold(0, (count, to) => count + to.size);

/// Returns all pieces of [side] attacking [target] in [board].
List<Piece> _attackersOf(Board board, Square target, Side side) {
  final result = <Piece>[];
  for (final sq in board.bySide(side).squares) {
    final piece = board.pieceAt(sq);
    if (piece == null) continue;
    if (attacks(piece, sq, board.occupied).has(target)) {
      result.add(piece);
    }
  }
  return result;
}

/// Whether [move] puts the moved minor/major piece genuinely en prise (Chess.com-style sacrifice).
///
/// Works for both accepted and declined sacrifices without waiting for future plies:
/// - The moved piece must be N, B, R, or Q (never king or pawn).
/// - Net value risked (`movedValue - capturedValue`) must be at least 2 points (so equal trades
///   like `Bxc6` or `Qxd5` are excluded).
/// - Either the destination square is undefended while attacked by the opponent, or it is attacked
///   by a non-king opponent piece worth at least 2 points less than the moved piece.
bool isOfferedPieceSacrifice({
  required Position beforePosition,
  required Position afterPosition,
  required Move? move,
  required Side mover,
}) {
  if (move is! NormalMove) return false;
  final movedPiece = afterPosition.board.pieceAt(move.to);
  if (movedPiece == null || movedPiece.color != mover) return false;
  final movedValue = roleValue(movedPiece.role);
  if (movedValue < 3) return false;

  final capturedPiece = beforePosition.board.pieceAt(move.to);
  final capturedValue = capturedPiece != null ? roleValue(capturedPiece.role) : 0;
  if (movedValue - capturedValue < 2) return false;

  final enemyAttackers = _attackersOf(afterPosition.board, move.to, mover.opposite);
  if (enemyAttackers.isEmpty) return false;

  final defenders = _attackersOf(afterPosition.board, move.to, mover);
  if (defenders.isEmpty) return true;

  for (final attacker in enemyAttackers) {
    if (attacker.role == .king) continue;
    if (movedValue - roleValue(attacker.role) >= 2) return true;
  }
  return false;
}

/// Classifies a move based on win-% loss and tactical/material flags.
///
/// Mirrors Chess.com's expected-points thresholds (matching `chess-assistant`) while also emitting
/// [MoveQuality.miss] when failing to punish an opponent's mistake/blunder.
MoveQuality classifyMove({
  required double winLoss,
  required bool playedBest,
  required bool onlyGood,
  required bool sacrificed,
  bool isMiss = false,
}) {
  if (playedBest && sacrificed) return .brilliant;
  if (playedBest && onlyGood) return .great;
  if (playedBest) return .best;
  if (winLoss <= 2.0) return .excellent;
  if (winLoss <= 5.0) return .good;
  if (winLoss <= 10.0) return .inaccuracy;
  if (isMiss) return .miss;
  if (winLoss <= 20.0) return .mistake;
  return .blunder;
}

/// Whether [evalBefore] is sufficiently better than [secondBestEvalBefore] to count as an
/// "only good move" (the condition for [MoveQuality.great]).
///
/// Uses a Chess.com-style win-% gap instead of raw centipawns: the 2nd-best move must lose at
/// least 10% win chance (a Mistake or worse), while excluding already-crushing positions where
/// the 2nd-best move still wins comfortably and already-lost positions.
bool isOnlyGoodMove({
  required Eval evalBefore,
  required Eval? secondBestEvalBefore,
  required Side mover,
}) {
  if (secondBestEvalBefore == null) return false;
  final bestWin = evalWinPctForSide(evalBefore, mover);
  final secondWin = evalWinPctForSide(secondBestEvalBefore, mover);
  return (bestWin - secondWin) >= 10.0 && bestWin >= 30.0 && secondWin <= 85.0;
}

/// Whether the move played from [beforePosition] to [afterPosition] sacrificed material.
///
/// Checks the material balance after the player's own recapture ([afterRecapturePosition]) when
/// available so ordinary trades (like `30... Kf8 31. hxg6 fxg6`) are not mistaken for sacrifices
/// mid-exchange. Falls back to [afterReplyPosition], then [afterPosition].
///
/// Requires both ending down material (`diffAfter <= -2`) and actually dropping at least 2 points
/// compared to [beforePosition] (`diffAfter - diffBefore <= -2`), so losing a single pawn while
/// already down material is not flagged as a sacrifice.
bool isMaterialSacrifice({
  required Position beforePosition,
  required Position afterPosition,
  Position? afterReplyPosition,
  Position? afterRecapturePosition,
  required Side mover,
}) {
  final opponent = mover.opposite;
  final diffBefore = sideMaterial(beforePosition, mover) - sideMaterial(beforePosition, opponent);
  final checkPos = afterRecapturePosition ?? afterReplyPosition ?? afterPosition;
  final diffAfter = sideMaterial(checkPos, mover) - sideMaterial(checkPos, opponent);
  return diffAfter <= -2 && (diffAfter - diffBefore) <= -2;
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

/// Returns true when the opponent captured material on the reply ([afterReplyPosition]) but the
/// mover won it back within the next 1–2 moves ([afterRecapturePosition] or
/// [afterSecondRecapturePosition]) — e.g. `6... Nxe4 7. Nxe4 Qd4 8. O-O Qxe5`.
bool _isTemporaryTacticRecovered({
  required Position beforePosition,
  required Position? afterReplyPosition,
  required Position? afterRecapturePosition,
  required Position? afterSecondRecapturePosition,
  required Side mover,
}) {
  if (afterReplyPosition == null) return false;
  final opponent = mover.opposite;
  final diffBefore = sideMaterial(beforePosition, mover) - sideMaterial(beforePosition, opponent);
  final diffAfterReply =
      sideMaterial(afterReplyPosition, mover) - sideMaterial(afterReplyPosition, opponent);
  if (diffAfterReply >= diffBefore) return false;

  if (afterRecapturePosition != null) {
    final diffAfterRecap =
        sideMaterial(afterRecapturePosition, mover) - sideMaterial(afterRecapturePosition, opponent);
    if (diffAfterRecap >= diffBefore) return true;
  }
  if (afterSecondRecapturePosition != null) {
    final diffAfterSecond =
        sideMaterial(afterSecondRecapturePosition, mover) -
        sideMaterial(afterSecondRecapturePosition, opponent);
    if (diffAfterSecond >= diffBefore) return true;
  }
  return false;
}

/// Grades a single move from its before/after positions and evaluations.
MoveReview gradeMove({
  required int ply,
  required UciPath path,
  required String san,
  Move? move,
  required Position beforePosition,
  required Position afterPosition,
  Position? afterReplyPosition,
  Position? afterRecapturePosition,
  Position? afterSecondRecapturePosition,
  required Side mover,
  required Eval evalBefore,
  required Eval evalAfter,
  Eval? bestEvalForOnlyGood,
  Eval? secondBestEvalBefore,
  double? prevOpponentWinLoss,
  String? bestMove,
}) {
  final winBefore = evalWinPctForSide(evalBefore, mover);
  final winAfter = evalWinPctForSide(evalAfter, mover);
  final matchedEngineBest = move != null && bestMove != null && move.uci == bestMove;
  // When the player literally chose the engine's #1 move, treat win loss as 0 so depth-to-depth
  // horizon noise between consecutive searches doesn't downgrade Best/Great moves or accuracy.
  final winLoss = matchedEngineBest ? 0.0 : math.max(0.0, winBefore - winAfter);

  final legalCount = legalMoveCount(beforePosition);
  final isForced = legalCount <= 1;

  // Matches Chess.com's Classification V2 table: Best requires playing the engine's #1 move
  // (or ~0% win loss when no bestMove UCI is available), while 0.01%–2.0% loss is Excellent.
  final playedBest = bestMove != null ? matchedEngineBest : winLoss <= 0.05;
  final onlyGood =
      !isForced &&
      isOnlyGoodMove(
        evalBefore: bestEvalForOnlyGood ?? evalBefore,
        secondBestEvalBefore: secondBestEvalBefore,
        mover: mover,
      );
  // Chess.com-style Brilliant: a sound, non-forced sacrifice that keeps the mover playable/winning,
  // isn't played when already overwhelmingly winning, and isn't merely a temporary fork/trade that
  // wins the material straight back.
  final eligibleForBrilliant = !isForced && winAfter >= 35.0 && winBefore <= 92.0;
  final recoveredSoon = _isTemporaryTacticRecovered(
    beforePosition: beforePosition,
    afterReplyPosition: afterReplyPosition,
    afterRecapturePosition: afterRecapturePosition,
    afterSecondRecapturePosition: afterSecondRecapturePosition,
    mover: mover,
  );
  final offeredSacrifice =
      eligibleForBrilliant &&
      !recoveredSoon &&
      isOfferedPieceSacrifice(
        beforePosition: beforePosition,
        afterPosition: afterPosition,
        move: move,
        mover: mover,
      );
  final acceptedSacrifice =
      eligibleForBrilliant &&
      !recoveredSoon &&
      isMaterialSacrifice(
        beforePosition: beforePosition,
        afterPosition: afterPosition,
        afterReplyPosition: afterReplyPosition,
        afterRecapturePosition: afterRecapturePosition,
        mover: mover,
      );
  final sacrificed = offeredSacrifice || acceptedSacrifice;
  final isMiss = prevOpponentWinLoss != null && prevOpponentWinLoss >= 10.0 && winLoss >= 10.0;

  final quality = classifyMove(
    winLoss: winLoss,
    playedBest: playedBest,
    onlyGood: onlyGood,
    sacrificed: sacrificed,
    isMiss: isMiss,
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
    accuracy: matchedEngineBest ? 100.0 : moveAccuracy(winBefore, winAfter),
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
    double invSum = 0.0;
    bool hasZero = false;
    int total = 0;

    for (final review in reviews) {
      counts[review.quality] = (counts[review.quality] ?? 0) + 1;
      if (review.quality == .book) continue;
      accSum += review.accuracy;
      if (review.accuracy <= 0.0) {
        hasZero = true;
      } else {
        invSum += 1.0 / review.accuracy;
      }
      total++;
    }

    // Blend arithmetic and harmonic means (matching Chess.com's approach of letting sharp drops
    // weigh more heavily than an unweighted average, while keeping 100% perfect games at 100%).
    final double? accuracy;
    if (total == 0) {
      accuracy = null;
    } else {
      final arithmetic = accSum / total;
      final harmonic = hasZero ? 0.0 : total / invSum;
      accuracy = (arithmetic + harmonic) / 2.0;
    }

    return SideReviewSummary(counts: counts.lock, accuracy: accuracy, totalMoves: total);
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
ServerEvalPassResult buildServerEvalPass(List<MainlineStep> steps, {int bookCount = 0}) {
  final hasServerEvals = steps.any((step) => step.branch.serverEval?.hasEval == true);
  if (!hasServerEvals) {
    return ServerEvalPassResult(
      reviews: const IMapConst({}),
      hasServerEvals: false,
      greatCandidateIndices: const IListConst([]),
      missingEvalIndices: [for (int i = bookCount; i < steps.length; i++) i].lock,
    );
  }

  final reviews = <UciPath, MoveReview>{};
  final greatCandidates = <int>[];
  final missingEvals = <int>[];

  for (int i = bookCount; i < steps.length; i++) {
    final step = steps[i];
    final evalBefore = i == 0
        ? (step.beforePosition == Chess.initial ? const ExternalEval(cp: 25, mate: null) : null)
        : serverEvalForPosition(steps[i - 1].branch);
    final evalAfter = serverEvalForPosition(step.branch);

    if (evalBefore == null || evalAfter == null) {
      missingEvals.add(i);
      continue;
    }

    final prevWinLoss = i > 0 ? reviews[steps[i - 1].path]?.winLoss : null;
    final review = gradeMove(
      ply: step.ply,
      path: step.path,
      san: step.branch.sanMove.san,
      move: step.branch.sanMove.move,
      beforePosition: step.beforePosition,
      afterPosition: step.afterPosition,
      afterReplyPosition: i + 1 < steps.length ? steps[i + 1].afterPosition : null,
      afterRecapturePosition: i + 2 < steps.length ? steps[i + 2].afterPosition : null,
      afterSecondRecapturePosition: i + 4 < steps.length ? steps[i + 4].afterPosition : null,
      mover: step.mover,
      evalBefore: evalBefore,
      evalAfter: evalAfter,
      prevOpponentWinLoss: prevWinLoss,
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
