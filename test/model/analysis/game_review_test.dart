import 'package:dartchess/dartchess.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lichess_mobile/src/model/analysis/game_review.dart';
import 'package:lichess_mobile/src/model/common/eval.dart';
import 'package:lichess_mobile/src/model/common/node.dart';
import 'package:lichess_mobile/src/model/common/uci.dart';

void main() {
  group('evalToWinPct', () {
    test('returns 50% at 0 cp', () {
      expect(evalToWinPct(0, null), closeTo(50.0, 0.01));
    });

    test('returns 100% for positive mate and 0% for negative mate', () {
      expect(evalToWinPct(null, 3), 100.0);
      expect(evalToWinPct(null, -2), 0.0);
    });

    test('is symmetric around 50%', () {
      expect(evalToWinPct(200, null) + evalToWinPct(-200, null), closeTo(100.0, 0.01));
    });
  });

  group('moveAccuracy', () {
    test('returns 100 when win percentage does not drop', () {
      expect(moveAccuracy(55.0, 55.0), closeTo(100.0, 0.01));
      expect(moveAccuracy(55.0, 60.0), closeTo(100.0, 0.01));
    });

    test('decreases monotonically as win loss increases', () {
      final smallLoss = moveAccuracy(50.0, 48.0);
      final bigLoss = moveAccuracy(50.0, 30.0);
      expect(smallLoss, greaterThan(bigLoss));
      expect(bigLoss, greaterThanOrEqualTo(0.0));
    });
  });

  group('staticExchangeEval', () {
    test('returns positive gain on undefended piece and 0 on equal trade', () {
      final freeKnight = Chess.fromSetup(Setup.parseFen('4k3/8/8/4n3/8/8/8/4R2K w - - 0 1'));
      expect(staticExchangeEval(freeKnight.board, Square.e5, .white), 3);

      final equal = Chess.fromSetup(Setup.parseFen('4k3/8/5p2/4n3/8/8/8/4R2K w - - 0 1'));
      expect(staticExchangeEval(equal.board, Square.e5, .white), 0);
    });
  });

  group('classifyMove', () {
    test('prioritizes brilliant over great and best', () {
      expect(
        classifyMove(winLoss: 0.0, playedBest: true, onlyGood: true, sacrificed: true),
        MoveQuality.brilliant,
      );
    });

    test('classifies only good best move as great', () {
      expect(
        classifyMove(winLoss: 0.2, playedBest: true, onlyGood: true, sacrificed: false),
        MoveQuality.great,
      );
    });

    test('matches chess-assistant win loss thresholds', () {
      expect(
        classifyMove(winLoss: 0.5, playedBest: true, onlyGood: false, sacrificed: false),
        MoveQuality.best,
      );
      expect(
        classifyMove(winLoss: 2.0, playedBest: false, onlyGood: false, sacrificed: false),
        MoveQuality.excellent,
      );
      expect(
        classifyMove(winLoss: 5.0, playedBest: false, onlyGood: false, sacrificed: false),
        MoveQuality.good,
      );
      expect(
        classifyMove(winLoss: 10.0, playedBest: false, onlyGood: false, sacrificed: false),
        MoveQuality.inaccuracy,
      );
      expect(
        classifyMove(winLoss: 20.0, playedBest: false, onlyGood: false, sacrificed: false),
        MoveQuality.mistake,
      );
      expect(
        classifyMove(winLoss: 20.1, playedBest: false, onlyGood: false, sacrificed: false),
        MoveQuality.blunder,
      );
      expect(
        classifyMove(
          winLoss: 15.0,
          playedBest: false,
          onlyGood: false,
          sacrificed: false,
          isMiss: true,
        ),
        MoveQuality.miss,
      );
    });
  });

  group('isOfferedPieceSacrifice', () {
    test('detects bishop sacrifice on h7 (even if declined) and excludes equal trades', () {
      final before = Chess.fromSetup(Setup.parseFen('rnbq1rk1/pppp1ppp/4pn2/8/1bPP4/3B1N2/PP3PPP/RNBQK2R w KQ - 0 1'));
      final sacMove = Move.parse('d3h7')!;
      final after = before.play(sacMove);

      expect(
        isOfferedPieceSacrifice(
          beforePosition: before,
          afterPosition: after,
          move: sacMove,
          mover: .white,
        ),
        isTrue,
      );

      // Equal trade (Bxc6) is not a sacrifice.
      final tradeBefore = Chess.fromSetup(
        Setup.parseFen('r1bqkbnr/pppp1ppp/2n5/1B2p3/4P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 0 1'),
      );
      final tradeMove = Move.parse('b5c6')!;
      final tradeAfter = tradeBefore.play(tradeMove);
      expect(
        isOfferedPieceSacrifice(
          beforePosition: tradeBefore,
          afterPosition: tradeAfter,
          move: tradeMove,
          mover: .white,
        ),
        isFalse,
      );
    });

    test('never flags a king move like Kf8 as an offered sacrifice', () {
      final before = Chess.fromSetup(Setup.parseFen('4r1k1/5p2/6p1/7P/8/8/PP6/6RK b - - 0 1'));
      final kf8 = Move.parse('g8f8')!;
      final after = before.play(kf8);
      expect(
        isOfferedPieceSacrifice(
          beforePosition: before,
          afterPosition: after,
          move: kf8,
          mover: .black,
        ),
        isFalse,
      );
    });
  });

  group('isOnlyGoodMove', () {
    test('returns true when win-% gap is at least 12% in a critical position', () {
      expect(
        isOnlyGoodMove(
          evalBefore: const ExternalEval(cp: 200, mate: null),
          secondBestEvalBefore: const ExternalEval(cp: 50, mate: null),
          mover: .white,
        ),
        isTrue,
      );
      expect(
        isOnlyGoodMove(
          evalBefore: const ExternalEval(cp: 0, mate: null),
          secondBestEvalBefore: const ExternalEval(cp: -400, mate: null),
          mover: .white,
        ),
        isTrue,
      );
      expect(
        isOnlyGoodMove(
          evalBefore: const ExternalEval(cp: -200, mate: null),
          secondBestEvalBefore: const ExternalEval(cp: -40, mate: null),
          mover: .black,
        ),
        isTrue,
      );
    });

    test('returns false when gap is under 12% or 2nd-best still wins comfortably', () {
      expect(
        isOnlyGoodMove(
          evalBefore: const ExternalEval(cp: 120, mate: null),
          secondBestEvalBefore: const ExternalEval(cp: 0, mate: null),
          mover: .white,
        ),
        isFalse,
      );
      // +5.0 vs +3.0: 2nd-best move is still winning (~75%+).
      expect(
        isOnlyGoodMove(
          evalBefore: const ExternalEval(cp: 500, mate: null),
          secondBestEvalBefore: const ExternalEval(cp: 300, mate: null),
          mover: .white,
        ),
        isFalse,
      );
    });
  });

  group('sideMaterial and isMaterialSacrifice', () {
    test('computes initial material as 39 per side', () {
      expect(sideMaterial(Chess.initial, .white), 39);
      expect(sideMaterial(Chess.initial, .black), 39);
    });

    test('detects material sacrifice when down at least 2 points after opponent reply', () {
      // Equal material (Q vs Q) — normal capture is not a sacrifice.
      final before = Chess.fromSetup(Setup.parseFen('4k3/8/8/8/8/8/8/3QK2q w - - 0 1'));
      final after = before.play(Move.parse('d1h1')!);
      expect(
        isMaterialSacrifice(beforePosition: before, afterPosition: after, mover: .white),
        isFalse,
      );

      // White sacrifices a rook for a pawn (diffBefore = -1, after Black recaptures diff = -5).
      final sacBefore = Chess.fromSetup(Setup.parseFen('4k3/4p3/8/8/8/8/r7/4R2K w - - 0 1'));
      final sacAfter = sacBefore.play(Move.parse('e1e7')!);
      final sacReply = sacAfter.play(Move.parse('e8e7')!);
      expect(
        isMaterialSacrifice(
          beforePosition: sacBefore,
          afterPosition: sacAfter,
          afterReplyPosition: sacReply,
          mover: .white,
        ),
        isTrue,
      );
    });

    test('does not treat a 1-pawn drop or recaptured pawn trade as a sacrifice', () {
      // Black is already down 1 pawn (diffBefore = -1), plays Kf8, White takes pawn hxg6
      // (mid-trade diff = -2), Black recaptures fxg6 (net diff = -1).
      final before = Chess.fromSetup(Setup.parseFen('4r1k1/5p2/6p1/7P/8/8/PP6/6RK b - - 0 1'));
      final after = before.play(Move.parse('g8f8')!);
      final reply = after.play(Move.parse('h5g6')!);
      final recapture = reply.play(Move.parse('f7g6')!);

      expect(
        isMaterialSacrifice(
          beforePosition: before,
          afterPosition: after,
          afterReplyPosition: reply,
          afterRecapturePosition: recapture,
          mover: .black,
        ),
        isFalse,
      );
      // Even without recapture, dropping only 1 pawn (-1 -> -2) is not a sacrifice.
      expect(
        isMaterialSacrifice(
          beforePosition: before,
          afterPosition: after,
          afterReplyPosition: reply,
          mover: .black,
        ),
        isFalse,
      );
    });

    test('does not award brilliant for temporary fork tactic like 6... Nxe4 Qxe5', () {
      final root = Root.fromPgnMoves(
        'e4 c5 Nf3 Nc6 Nc3 Nf6 Bb5 e5 Bxc6 dxc6 Nxe5 Nxe4 Nxe4 Qd4 O-O Qxe5',
      );
      final steps = collectMainlineSteps(root.view);
      final nxe4Idx = 11; // 6... Nxe4
      final step = steps[nxe4Idx];

      final review = gradeMove(
        ply: step.ply,
        path: step.path,
        san: step.branch.sanMove.san,
        move: step.branch.sanMove.move,
        beforePosition: step.beforePosition,
        afterPosition: step.afterPosition,
        afterReplyPosition: steps[nxe4Idx + 1].afterPosition,
        afterRecapturePosition: steps[nxe4Idx + 2].afterPosition,
        afterSecondRecapturePosition: steps[nxe4Idx + 4].afterPosition,
        mover: step.mover,
        evalBefore: const ExternalEval(cp: 50, mate: null),
        evalAfter: const ExternalEval(cp: 50, mate: null),
        bestMove: step.branch.sanMove.move.uci,
      );

      expect(review.quality, MoveQuality.best);
      expect(review.accuracy, 100.0);
    });

    test('treats matching the engine best move as 0 win loss despite eval jitter', () {
      final root = Root.fromPgnMoves('e4 c5');
      final step = collectMainlineSteps(root.view).first;

      final review = gradeMove(
        ply: step.ply,
        path: step.path,
        san: step.branch.sanMove.san,
        move: step.branch.sanMove.move,
        beforePosition: step.beforePosition,
        afterPosition: step.afterPosition,
        mover: step.mover,
        evalBefore: const ExternalEval(cp: 60, mate: null),
        evalAfter: const ExternalEval(cp: 20, mate: null),
        bestMove: step.branch.sanMove.move.uci,
      );

      expect(review.winLoss, 0.0);
      expect(review.accuracy, 100.0);
      expect(review.quality, MoveQuality.best);
    });
  });

  group('buildServerEvalPass', () {
    test('marks all steps missing when no server evals are present', () {
      final root = Root.fromPgnMoves('e4 e5 Nf3 Nc6');
      final steps = collectMainlineSteps(root.view);
      final pass1 = buildServerEvalPass(steps);

      expect(pass1.hasServerEvals, isFalse);
      expect(pass1.reviews, isEmpty);
      expect(pass1.missingEvalIndices.length, 4);
    });

    test('grades moves from server evals and flags best moves as great candidates', () {
      final root = Root.fromPgnMoves('e4 e5');
      final e4 = root.children.first;
      e4.lichessAnalysisComments = [
        PgnComment(eval: PgnEvaluation.pawns(pawns: 0.25)),
      ];
      final e5 = e4.children.first;
      e5.lichessAnalysisComments = [
        PgnComment(eval: PgnEvaluation.pawns(pawns: 0.25)),
      ];

      final steps = collectMainlineSteps(root.view);
      final pass1 = buildServerEvalPass(steps);

      expect(pass1.hasServerEvals, isTrue);
      expect(pass1.reviews.length, 2);
      expect(pass1.missingEvalIndices, isEmpty);
      expect(pass1.greatCandidateIndices, isNotEmpty);
      expect(pass1.reviews[steps[0].path]?.quality, MoveQuality.best);
      expect(pass1.reviews[steps[1].path]?.quality, MoveQuality.best);
    });

    test('skips book prefix moves from server eval pass and accuracy mean', () {
      final root = Root.fromPgnMoves('e4 c5 Nf3 Nc6');
      final steps = collectMainlineSteps(root.view);
      final pass1 = buildServerEvalPass(steps, bookCount: 2);

      expect(pass1.hasServerEvals, isFalse);
      expect(pass1.missingEvalIndices.unlock, [2, 3]);

      final summary = GameReviewSummary.fromReviews([
        MoveReview(
          ply: 1,
          path: steps[0].path,
          san: 'e4',
          mover: .white,
          quality: .book,
          winBefore: 50.0,
          winAfter: 50.0,
          winLoss: 0.0,
          accuracy: 100.0,
        ),
        MoveReview(
          ply: 3,
          path: steps[2].path,
          san: 'Nf3',
          mover: .white,
          quality: .mistake,
          winBefore: 50.0,
          winAfter: 35.0,
          winLoss: 15.0,
          accuracy: 50.0,
        ),
      ], usedServerAnalysis: false);

      expect(summary.white.countOf(.book), 1);
      expect(summary.white.countOf(.mistake), 1);
      expect(summary.white.accuracy, 50.0);
    });

    test('suppresses great on obvious recaptures', () {
      final before = Chess.fromSetup(Setup.parseFen('4k3/8/8/8/8/8/3q3r/3RK3 b - - 0 1'));
      final prevMove = Move.parse('d2d1')!;
      final afterPrev = before.play(prevMove);
      final recapture = Move.parse('e1d1')!;
      final after = afterPrev.play(recapture);

      final review = gradeMove(
        ply: 2,
        path: UciPath.fromId(UciCharPair.fromMove(recapture)),
        san: 'Kxd1',
        move: recapture,
        previousMove: prevMove,
        previousPosition: before,
        beforePosition: afterPrev,
        afterPosition: after,
        mover: .white,
        evalBefore: const ExternalEval(cp: 50, mate: null),
        evalAfter: const ExternalEval(cp: 50, mate: null),
        secondBestEvalBefore: const ExternalEval(cp: -400, mate: null),
        bestMove: recapture.uci,
      );

      expect(review.quality, MoveQuality.best);
    });

    test('estimates rating from accuracy and keeps variation badges separate from stats', () {
      expect(ratingFromAccuracy(100.0, 20), 3250);
      expect(ratingFromAccuracy(80.0, 20), 1550);
      expect(ratingFromAccuracy(50.0, 20), 450);

      final root = Root.fromPgnMoves('e4 e5 Nf3');
      final steps = collectMainlineSteps(root.view);
      final base = GameReviewSummary.fromReviews([
        MoveReview(
          ply: 1,
          path: steps[0].path,
          san: 'e4',
          mover: .white,
          quality: .best,
          winBefore: 52.0,
          winAfter: 52.0,
          winLoss: 0.0,
          accuracy: 100.0,
        ),
      ], usedServerAnalysis: false);

      final variation = MoveReview(
        ply: 2,
        path: steps[1].path,
        san: 'e5',
        mover: .black,
        quality: .mistake,
        winBefore: 48.0,
        winAfter: 33.0,
        winLoss: 15.0,
        accuracy: 50.0,
      );
      final updated = base.withVariationReview(variation);

      expect(updated.reviewsByPath[steps[1].path]?.quality, MoveQuality.mistake);
      expect(updated.white.totalMoves, 1);
      expect(updated.black.totalMoves, 0);
      expect(updated.black.countOf(.mistake), 0);
    });
  });
}
