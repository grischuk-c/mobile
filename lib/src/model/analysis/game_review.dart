import 'dart:math' as math;

import 'package:dartchess/dartchess.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:lichess_mobile/src/model/common/eval.dart';
import 'package:lichess_mobile/src/model/common/node.dart';
import 'package:lichess_mobile/src/model/common/uci.dart';
import 'package:meta/meta.dart';

/// Move quality grades combining Chess.com categories with Chess-Review classification heuristics.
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
/// Mirrors `Score::win_pct` from Chess-Review (Lichess logistic curve, `cp` clamped to ±4000).
double evalToWinPct(int? cp, int? mate) {
  if (mate != null) {
    final pseudoCp = mate > 0 ? 10000 - mate : (mate < 0 ? -10000 - mate : -10000);
    final clamped = pseudoCp.clamp(-4000, 4000).toDouble();
    return (50.0 + 50.0 * (2.0 / (1.0 + math.exp(-0.00368208 * clamped)) - 1.0)).clamp(0.0, 100.0);
  }
  final clamped = (cp ?? 0).clamp(-4000, 4000).toDouble();
  final w = 50.0 + 50.0 * (2.0 / (1.0 + math.exp(-0.00368208 * clamped)) - 1.0);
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
double evalPawnsForSide(Eval eval, Side side) {
  final sign = side == .white ? 1.0 : -1.0;
  if (eval.mate case final mate?) {
    return mate > 0 ? 100.0 * sign : -100.0 * sign;
  }
  return ((eval.cp ?? 0) / 100.0) * sign;
}

/// Computes per-move accuracy in `[0, 100]` from win percentages before and after.
///
/// Mirrors `move_accuracy` from Chess-Review (Lichess formula with `+1.0` offset).
double moveAccuracy(double winBefore, double winAfter) {
  final diff = math.max(0.0, winBefore - winAfter);
  final raw = 103.1668100711649 * math.exp(-0.04354415386753951 * diff) - 3.166924740191411;
  return (raw + 1.0).clamp(0.0, 100.0);
}

/// Standard piece value used for material, SEE, and sacrifice checks.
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

/// Iterates all legal moves in [position] as [NormalMove] instances.
Iterable<NormalMove> _allLegalNormalMoves(Position position) sync* {
  for (final entry in position.legalMoves.entries) {
    final from = entry.key;
    for (final to in entry.value.squares) {
      final piece = position.board.pieceAt(from);
      if (piece?.role == .pawn && (to.rank == Rank.first || to.rank == Rank.eighth)) {
        yield NormalMove(from: from, to: to, promotion: .queen);
      } else {
        yield NormalMove(from: from, to: to);
      }
    }
  }
}

/// Returns the least valuable piece in [attackers] on [board].
(Square, Role)? _leastValuableAttacker(Board board, SquareSet attackers) {
  for (final role in const [
    Role.pawn,
    Role.knight,
    Role.bishop,
    Role.rook,
    Role.queen,
    Role.king,
  ]) {
    final match = attackers.intersect(board.piecesOf(Side.white, role)).union(
      attackers.intersect(board.piecesOf(Side.black, role)),
    );
    final sq = match.squares.firstOrNull;
    if (sq != null) return (sq, role);
  }
  return null;
}

/// Static exchange evaluation: material [attacker] wins by starting a capture sequence on [target].
///
/// Mirrors `see` from Chess-Review (`>= 0` means break-even or better; `0` if not attacked).
int staticExchangeEval(Board board, Square target, Side attacker) {
  final targetPiece = board.pieceAt(target);
  if (targetPiece == null) return 0;

  SquareSet occupied = board.occupied;
  final gains = <int>[];
  Side side = attacker;
  int onSquareValue = roleValue(targetPiece.role);

  while (gains.length <= 32) {
    final attackers = board
        .attacksTo(target, side, occupied: occupied)
        .intersect(occupied)
        .intersect(board.bySide(side));
    final lva = _leastValuableAttacker(board, attackers);
    if (lva == null) break;
    final (from, role) = lva;

    // A king cannot capture onto a square defended by the opponent.
    if (role == .king) {
      final afterKing = occupied.diff(SquareSet.fromSquare(from));
      final defenders = board
          .attacksTo(target, side.opposite, occupied: afterKing)
          .intersect(afterKing)
          .intersect(board.bySide(side.opposite));
      if (defenders.isNotEmpty) break;
    }

    final prev = gains.isEmpty ? 0 : gains.last;
    gains.add(onSquareValue - prev);
    onSquareValue = roleValue(role);
    occupied = occupied.diff(SquareSet.fromSquare(from));
    side = side.opposite;
  }

  if (gains.isEmpty) return 0;
  for (int d = gains.length - 1; d >= 1; d--) {
    gains[d - 1] = -math.max(-gains[d - 1], gains[d]);
  }
  return math.max(0, gains.first);
}

/// A piece of one side that the opponent can capture profitably according to SEE.
@immutable
class HangingPiece {
  const HangingPiece({required this.square, required this.role, required this.gain});

  final Square square;
  final Role role;
  final int gain;
}

/// Returns all non-king pieces of [victim] that the opponent can win material on via SEE.
List<HangingPiece> hangingPieces(Board board, Side victim) {
  final out = <HangingPiece>[];
  final enemy = victim.opposite;
  for (final sq in board.bySide(victim).squares) {
    final piece = board.pieceAt(sq);
    if (piece == null || piece.role == .king) continue;
    final gain = staticExchangeEval(board, sq, enemy);
    if (gain > 0) {
      out.add(HangingPiece(square: sq, role: piece.role, gain: gain));
    }
  }
  out.sort((a, b) => b.gain.compareTo(a.gain));
  return out;
}

/// Whether [move] captures material in [before] (wins >= 2 pts by SEE, or takes an undefended
/// minor/major piece).
bool isMaterialWinCapture(Position before, Move? move) {
  if (move is! NormalMove) return false;
  final captured = before.board.pieceAt(move.to);
  if (captured == null) return false;
  final after = before.playUnchecked(move);
  final back = staticExchangeEval(after.board, move.to, before.turn.opposite);
  final capValue = roleValue(captured.role);
  return capValue - back >= 2 || (back == 0 && captured.role != .pawn);
}

bool _couldSavePiece(Position before, Square sq) {
  final mover = before.turn;
  for (final mv in _allLegalNormalMoves(before)) {
    if (mv.from != sq) continue;
    final after = before.playUnchecked(mv);
    if (staticExchangeEval(after.board, mv.to, mover.opposite) == 0) {
      return true;
    }
  }
  return false;
}

bool _isCaptureMove(Position before, Move? move) {
  if (move is! NormalMove) return false;
  if (before.board.pieceAt(move.to) != null) return true;
  final moved = before.board.pieceAt(move.from);
  return moved?.role == .pawn && move.to == before.epSquare;
}

/// Returns true if [move] is a real material sacrifice (mirrors `is_sacrifice` from Chess-Review).
///
/// Detects both freshly moved sacrificed pieces (`N/B/R/Q`) and newly attacked pieces left en
/// prise when they could have been moved to safety.
bool isOfferedPieceSacrifice({
  required Position beforePosition,
  required Position afterPosition,
  required Move? move,
  Position? previousPosition,
  required Side mover,
}) {
  if (move is! NormalMove || move.promotion != null) return false;
  final capturedPiece = beforePosition.board.pieceAt(move.to);
  final capturedValue = capturedPiece != null ? roleValue(capturedPiece.role) : 0;

  final hpBefore = hangingPieces(beforePosition.board, mover);
  final hpPrev = previousPosition != null ? hangingPieces(previousPosition.board, mover) : null;
  final legalCaptureTargets = <Square>{
    for (final mv in _allLegalNormalMoves(afterPosition))
      if (_isCaptureMove(afterPosition, mv)) mv.to,
  };

  for (final h in hangingPieces(afterPosition.board, mover)) {
    if (h.role == .pawn || !legalCaptureTargets.contains(h.square)) continue;
    if (h.gain - capturedValue < 2) continue;

    HangingPiece? was;
    for (final b in hpBefore) {
      if (b.square == h.square) {
        was = b;
        break;
      }
    }
    final fresh = h.square == move.to || was == null || h.gain > was.gain;
    final newlyAttacked =
        hpPrev == null || !hpPrev.any((x) => x.square == h.square && x.role == h.role);
    final leftEnPrise = !fresh && newlyAttacked && _couldSavePiece(beforePosition, h.square);
    if (fresh || leftEnPrise) return true;
  }
  return false;
}

/// Classifies a move based on win-% loss (`epl` in `[0, 1]`) and tactical/material flags.
///
/// Mirrors `classify_epl` from Chess-Review.
MoveQuality classifyMove({
  required double winLoss,
  required bool playedBest,
  required bool onlyGood,
  required bool sacrificed,
  bool isMiss = false,
}) {
  if ((playedBest || winLoss <= 2.0) && sacrificed) return .brilliant;
  if ((playedBest || winLoss <= 0.5) && onlyGood) return .great;
  if (playedBest || winLoss < 0.2) return .best;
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
/// Mirrors Chess-Review's `only_move`: win-% gap >= 12.0 while the played position is playable
/// (`>= 30%`) and the alternative isn't already trivially winning (`<= 75%`).
bool isOnlyGoodMove({
  required Eval evalBefore,
  required Eval? secondBestEvalBefore,
  required Side mover,
}) {
  if (secondBestEvalBefore == null) return false;
  final bestWin = evalWinPctForSide(evalBefore, mover);
  final secondWin = evalWinPctForSide(secondBestEvalBefore, mover);
  return (bestWin - secondWin) >= 12.0 && bestWin >= 30.0 && secondWin <= 75.0;
}

/// Whether the move played from [beforePosition] to [afterPosition] sacrificed material.
///
/// Checks material balance after recapture ([afterRecapturePosition]) when available so ordinary
/// trades are not mistaken for sacrifices mid-exchange.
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

/// Returns true when the opponent captured material on the reply ([afterReplyPosition]) but the
/// mover won it back within the next 1–2 moves (e.g. `6... Nxe4 7. Nxe4 Qd4 8. O-O Qxe5`).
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

/// Grades a single move using Chess-Review's classification pipeline.
MoveReview gradeMove({
  required int ply,
  required UciPath path,
  required String san,
  Move? move,
  Move? previousMove,
  Position? previousPosition,
  required Position beforePosition,
  required Position afterPosition,
  Position? afterReplyPosition,
  Position? afterRecapturePosition,
  Position? afterSecondRecapturePosition,
  required Side mover,
  required Eval evalBefore,
  required Eval evalAfter,
  Eval? playedEvalOverride,
  Eval? bestEvalForOnlyGood,
  Eval? secondBestEvalBefore,
  double? prevOpponentWinBefore,
  double? prevOpponentWinLoss,
  String? bestMove,
}) {
  final effectiveBestEval = bestEvalForOnlyGood ?? evalBefore;
  final effectiveAfterEval = afterPosition.isCheckmate
      ? ExternalEval(cp: null, mate: afterPosition.turn == .white ? -1 : 1)
      : (playedEvalOverride ?? evalAfter);

  final winBefore = evalWinPctForSide(evalBefore, mover);
  final matchedEngineBest = move != null && bestMove != null && move.uci == bestMove;
  final winAfter = matchedEngineBest ? winBefore : evalWinPctForSide(effectiveAfterEval, mover);
  final winLoss = matchedEngineBest ? 0.0 : math.max(0.0, winBefore - winAfter);

  final isForced = legalMoveCount(beforePosition) <= 1;
  final playedBest = bestMove != null ? matchedEngineBest : winLoss < 0.2;

  // Check if the played move delivers a forced mate (mating sacrifices always qualify for Brilliant).
  final playedMate = effectiveAfterEval.mate;
  final isMating = playedMate != null && (mover == .white ? playedMate > 0 : playedMate < 0);
  final altWin = secondBestEvalBefore != null
      ? evalWinPctForSide(secondBestEvalBefore, mover)
      : null;
  final winningAnyway = !isMating && altWin != null && altWin >= 97.0;

  final recoveredSoon = _isTemporaryTacticRecovered(
    beforePosition: beforePosition,
    afterReplyPosition: afterReplyPosition,
    afterRecapturePosition: afterRecapturePosition,
    afterSecondRecapturePosition: afterSecondRecapturePosition,
    mover: mover,
  );
  final sacrificed =
      !isForced &&
      !recoveredSoon &&
      winLoss <= 2.0 &&
      winAfter >= 45.0 &&
      !winningAnyway &&
      (isOfferedPieceSacrifice(
            beforePosition: beforePosition,
            afterPosition: afterPosition,
            previousPosition: previousPosition,
            move: move,
            mover: mover,
          ) ||
          isMaterialSacrifice(
            beforePosition: beforePosition,
            afterPosition: afterPosition,
            afterReplyPosition: afterReplyPosition,
            afterRecapturePosition: afterRecapturePosition,
            mover: mover,
          ));

  // Chess-Review obvious-move filter for Great (!): skip recaptures, escaping a hanging piece,
  // winning captures, and mate-in-1.
  final isRecapture =
      previousMove != null &&
      move != null &&
      previousPosition != null &&
      _isCaptureMove(previousPosition, previousMove) &&
      previousMove.to == move.to &&
      _isCaptureMove(beforePosition, move);
  final isEscaping =
      move is NormalMove &&
      hangingPieces(beforePosition.board, mover).any(
        (h) => h.square == move.from && roleValue(h.role) >= 3,
      );
  final isObvious =
      isMaterialWinCapture(beforePosition, move) ||
      isRecapture ||
      afterPosition.isCheckmate ||
      isEscaping;

  final onlyGood =
      !isForced &&
      !isObvious &&
      (playedBest || winLoss <= 0.5) &&
      isOnlyGoodMove(
        evalBefore: effectiveBestEval,
        secondBestEvalBefore: secondBestEvalBefore,
        mover: mover,
      );

  // Chess-Review Miss: only upgrades Mistake/Blunder when failing to punish an opponent's error
  // or missing a forced mate while still >= 50%.
  final bestMate = evalBefore.mate;
  final missedMate =
      bestMate != null && (mover == .white ? bestMate > 0 : bestMate < 0) && winAfter >= 50.0;
  final oppBeforeErr = prevOpponentWinBefore != null ? 100.0 - prevOpponentWinBefore : null;
  final missedPunish =
      prevOpponentWinLoss != null &&
      oppBeforeErr != null &&
      prevOpponentWinLoss >= 10.0 &&
      winAfter >= oppBeforeErr - 5.0 &&
      (winBefore - oppBeforeErr) >= 10.0;
  final isMiss = winLoss > 10.0 && (missedPunish || missedMate);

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
    accuracy: matchedEngineBest || isForced ? 100.0 : moveAccuracy(winBefore, winAfter),
    bestMove: bestMove,
    checkedSecondBest: secondBestEvalBefore != null,
  );
}

double _stdDev(List<double> xs) {
  if (xs.isEmpty) return 0.0;
  final mean = xs.reduce((a, b) => a + b) / xs.length;
  final variance = xs.fold<double>(0.0, (sum, x) => sum + (x - mean) * (x - mean)) / xs.length;
  return math.sqrt(variance);
}

double _harmonicMean(List<double> xs) {
  if (xs.isEmpty) return 0.0;
  final invSum = xs.fold<double>(0.0, (sum, x) => sum + 1.0 / math.max(1.0, x));
  return xs.length / invSum;
}

/// Computes Lichess / Chess-Review sliding-window volatility weights for a sequence of white win %.
List<double> _volatilityWeights(List<double> whiteWins) {
  if (whiteWins.isEmpty) return const [];
  final n = whiteWins.length;
  final window = (n ~/ 10).clamp(2, 8);
  final clampedWindow = math.min(window, n);
  final weights = <double>[];

  for (int i = 0; i < math.max(0, clampedWindow - 2); i++) {
    weights.add(_stdDev(whiteWins.sublist(0, clampedWindow)).clamp(0.5, 12.0));
  }
  for (int start = 0; start + clampedWindow <= n; start++) {
    weights.add(_stdDev(whiteWins.sublist(start, start + clampedWindow)).clamp(0.5, 12.0));
  }
  return weights;
}

/// Estimates a player's Elo rating from overall accuracy and non-book move count.
///
/// Mirrors `rating_from_accuracy` from Chess-Review, rounding to the nearest 25.
int ratingFromAccuracy(double accuracy, int numMoves) {
  const table = <(double, double)>[
    (0.0, 100.0),
    (40.0, 250.0),
    (50.0, 450.0),
    (60.0, 750.0),
    (70.0, 1100.0),
    (75.0, 1300.0),
    (80.0, 1550.0),
    (85.0, 1850.0),
    (90.0, 2200.0),
    (93.0, 2450.0),
    (96.0, 2750.0),
    (98.0, 3000.0),
    (100.0, 3250.0),
  ];

  double rating = table.last.$2;
  for (int i = 0; i < table.length - 1; i++) {
    final lo = table[i];
    final hi = table[i + 1];
    if (accuracy <= hi.$1) {
      final t = (accuracy - lo.$1) / (hi.$1 - lo.$1);
      rating = lo.$2 + t * (hi.$2 - lo.$2);
      break;
    }
  }
  if (numMoves < 15) {
    final k = numMoves / 15.0;
    rating = 1200.0 + (rating - 1200.0) * k;
  }
  return (rating / 25.0).round() * 25;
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

  /// Estimated game performance rating rounded to the nearest 25, or null if no graded moves.
  int? get estimatedRating => accuracy != null ? ratingFromAccuracy(accuracy!, totalMoves) : null;

  int countOf(MoveQuality quality) => counts[quality] ?? 0;

  static SideReviewSummary fromReviews(
    Iterable<MoveReview> reviews, {
    Map<int, double>? weightsByPly,
  }) {
    final counts = <MoveQuality, int>{};
    final accs = <double>[];
    double weightedSum = 0.0;
    double weightTotal = 0.0;

    for (final review in reviews) {
      counts[review.quality] = (counts[review.quality] ?? 0) + 1;
      if (review.quality == .book) continue;
      accs.add(review.accuracy);
      final w = weightsByPly?[review.ply] ?? 1.0;
      weightedSum += review.accuracy * w;
      weightTotal += w;
    }

    final double? accuracy;
    if (accs.isEmpty) {
      accuracy = null;
    } else {
      final weighted = weightTotal > 0.0 ? weightedSum / weightTotal : 0.0;
      final harmonic = _harmonicMean(accs);
      accuracy = ((weighted + harmonic) / 2.0).clamp(0.0, 100.0);
    }

    return SideReviewSummary(counts: counts.lock, accuracy: accuracy, totalMoves: accs.length);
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

  /// Returns a copy storing a live variation [review] badge without altering mainline game stats.
  GameReviewSummary withVariationReview(MoveReview review) => GameReviewSummary(
    white: white,
    black: black,
    reviewsByPath: reviewsByPath.add(review.path, review),
    usedServerAnalysis: usedServerAnalysis,
  );

  factory GameReviewSummary.fromReviews(
    Iterable<MoveReview> reviews, {
    required bool usedServerAnalysis,
  }) {
    final ordered = reviews.toList()..sort((a, b) => a.ply.compareTo(b.ply));
    final byPath = <UciPath, MoveReview>{};
    final whiteReviews = <MoveReview>[];
    final blackReviews = <MoveReview>[];

    // Build white win-% series for volatility weighting (excluding Book moves).
    final nonBook = ordered.where((r) => r.quality != .book).toList();
    final whiteWins = [
      for (final r in nonBook) r.mover == .white ? r.winAfter : 100.0 - r.winAfter,
    ];
    final weights = _volatilityWeights(whiteWins);
    final weightsByPly = <int, double>{
      for (int i = 0; i < nonBook.length && i < weights.length; i++) nonBook[i].ply: weights[i],
    };

    for (final review in ordered) {
      byPath[review.path] = review;
      if (review.mover == .white) {
        whiteReviews.add(review);
      } else {
        blackReviews.add(review);
      }
    }

    return GameReviewSummary(
      white: SideReviewSummary.fromReviews(whiteReviews, weightsByPly: weightsByPly),
      black: SideReviewSummary.fromReviews(blackReviews, weightsByPly: weightsByPly),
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

  /// Indices into [collectMainlineSteps] where the move qualified as `best` or `excellent` and
  /// should be checked with local Stockfish (`multiPv: 2`) to detect [MoveQuality.great].
  final IList<int> greatCandidateIndices;

  /// Indices into [collectMainlineSteps] whose before or after evaluation is missing.
  final IList<int> missingEvalIndices;
}

/// Extracts an [ExternalEval] for a mainline node, synthesizing checkmate/draw evals when omitted.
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

    final prevReview = i > 0 ? reviews[steps[i - 1].path] : null;
    final review = gradeMove(
      ply: step.ply,
      path: step.path,
      san: step.branch.sanMove.san,
      move: step.branch.sanMove.move,
      previousMove: i > 0 ? steps[i - 1].branch.sanMove.move : null,
      previousPosition: i > 0 ? steps[i - 1].beforePosition : null,
      beforePosition: step.beforePosition,
      afterPosition: step.afterPosition,
      afterReplyPosition: i + 1 < steps.length ? steps[i + 1].afterPosition : null,
      afterRecapturePosition: i + 2 < steps.length ? steps[i + 2].afterPosition : null,
      afterSecondRecapturePosition: i + 4 < steps.length ? steps[i + 4].afterPosition : null,
      mover: step.mover,
      evalBefore: evalBefore,
      evalAfter: evalAfter,
      prevOpponentWinBefore: prevReview?.winBefore,
      prevOpponentWinLoss: prevReview?.winLoss,
      bestMove: evalBefore.bestMove,
    );

    reviews[step.path] = review;
    if (review.quality == .best || (review.quality == .excellent && review.winLoss <= 0.5)) {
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
