import 'dart:async';
import 'dart:math' as math;

import 'package:dartchess/dartchess.dart';
import 'package:deep_pick/deep_pick.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/model/analysis/analysis_controller.dart';
import 'package:lichess_mobile/src/model/analysis/game_review.dart';
import 'package:lichess_mobile/src/model/common/chess.dart';
import 'package:lichess_mobile/src/model/common/eval.dart';
import 'package:lichess_mobile/src/model/common/node.dart';
import 'package:lichess_mobile/src/model/common/uci.dart';
import 'package:lichess_mobile/src/model/engine/engine.dart';
import 'package:lichess_mobile/src/model/engine/engine_providers.dart';
import 'package:lichess_mobile/src/model/engine/engine_spec.dart';
import 'package:lichess_mobile/src/model/engine/engine_utils.dart';
import 'package:lichess_mobile/src/model/engine/evaluation_mixin.dart';
import 'package:lichess_mobile/src/model/engine/evaluation_preferences.dart';
import 'package:lichess_mobile/src/model/engine/opening_book.dart';
import 'package:lichess_mobile/src/model/engine/opponent_level.dart';
import 'package:lichess_mobile/src/model/engine/position_evaluator.dart';
import 'package:lichess_mobile/src/network/connectivity.dart';
import 'package:lichess_mobile/src/network/socket.dart';
import 'package:lichess_mobile/src/service/opening_service.dart';
import 'package:lichess_mobile/src/service/weights_service.dart';
import 'package:logging/logging.dart';
import 'package:multistockfish/multistockfish.dart';

final _logger = Logger('GameReviewController');

/// Minimum selectable search depth for local Stockfish 19 game review.
const kGameReviewMinDepth = 8;

/// Maximum selectable search depth for local Stockfish 19 game review.
const kGameReviewMaxDepth = 20;

/// Default search depth for the local Stockfish 19 pass in game review.
///
/// Mirrors chess-assistant's minimum depth of 14 in release builds so evaluations stay stable.
const kGameReviewDepth = kDebugMode ? 12 : 14;

/// Lifecycle state of a hybrid post-game review.
enum GameReviewStatus() { idle, running, done, cancelled, error }

/// Immutable state exposed by [gameReviewControllerProvider].
@immutable
class GameReviewState {
  const GameReviewState({
    this.status = .idle,
    this.summary,
    this.reviewedCount = 0,
    this.totalCount = 0,
    this.depth = kGameReviewDepth,
    this.isFullLocalFallback = false,
    this.errorMessage,
  });

  static const initial = GameReviewState();

  final GameReviewStatus status;
  final GameReviewSummary? summary;
  final int reviewedCount;
  final int totalCount;
  final int depth;
  final bool isFullLocalFallback;
  final String? errorMessage;

  bool get isRunning => status == .running;

  double? get progress => totalCount > 0 ? (reviewedCount / totalCount).clamp(0.0, 1.0) : null;

  GameReviewState copyWith({
    GameReviewStatus? status,
    GameReviewSummary? summary,
    int? reviewedCount,
    int? totalCount,
    int? depth,
    bool? isFullLocalFallback,
    String? errorMessage,
    bool clearSummary = false,
    bool clearError = false,
  }) {
    return GameReviewState(
      status: status ?? this.status,
      summary: clearSummary ? null : (summary ?? this.summary),
      reviewedCount: reviewedCount ?? this.reviewedCount,
      totalCount: totalCount ?? this.totalCount,
      depth: depth ?? this.depth,
      isFullLocalFallback: isFullLocalFallback ?? this.isFullLocalFallback,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

/// Provider running hybrid post-game review (Lichess server evals + targeted local Stockfish 19).
final gameReviewControllerProvider = NotifierProvider.autoDispose
    .family<GameReviewController, GameReviewState, AnalysisOptions>(
      GameReviewController.new,
      name: 'GameReviewControllerProvider',
    );

class _PositionEvalResult {
  const _PositionEvalResult({
    required this.primary,
    this.secondary,
    this.lines = const [],
    this.bestMove,
  });

  final ExternalEval primary;
  final ExternalEval? secondary;
  final List<ExternalEval> lines;
  final String? bestMove;
}

class GameReviewController(final AnalysisOptions options) extends Notifier<GameReviewState> {
  bool _cancelled = false;
  Search? _activeSearch;

  /// Cached MultiPV evaluations by FEN from Game Review & live variation checks.
  final Map<String, _PositionEvalResult> _evalCacheByFen = {};

  /// Mainline paths covered by the most recent Game Review run (kept immutable during variation
  /// exploration so sideline grading never overwrites mainline reviews or game stats).
  final Set<UciPath> _mainlinePaths = {};

  @override
  GameReviewState build() {
    ref.onDispose(() {
      _cancelled = true;
      _activeSearch?.stop();
      _activeSearch = null;
    });
    return GameReviewState.initial;
  }

  /// Updates the search depth used for future local Stockfish 19 review runs.
  void setDepth(int depth) {
    if (state.isRunning) return;
    final clamped = depth.clamp(kGameReviewMinDepth, kGameReviewMaxDepth);
    if (clamped == state.depth) return;
    state = state.copyWith(depth: clamped);
  }

  /// Runs the hybrid game review for the current analysis game.
  ///
  /// Pass 1 immediately classifies every mainline move from Lichess server evaluations when
  /// available (`Brilliant`, `Best`, `Excellent`, `Good`, `Inaccuracy`, `Mistake`, `Blunder`).
  /// Pass 2 runs on-device Stockfish 19 (`max(2, numEvalLines)`) only on `Best`/`Excellent`
  /// candidates (to upgrade qualifying moves to `Great`) and any positions missing a server eval.
  /// When no server evaluations exist, falls back to local Stockfish 19 across the entire game.
  Future<void> runReview({int? depth}) async {
    if (state.isRunning) return;

    final targetDepth = (depth ?? state.depth).clamp(kGameReviewMinDepth, kGameReviewMaxDepth);

    final analysisState = ref.read(analysisControllerProvider(options)).value;
    if (analysisState == null || !analysisState.isComputerAnalysisAllowed) return;

    final steps = collectMainlineSteps(analysisState.root);
    if (steps.isEmpty) return;

    _cancelled = false;
    _evalCacheByFen.clear();
    _mainlinePaths
      ..clear()
      ..addAll(steps.map((s) => s.path));
    final bookCount = await _countContiguousBookMoves(analysisState.variant, steps);
    if (!ref.mounted || _cancelled) return;

    final pass1 = buildServerEvalPass(steps, bookCount: bookCount);
    final reviewsByPath = <UciPath, MoveReview>{
      for (int i = 0; i < bookCount; i++)
        steps[i].path: MoveReview(
          ply: steps[i].ply,
          path: steps[i].path,
          san: steps[i].branch.sanMove.san,
          mover: steps[i].mover,
          quality: .book,
          winBefore: 50.0,
          winAfter: 50.0,
          winLoss: 0.0,
          accuracy: 100.0,
        ),
      ...pass1.reviews.unlock,
    };

    final positionsToEval = <int>{};
    if (pass1.hasServerEvals) {
      for (final idx in pass1.greatCandidateIndices) {
        positionsToEval.add(idx);
      }
      for (final idx in pass1.missingEvalIndices) {
        final hasBefore = idx == 0
            ? steps[0].beforePosition == Chess.initial
            : serverEvalForPosition(steps[idx - 1].branch) != null;
        final hasAfter = serverEvalForPosition(steps[idx].branch) != null;
        if (!hasBefore) positionsToEval.add(idx);
        if (!hasAfter) positionsToEval.add(idx + 1);
      }
    } else {
      for (int i = bookCount; i <= steps.length; i++) {
        positionsToEval.add(i);
      }
    }

    final orderedPositions = positionsToEval.toList()..sort();

    // Publish book moves + instant server-eval pass immediately before starting local Stockfish.
    state = GameReviewState(
      status: orderedPositions.isEmpty ? .done : .running,
      summary: pass1.hasServerEvals || bookCount > 0
          ? GameReviewSummary.fromReviews(
              reviewsByPath.values,
              usedServerAnalysis: pass1.hasServerEvals,
            )
          : null,
      reviewedCount: 0,
      totalCount: orderedPositions.length,
      depth: targetDepth,
      isFullLocalFallback: !pass1.hasServerEvals,
    );

    if (orderedPositions.isEmpty) return;

    final evalPrefs = ref.read(engineEvaluationPreferencesProvider);
    final targetMultiPv = math.max(2, evalPrefs.numEvalLines);
    final spec = await _resolveSpec(analysisState.variant, steps.first.beforePosition);
    if (!ref.mounted || _cancelled) return;

    // Pause live position evaluation so navigating with < / > never interrupts the shared engine.
    ref.read(positionEvaluatorProvider(analysisState.evaluationContext).notifier).stop();

    final analysisSocket = ref.read(analysisControllerProvider(options).notifier).analysisSocket;
    final deviceOnline = ref.read(isDeviceOnlineProvider);
    bool cloudEnabled = deviceOnline && analysisSocket.isConnected;
    int consecutiveCloudMisses = 0;

    final subscription = ref.listen<AsyncValue<Engine>>(engineProvider(spec), (_, _) {});
    try {
      final engine = await ref.read(engineProvider(spec).future);
      if (!ref.mounted || _cancelled) return;

      final localCache = <int, _PositionEvalResult>{};
      final reviewGameToken = options.contextId.value;
      int completed = 0;

      for (final posIndex in orderedPositions) {
        if (!ref.mounted || _cancelled) break;

        final position = posIndex < steps.length
            ? steps[posIndex].beforePosition
            : steps.last.afterPosition;
        final nodePath = posIndex == 0 ? UciPath.empty : steps[posIndex - 1].path;
        final existingNodeEval = posIndex == 0
            ? analysisState.root.eval
            : steps[posIndex - 1].branch.eval;

        final needsMultiPv2 =
            !pass1.hasServerEvals ||
            pass1.greatCandidateIndices.contains(posIndex) ||
            pass1.missingEvalIndices.contains(posIndex);
        final wantedMultiPv = needsMultiPv2 ? targetMultiPv : 1;

        _PositionEvalResult? result;

        // 1. Reuse any CloudEval already cached on the game tree (zero network, zero CPU).
        if (existingNodeEval is CloudEval && existingNodeEval.pvs.isNotEmpty) {
          result = _evalResultFromClientEval(existingNodeEval);
        }

        // 2. Ask the existing /analysis/socket/v5 WebSocket for a CloudEval using Lichess's
        // existing kLocalEngineAfterCloudEvalDelay timeout; stop after 2 consecutive misses.
        if (result == null &&
            cloudEnabled &&
            !position.isGameOver &&
            position.ply < 40) {
          final cloudEval = await _fetchCloudEvalViaSocket(
            socket: analysisSocket,
            position: position,
            path: nodePath,
            multiPv: wantedMultiPv,
          );
          if (!ref.mounted || _cancelled) break;
          if (cloudEval != null && cloudEval.pvs.isNotEmpty) {
            consecutiveCloudMisses = 0;
            result = _evalResultFromClientEval(cloudEval);
          } else {
            consecutiveCloudMisses++;
            if (consecutiveCloudMisses >= 2) {
              cloudEnabled = false;
            }
          }
        }

        // 3. Fall back to on-device Stockfish 19.
        result ??= await _evaluatePosition(
          engine: engine,
          position: position,
          variant: analysisState.variant,
          depth: targetDepth,
          threads: evalPrefs.numEngineCores,
          multiPv: wantedMultiPv,
          gameToken: reviewGameToken,
        );
        if (!ref.mounted || _cancelled) break;

        if (result != null) {
          localCache[posIndex] = result;
          _evalCacheByFen[position.fen] = result;
        }

        _recomputeAffectedMoves(
          steps: steps,
          posIndex: posIndex,
          bookCount: bookCount,
          pass1: pass1,
          localCache: localCache,
          reviewsByPath: reviewsByPath,
        );

        completed++;
        state = state.copyWith(
          summary: GameReviewSummary.fromReviews(
            reviewsByPath.values,
            usedServerAnalysis: pass1.hasServerEvals,
          ),
          reviewedCount: completed,
          totalCount: orderedPositions.length,
        );
      }

      if (!ref.mounted) return;
      state = state.copyWith(
        status: _cancelled ? .cancelled : .done,
        summary: GameReviewSummary.fromReviews(
          reviewsByPath.values,
          usedServerAnalysis: pass1.hasServerEvals,
        ),
        reviewedCount: completed,
        totalCount: orderedPositions.length,
      );
      if (evalPrefs.isEnabled) {
        ref.read(analysisControllerProvider(options).notifier).requestEval();
      }
    } catch (e, st) {
      _logger.warning('Game review failed', e, st);
      if (!ref.mounted) return;
      state = state.copyWith(
        status: _cancelled ? .cancelled : .error,
        errorMessage: _cancelled ? null : e.toString(),
      );
    } finally {
      _activeSearch = null;
      subscription.close();
    }
  }

  /// Stops an in-progress review while keeping any grades already computed.
  void cancel() {
    if (!state.isRunning) return;
    _cancelled = true;
    _activeSearch?.stop();
    _activeSearch = null;
    state = state.copyWith(status: .cancelled);
  }

  /// Cancels any active review and clears all computed grades.
  void clear() {
    _cancelled = true;
    _activeSearch?.stop();
    _activeSearch = null;
    _evalCacheByFen.clear();
    _mainlinePaths.clear();
    state = GameReviewState(depth: state.depth);
  }

  /// Grades an alternative/variation move live after Game Review has run, without altering the
  /// finished game's mainline counts or accuracy.
  void tryGradeVariation(UciPath path) {
    final summary = state.summary;
    if (summary == null || state.isRunning || path.isEmpty) return;
    if (_mainlinePaths.contains(path)) return;

    final analysisState = ref.read(analysisControllerProvider(options)).value;
    if (analysisState == null || !analysisState.isComputerAnalysisAllowed) return;

    final branches = analysisState.root.branchesOn(path).toList();
    if (branches.isEmpty) return;

    final branch = branches.last;
    final parentNode = branches.length > 1 ? branches[branches.length - 2] : analysisState.root;
    final prevBranch = branches.length > 1 ? branches[branches.length - 2] : null;
    final prevParentPos = branches.length > 2
        ? branches[branches.length - 3].position
        : (branches.length == 2 ? analysisState.root.position : null);

    // Cache live engine eval on the current node when usable so deeper moves in the line can
    // also be graded instantly.
    if (branch.eval case final eval? when _isUsableLiveEval(eval)) {
      final cached = _evalResultFromClientEval(eval);
      if (cached != null) _evalCacheByFen[branch.position.fen] = cached;
    }

    final parentResult = _resolveCachedEval(parentNode);
    if (parentResult == null) return;

    final playedUci = branch.sanMove.move.uci;
    ExternalEval? playedEvalOverride;
    ExternalEval? altBestEval;
    double? altBestWin;
    final mover = parentNode.position.turn;

    for (final line in parentResult.lines) {
      if (line.bestMove == playedUci) {
        playedEvalOverride ??= line;
      } else {
        final w = evalWinPctForSide(line, mover);
        if (altBestWin == null || w > altBestWin) {
          altBestWin = w;
          altBestEval = line;
        }
      }
    }

    // Fast path: move matched one of the parent's cached MultiPV lines.
    // Live path: wait until the new position has a usable eval (CloudEval or depth >= min(12, depth)).
    final afterEval = branch.position.isCheckmate
        ? ExternalEval(cp: null, mate: branch.position.turn == .white ? -1 : 1)
        : (branch.position.isStalemate || branch.position.isInsufficientMaterial)
        ? const ExternalEval(cp: 0, mate: null)
        : playedEvalOverride ??
              (branch.eval != null && _isUsableLiveEval(branch.eval!)
                  ? _evalResultFromClientEval(branch.eval!)?.primary
                  : _evalCacheByFen[branch.position.fen]?.primary);

    if (afterEval == null) return;

    final prevReview = prevBranch != null ? summary.reviewsByPath[path.penultimate] : null;
    final review = gradeMove(
      ply: branch.position.ply,
      path: path,
      san: branch.sanMove.san,
      move: branch.sanMove.move,
      previousMove: prevBranch?.sanMove.move,
      previousPosition: prevParentPos,
      beforePosition: parentNode.position,
      afterPosition: branch.position,
      mover: mover,
      evalBefore: parentResult.primary,
      evalAfter: afterEval,
      playedEvalOverride: playedEvalOverride,
      bestEvalForOnlyGood: parentResult.primary,
      secondBestEvalBefore: altBestEval,
      prevOpponentWinBefore: prevReview?.winBefore,
      prevOpponentWinLoss: prevReview?.winLoss,
      bestMove: parentResult.bestMove,
    );

    final existing = summary.reviewsByPath[path];
    if (existing != null &&
        existing.quality == review.quality &&
        existing.winLoss == review.winLoss) {
      return;
    }

    state = state.copyWith(summary: summary.withVariationReview(review));
  }

  bool _isUsableLiveEval(ClientEval eval) =>
      eval is CloudEval || (eval is LocalEval && eval.depth >= math.min(12, state.depth));

  _PositionEvalResult? _resolveCachedEval(ViewNode node) {
    final cached = _evalCacheByFen[node.position.fen];
    if (cached != null) return cached;
    if (node.eval case final eval? when eval.pvs.isNotEmpty) {
      return _evalResultFromClientEval(eval);
    }
    if (node is ViewBranch) {
      final serverEval = serverEvalForPosition(node);
      if (serverEval != null) {
        return _PositionEvalResult(
          primary: serverEval,
          lines: [serverEval],
          bestMove: serverEval.bestMove,
        );
      }
    }
    return null;
  }

  _PositionEvalResult? _evalResultFromClientEval(ClientEval eval) {
    if (eval.pvs.isEmpty) return null;
    final lines = [
      for (final pv in eval.pvs)
        ExternalEval(
          cp: pv.cp,
          mate: pv.mate,
          depth: eval.depth,
          bestMove: pv.moves.firstOrNull,
        ),
    ];
    final primary = lines.first;
    return _PositionEvalResult(
      primary: primary,
      secondary: lines.length > 1 ? lines[1] : null,
      lines: lines,
      bestMove: primary.bestMove,
    );
  }

  Future<CloudEval?> _fetchCloudEvalViaSocket({
    required SocketClient socket,
    required Position position,
    required UciPath path,
    required int multiPv,
  }) async {
    try {
      socket.send('evalGet', {
        'fen': position.fen,
        'path': path.value,
        if (position.rule != Rule.chess) 'variant': Variant.fromRule(position.rule).name,
        'mpv': multiPv,
      });

      await for (final event in socket.stream
          .where((e) => e.topic == 'evalHit')
          .timeout(kLocalEngineAfterCloudEvalDelay)) {
        final hitPath = pick(event.data, 'path').asStringOrThrow();
        if (hitPath != path.value) continue;

        final nodes = pick(event.data, 'knodes').asIntOrThrow() * 1000;
        final depth = pick(event.data, 'depth').asIntOrThrow();
        final pvs = pick(event.data, 'pvs')
            .asListOrThrow(
              (pv) => PvData(
                moves: pv('moves').asStringOrThrow().split(' ').toIList(),
                cp: pv('cp').asIntOrNull(),
                mate: pv('mate').asIntOrNull(),
              ),
            )
            .toIList();

        return CloudEval(depth: depth, nodes: nodes, pvs: pvs, position: position);
      }
    } catch (e, st) {
      _logger.fine('Cloud eval via socket timed out or unavailable', e, st);
    }
    return null;
  }

  static String _normalizeStandardUci(SanMove sanMove) {
    final uci = sanMove.move.uci;
    if (!sanMove.isCastles) return uci;
    return switch (uci) {
      'e1h1' => 'e1g1',
      'e1a1' => 'e1c1',
      'e8h8' => 'e8g8',
      'e8a8' => 'e8c8',
      _ => uci,
    };
  }

  /// Counts contiguous opening moves from move 1 using all move-order prefixes from Lichess's
  /// bundled `chess_openings.db` (matching Chess-Review's offline book) plus `book-high.bin`.
  Future<int> _countContiguousBookMoves(Variant variant, List<MainlineStep> steps) async {
    if (!kOpeningAllowedVariants.contains(variant) || steps.isEmpty) return 0;
    if (steps.first.beforePosition != Chess.initial) return 0;

    final openingService = ref.read(openingServiceProvider);
    Set<String> uciPrefixes = const {};
    try {
      uciPrefixes = await openingService.loadUciPrefixes();
    } catch (e, st) {
      _logger.fine('Opening prefix DB load failed', e, st);
    }

    final polyglotBook = variant == .standard
        ? await ref.read(maiaBookServiceProvider).bookFor(MaiaRating.maia1900)
        : null;

    final uciLine = StringBuffer();
    int count = 0;
    for (int i = 0; i < steps.length; i++) {
      if (!ref.mounted || _cancelled) break;
      final step = steps[i];
      if (i > 0) uciLine.write(' ');
      uciLine.write(_normalizeStandardUci(step.branch.sanMove));

      final inPrefixes = uciPrefixes.contains(uciLine.toString());
      final playedUci = step.branch.sanMove.move.uci;
      final inPolyglot =
          !inPrefixes &&
          polyglotBook != null &&
          polyglotBook.movesFor(step.beforePosition).any((m) => m.uci == playedUci);
      if (!inPrefixes && !inPolyglot) break;
      count++;
    }
    return count;
  }

  void _recomputeAffectedMoves({
    required List<MainlineStep> steps,
    required int posIndex,
    required int bookCount,
    required ServerEvalPassResult pass1,
    required Map<int, _PositionEvalResult> localCache,
    required Map<UciPath, MoveReview> reviewsByPath,
  }) {
    final indicesToUpdate = <int>{
      if (posIndex >= bookCount &&
          posIndex < steps.length &&
          (!pass1.hasServerEvals ||
              pass1.greatCandidateIndices.contains(posIndex) ||
              pass1.missingEvalIndices.contains(posIndex)))
        posIndex,
      if (posIndex > bookCount &&
          (!pass1.hasServerEvals || pass1.missingEvalIndices.contains(posIndex - 1)))
        posIndex - 1,
    };

    for (final stepIdx in indicesToUpdate) {
      final step = steps[stepIdx];
      final localBefore = localCache[stepIdx];
      final localAfter = localCache[stepIdx + 1];

      final serverBefore = stepIdx == 0
          ? (step.beforePosition == Chess.initial ? const ExternalEval(cp: 25, mate: null) : null)
          : serverEvalForPosition(steps[stepIdx - 1].branch);
      final serverAfter = serverEvalForPosition(step.branch);

      final evalBefore = pass1.hasServerEvals && !pass1.missingEvalIndices.contains(stepIdx)
          ? (serverBefore ?? localBefore?.primary)
          : (localBefore?.primary ?? serverBefore);
      final evalAfter = pass1.hasServerEvals && !pass1.missingEvalIndices.contains(stepIdx)
          ? (serverAfter ?? localAfter?.primary)
          : (localAfter?.primary ?? serverAfter);

      if (evalBefore == null || evalAfter == null) continue;

      final playedUci = step.branch.sanMove.move.uci;
      final localLines = localBefore?.lines ?? const <ExternalEval>[];
      // If the played move appeared in any returned MultiPV line, use that line's score directly
      // to eliminate horizon mismatch (matching Chess-Review).
      ExternalEval? playedEvalOverride;
      ExternalEval? altBestEval;
      double? altBestWin;
      for (final line in localLines) {
        if (line.bestMove == playedUci) {
          playedEvalOverride ??= line;
        } else {
          final w = evalWinPctForSide(line, step.mover);
          if (altBestWin == null || w > altBestWin) {
            altBestWin = w;
            altBestEval = line;
          }
        }
      }

      final secondBest = localBefore != null ? altBestEval : null;
      final bestMove = localBefore?.bestMove ?? evalBefore.bestMove;

      final prevReview = stepIdx > 0 ? reviewsByPath[steps[stepIdx - 1].path] : null;
      reviewsByPath[step.path] = gradeMove(
        ply: step.ply,
        path: step.path,
        san: step.branch.sanMove.san,
        move: step.branch.sanMove.move,
        previousMove: stepIdx > 0 ? steps[stepIdx - 1].branch.sanMove.move : null,
        previousPosition: stepIdx > 0 ? steps[stepIdx - 1].beforePosition : null,
        beforePosition: step.beforePosition,
        afterPosition: step.afterPosition,
        afterReplyPosition: stepIdx + 1 < steps.length ? steps[stepIdx + 1].afterPosition : null,
        afterRecapturePosition: stepIdx + 2 < steps.length
            ? steps[stepIdx + 2].afterPosition
            : null,
        afterSecondRecapturePosition: stepIdx + 4 < steps.length
            ? steps[stepIdx + 4].afterPosition
            : null,
        mover: step.mover,
        evalBefore: evalBefore,
        evalAfter: evalAfter,
        playedEvalOverride: playedEvalOverride,
        bestEvalForOnlyGood: localBefore?.primary,
        secondBestEvalBefore: secondBest,
        prevOpponentWinBefore: prevReview?.winBefore,
        prevOpponentWinLoss: prevReview?.winLoss,
        bestMove: bestMove,
      );
    }
  }

  Future<_PositionEvalResult?> _evaluatePosition({
    required Engine engine,
    required Position position,
    required Variant variant,
    required int depth,
    required int threads,
    required int multiPv,
    required Object gameToken,
  }) async {
    if (position.isCheckmate) {
      return _PositionEvalResult(
        primary: ExternalEval(cp: null, mate: position.turn == .white ? -1 : 1),
      );
    }
    if (position.isStalemate || position.isInsufficientMaterial) {
      return const _PositionEvalResult(primary: ExternalEval(cp: 0, mate: null));
    }

    final search = engine.search(
      SearchRequest(
        initialPosition: position,
        moves: const IListConst([]),
        variant: variant,
        limit: DepthLimit(depth),
        threads: threads,
        multiPv: multiPv,
        game: gameToken,
      ),
    );
    _activeSearch = search;

    final bestByPv = <int, UciInfo>{};
    final sub = search.infos.listen((info) {
      if (info.isLowerBound || info.isUpperBound) return;
      final existing = bestByPv[info.multiPv];
      if (existing == null || info.depth >= existing.depth) {
        bestByPv[info.multiPv] = info;
      }
    });

    try {
      final bestMove = await search.bestMove;
      if (_cancelled) return null;
      // If another caller superseded this search, bestMove completes with null without _cancelled
      // being set — do not accept a truncated/shallow eval.
      if (bestMove == null) return null;

      final pv1 = bestByPv[1];
      if (pv1 == null) return null;

      final whiteSign = position.turn == .white ? 1 : -1;
      final pvKeys = bestByPv.keys.toList()..sort();
      final lines = [for (final k in pvKeys) _uciInfoToWhiteEval(bestByPv[k]!, whiteSign)];
      final primary = lines.first;
      final secondary = lines.length > 1 ? lines[1] : null;

      return _PositionEvalResult(
        primary: primary,
        secondary: secondary,
        lines: lines,
        bestMove: bestMove,
      );
    } finally {
      await sub.cancel();
      if (identical(_activeSearch, search)) {
        _activeSearch = null;
      }
    }
  }

  ExternalEval _uciInfoToWhiteEval(UciInfo info, int whiteSign) {
    return ExternalEval(
      cp: info.cp != null ? info.cp! * whiteSign : null,
      mate: info.mate != null ? info.mate! * whiteSign : null,
      depth: info.depth,
      bestMove: info.pv.firstOrNull,
    );
  }

  Future<EngineSpec> _resolveSpec(Variant variant, Position initialPosition) async {
    final flavor = officialStockfishVariants.contains(variant) &&
            !hasNonStandardMaterial(initialPosition)
        ? ref.read(engineEvaluationPreferencesProvider).enginePref.flavor
        : StockfishFlavor.variant;

    switch (flavor) {
      case StockfishFlavor.variant:
        return const StockfishSpec.fairy();
      case StockfishFlavor.light:
        return const StockfishSpec.light();
      case StockfishFlavor.latestNoNNUE:
        final nnueService = ref.read(stockfishNnueServiceProvider);
        if (await nnueService.checkNNUEFile()) {
          return StockfishSpec.latest(nnuePath: nnueService.nnueFile.path);
        }
        return const StockfishSpec.light();
    }
  }
}
