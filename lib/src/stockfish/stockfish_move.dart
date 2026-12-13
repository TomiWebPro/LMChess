/// Stockfish move picker for gameplay seats.
///
/// Unlike the LLM providers, Stockfish needs the concrete FEN at turn time
/// (the [AgentRequest] prompt carries only rendered board text, never the
/// FEN). So instead of a long-lived [LlmProvider], this exposes a per-turn
/// factory: connect the embedded engine with an Elo-capped personality,
/// evaluate the live FEN, and script a one-shot [MockProvider] with the
/// engine's pick — exactly like [mockAwareProvider] scripts mock turns.
/// The full [AgentRunner] validation + orchestrator fallback path still runs.
library;

import '../chess/fen.dart';
import '../chess/square.dart';
import '../llm/mock_provider.dart';
import '../llm/provider.dart';
import '../llm/tool_schema.dart' show uciToMoveToolCall;
import '../review/embedded_engine.dart';
import '../review/engine_adapter.dart';
import '../review/stockfish_evaluator.dart';
import '../review/variant_projection.dart';
import '../review/variant_review.dart';
import '../variant/chaotic_engine.dart';
import '../variant/interpretation.dart';
import '../variant/variant_board.dart';
import 'pawn_stub.dart' if (dart.library.js_interop) 'pawn_web.dart';

export 'pawn_stub.dart'
    if (dart.library.js_interop) 'pawn_web.dart'
    show pawnFallbackEnabled;

/// Checks the gameplay engine for this platform.
Future<bool> gameplayEngineAvailable() =>
    pawnFallbackEnabled ? pawnAvailable() : EmbeddedEngine.isAvailable();

/// Minimum/maximum Elo accepted by Stockfish 19 `UCI_Elo`.
const int kStockfishMinElo = 400;

/// Maximum Elo accepted by Stockfish 19 `UCI_Elo`.
const int kStockfishMaxElo = 3600;

/// Default Elo for ad-hoc Stockfish seats.
const int kStockfishDefaultElo = 1500;

/// Builds a one-shot provider whose single scripted move is Stockfish's
/// choice for [fen], playing at [elo] strength.
///
/// Flow: availability probe → evaluator with
/// `{UCI_LimitStrength: true, UCI_Elo: <clamped elo>}` → `connect()` →
/// `evaluate(fen)` → dispose → script a [MockProvider] with the best move.
/// The engine's `bestMoveUci` is preferred only when it is in [legalUcis]
/// (case-insensitive); otherwise the first legal UCI is used so the runner
/// never sees an illegal script.
///
/// Throws [StateError] with the platform's honest reason when the embedded
/// binary cannot run on native platforms or when evaluation yields no
/// usable move — callers surface this in the game UI error path.
/// On the web, Pawn chooses the move at its fixed model strength.
Future<LlmProvider> stockfishMoveProvider(
  String fen,
  List<String> legalUcis, {
  int elo = kStockfishDefaultElo,
  String? phrase,
}) async {
  if (legalUcis.isEmpty) {
    throw StateError('Stockfish has no legal moves to choose from.');
  }
  if (pawnFallbackEnabled) {
    final pick = await pawnMove(fen, legalUcis);
    if (!legalUcis.contains(pick)) {
      throw StateError('Pawn returned a move outside the legal move list.');
    }
    return MockProvider(
      script: <Object>[uciToMoveToolCall(pick, phrase: 'Pawn move')],
      model: 'pawn-1m',
    );
  }
  final clamped = elo.clamp(kStockfishMinElo, kStockfishMaxElo);
  if (!await EmbeddedEngine.isAvailable()) {
    throw StateError(await EmbeddedEngine.explanatoryError());
  }
  final engine = _gameplayEvaluator(clamped);
  try {
    await engine.connect();
    final result = await engine.evaluate(
      fen,
      timeout: const Duration(seconds: 10),
    );
    final pick = _chooseMove(result.bestMoveUci, legalUcis);
    if (pick == null) {
      throw StateError('Stockfish returned no usable move.');
    }
    return MockProvider(
      script: <Object>[uciToMoveToolCall(pick, phrase: phrase)],
      model: 'stockfish-elo$clamped',
    );
  } finally {
    await engine.dispose();
  }
}

StockfishEvaluator _gameplayEvaluator(int elo) => StockfishEvaluator(
  options: {
    'Threads': '1',
    'Hash': '64',
    'UCI_LimitStrength': 'true',
    'UCI_Elo': '$elo',
  },
);

/// Chooses a Chaotic attempt using standard projections of the variant board.
/// If a projection offers no move, compares projected successor positions.
Future<LlmProvider> chaoticStockfishMoveProvider(
  VariantBoard board,
  List<String> attempts, {
  required int elo,
  required int seed,
  PositionEvaluator? evaluator,
}) async {
  const projector = VariantPositionProjector(maxProjections: 3);
  final projected = projector.project(board).positions;
  final clamped = elo.clamp(kStockfishMinElo, kStockfishMaxElo);
  LlmProvider scriptedMove(String uci, String phrase) => MockProvider(
    script: [uciToMoveToolCall(uci, phrase: phrase)],
    model: 'stockfish-elo$clamped',
  );
  bool availableOrigin(String uci) =>
      isUciMove(uci) &&
      board.pieceAt(Square.fromName(uci.substring(0, 2)))?.color ==
          board.sideToMove;

  if (pawnFallbackEnabled && evaluator == null) {
    for (final position in projected) {
      final legal = parseFen(position.fen)
          .legalMoves()
          .map((move) => move.uci)
          .where(availableOrigin)
          .toList();
      if (legal.isNotEmpty) {
        return stockfishMoveProvider(position.fen, legal, elo: clamped);
      }
    }
  }
  final engine = evaluator == null && !pawnFallbackEnabled
      ? _gameplayEvaluator(clamped)
      : null;
  try {
    await engine?.connect();
    final scorer = evaluator ?? engine ?? HeuristicEvaluator();
    for (final position in projected) {
      final result = await scorer.evaluate(position.fen);
      final best = result.bestMoveUci;
      if (best != null && result.supported && availableOrigin(best)) {
        return scriptedMove(best, 'Stockfish projection');
      }
    }

    final candidates = [
      for (final uci in attempts)
        (
          uci: uci,
          move: ChaoticRules.interpret(
            board,
            AttemptedMove(
              fromSquareName: uci.substring(0, 2),
              toSquareName: uci.substring(2, 4),
              promotion: uci.length > 4 ? uci.substring(4) : null,
            ),
            seed: seed,
          ).selected,
        ),
    ]..sort((a, b) => b.move.scoreCp.compareTo(a.move.scoreCp));
    if (candidates.isEmpty) {
      throw StateError('No Chaotic move attempts available.');
    }
    final review = VariantReviewService(
      evaluator: scorer,
      options: const VariantReviewOptions(
        maxProjections: 2,
        perEvaluationTimeout: Duration(seconds: 2),
        gameBudget: Duration(seconds: 3),
      ),
    );
    var pick = candidates.first.uci;
    var bestScore = double.negativeInfinity;
    var phrase = 'Variant estimate';
    for (final candidate in candidates.take(4)) {
      final result = await review.evaluateBoard(candidate.move.resultingBoard);
      final cp = result.scoreCp;
      if (cp == null) continue;
      final score = board.sideToMove.isWhite ? cp : -cp;
      if (score > bestScore) {
        pick = candidate.uci;
        bestScore = score.toDouble();
        phrase = result.source == EngineSources.stockfishUci
            ? 'Stockfish projection'
            : 'Variant estimate';
      }
    }
    return scriptedMove(pick, phrase);
  } finally {
    await engine?.dispose();
  }
}

/// Picks the engine's move when legal, else the first legal UCI.
String? _chooseMove(String? best, List<String> legalUcis) {
  if (best != null) {
    final want = best.trim().toLowerCase();
    for (final uci in legalUcis) {
      if (uci.toLowerCase() == want) return uci;
    }
  }
  return legalUcis.first;
}
