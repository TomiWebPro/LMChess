import 'package:flutter_test/flutter_test.dart';
import 'package:llm_chess_arena/src/chess/fen.dart';
import 'package:llm_chess_arena/src/chess/position.dart';
import 'package:llm_chess_arena/src/review/engine_adapter.dart';
import 'package:llm_chess_arena/src/review/quality.dart';
import 'package:llm_chess_arena/src/review/wintr_review.dart';
import 'package:llm_chess_arena/src/ui/backend/review_resolver.dart';

void main() {
  test(
    'review reconstructs from the stored starting position and side to move',
    () {
      final review = reviewInputsFor(
        const ReviewGame(
          id: 'black-first',
          whiteLabel: 'White',
          blackLabel: 'Black',
          fens: ['4k3/8/8/8/8/8/8/R3K3 b - - 0 1'],
          ucis: ['e8e7'],
        ),
      );
      expect(review.single.moverIsWhite, isFalse);
      expect(review.single.fenAfterOrVariantJson, contains(' w '));
    },
  );

  final fen = Position.initial().toFen();

  ReviewMoveInput move(String uci, {bool white = true}) => ReviewMoveInput(
    fenBefore: fen,
    fenAfterOrVariantJson: fen,
    moverIsWhite: white,
    playedUci: uci,
  );

  test('heuristic estimates do not generate grades or accuracy', () async {
    final service = WintrReviewService(evaluator: HeuristicEvaluator());
    final result = await service.reviewGame([move('a2a3')]);
    expect(result.moves.single.afterCp, isNotNull);
    expect(result.moves.single.assessment.quality, MoveQuality.unsupported);
    expect(result.whiteAccuracy, isNull);
    expect(result.keyMoments, isEmpty);
  });

  test('grades the played move by searching it from the same root', () async {
    final engine = _RootEngine(playedCp: -621);
    final service = WintrReviewService(evaluator: engine);
    final report = await service.reviewGame([move('e2e4'), move('a2a3')]);
    expect(engine.forcedSearches, [(fen, 'a2a3')]);
    expect(report.moves.first.assessment.quality, MoveQuality.best);
    expect(report.moves.last.assessment.quality, MoveQuality.blunder);
    expect(report.moves.last.bestMoveUci, 'e2e4');
    expect(report.moves.last.assessment.lossCp, 661);
    expect(report.qualityCounts, {'best': 1, 'blunder': 1});
    expect(report.keyMoments.single.quality, MoveQuality.blunder);
    expect(report.whiteAccuracy, lessThan(100));
  });

  test('search disagreement cannot grade another move as best', () async {
    final engine = _RootEngine(playedCp: 90);
    final service = WintrReviewService(evaluator: engine);
    final result = await service.reviewGame([move('a2a3')]);
    expect(result.moves.single.assessment.quality, MoveQuality.excellent);
    expect(result.moves.single.assessment.lossCp, 0);
  });

  test('Black loses ground when their move improves the White score', () async {
    final engine = _RootEngine(playedCp: 350, bestMove: 'e7e5');
    final service = WintrReviewService(evaluator: engine);
    final result = await service.reviewGame([move('a7a6', white: false)]);
    expect(result.moves.single.assessment.lossCp, 310);
    expect(result.moves.single.assessment.quality, MoveQuality.blunder);
  });
}

class _RootEngine implements RootMoveEvaluator {
  _RootEngine({required this.playedCp, this.bestMove = 'e2e4'});

  final int playedCp;
  final String bestMove;
  final forcedSearches = <(String, String)>[];

  @override
  String get name => EngineSources.stockfishUci;

  @override
  bool get supportsVariant => false;

  @override
  Future<EvalResult> evaluate(String fenOrVariantJson) async =>
      EvalResult(scoreCp: 40, bestMoveUci: bestMove, source: name);

  @override
  Future<EvalResult> evaluateMove(String fen, String uci) async {
    forcedSearches.add((fen, uci));
    return EvalResult(scoreCp: playedCp, bestMoveUci: uci, source: name);
  }
}
