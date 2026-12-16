import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:llm_chess_arena/src/arena/elo.dart' show EloService;
import 'package:llm_chess_arena/src/llm/mock_provider.dart';
import 'package:llm_chess_arena/src/llm/tool_schema.dart' show MoveToolCall;
import 'package:llm_chess_arena/src/llm/validation.dart' show FailureKind;
import 'package:llm_chess_arena/src/ui/backend_bridge.dart'
    show QualityLog, StatsLog, clockProvider, turnProviderFactoryProvider;
import 'package:llm_chess_arena/src/ui/screens/arena_screen.dart'
    show ArenaScreen;
import 'package:llm_chess_arena/src/ui/screens/game_screen.dart'
    show GameScreen, SeatKind;
import 'package:llm_chess_arena/src/ui/screens/stats_screen.dart'
    show StatsScreen;
import 'package:llm_chess_arena/src/ui/ui_models.dart'
    show AgentListStore, agentListProvider;
import 'package:llm_chess_arena/src/ui/widgets/boards.dart' show EvalBar;
import 'package:llm_chess_arena/src/ui/widgets/chessboard.dart'
    show Chessboard;

import '../support/arena_test_harness.dart' as harness;

List<Override> _gameOverrides() => <Override>[
  turnProviderFactoryProvider.overrideWithValue((
    config,
    legalUcis, {
    seed,
    phrase,
  }) async {
    if (legalUcis.isEmpty) {
      return MockProvider(
        script: const <Object>[FailureKind.incompleteResponse],
        model: config.model,
      );
    }
    final uci = legalUcis.first;
    return MockProvider(
      script: <Object>[
        MoveToolCall(
          from: uci.substring(0, 2),
          to: uci.substring(2, 4),
          promotion: uci.length > 4 ? uci.substring(4, 5) : null,
          phrase: phrase,
        ),
      ],
      model: config.model,
      stepDelay: Duration.zero,
    );
  }),
  clockProvider.overrideWithValue(() => DateTime.utc(2026, 1, 1)),
];

void main() {
  group('Large-screen responsive layout', () {
    testWidgets('vertical EvalBar renders cleanly without overflow', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: EvalBar(score: 1.8, direction: Axis.vertical),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('+1.8'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'GameScreen at 1920x1080 centers balanced board + split panel + vertical eval bar',
      (tester) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: _gameOverrides(),
            child: const MaterialApp(
              home: Scaffold(
                body: GameScreen(
                  autostart: false,
                  initialWhiteKind: SeatKind.agent,
                  initialBlackKind: SeatKind.agent,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final boardRect = tester.getRect(find.byType(Chessboard));
        final evalRect = tester.getRect(find.byType(EvalBar));
        expect(boardRect.width, closeTo(boardRect.height, 0.01));
        expect(evalRect.height, closeTo(boardRect.height, 0.01));
        expect(evalRect.right, lessThan(boardRect.left));
        expect(find.text('Moves'), findsOneWidget);
        expect(find.text('Activity'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('StatsScreen chart cards align to equal heights per row', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final stats = StatsLog();
      stats.logTurn(gameId: 'g1', agentId: 'a1', latencyMs: 320);
      stats.logGameEnd(gameId: 'g1', agentId: 'a1', result: 'win');
      final quality = QualityLog()..setAll(<String>['!!', '!']);

      await tester.pumpWidget(
        ProviderScope(
          overrides: harness.telemetryOverrides(stats: stats, quality: quality),
          child: const MaterialApp(home: Scaffold(body: StatsScreen())),
        ),
      );
      await tester.pumpAndSettle();

      final outcomesCard = find.ancestor(
        of: find.text('Outcomes'),
        matching: find.byType(Card),
      );
      final qualityCard = find.ancestor(
        of: find.text('Quality distribution'),
        matching: find.byType(Card),
      );
      expect(
        tester.getRect(outcomesCard.first).height,
        closeTo(tester.getRect(qualityCard.first).height, 0.01),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'ArenaScreen pre-start wide layout renders Setup + Participants preview',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 1000);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ...harness.fakeOverrides(),
              agentListProvider.overrideWith(
                (ref) => AgentListStore(seedDemos: true),
              ),
            ],
            child: MaterialApp(
              home: Scaffold(body: ArenaScreen(elo: EloService())),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('Participants'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
