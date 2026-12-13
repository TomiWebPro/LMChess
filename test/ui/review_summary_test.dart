import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:llm_chess_arena/src/review/quality.dart';
import 'package:llm_chess_arena/src/review/wintr_review.dart';
import 'package:llm_chess_arena/src/ui/widgets/review_summary.dart';

void main() {
  testWidgets(
    'compares exact White and Black counts at wide and compact sizes',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final report = ReviewReport(
        moves: [
          _move(0, MoveQuality.best),
          _move(1, MoveQuality.blunder),
          _move(2, MoveQuality.blunder),
          _move(3, MoveQuality.unsupported),
          _move(4, MoveQuality.best),
          _move(5, MoveQuality.blunder),
        ],
        whiteAccuracy: 84.2,
        blackAccuracy: 60,
      );
      for (final (width, scale) in [(640.0, 1.0), (282.0, 1.8)]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: MediaQuery(
                    data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                    child: SingleChildScrollView(
                      child: ReviewSummary(report: report),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.text('5 of 6 moves rated'), findsOneWidget);
        expect(find.text('84.2%'), findsOneWidget);
        expect(find.text('60.0%'), findsOneWidget);
        expect(find.bySemanticsLabel('Best, White 2, Black 0'), findsOneWidget);
        expect(
          find.bySemanticsLabel('Blunder, White 1, Black 2'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    semantics.dispose();
    },
  );
}

ReviewedMove _move(int index, MoveQuality quality) => ReviewedMove(
  moveIndex: index,
  moverIsWhite: index.isEven,
  beforeSource: 'stockfish-uci',
  afterSource: 'stockfish-uci',
  supported: quality != MoveQuality.unsupported,
  assessment: QualityAssessment(quality: quality, lossCp: null, rationale: ''),
);
