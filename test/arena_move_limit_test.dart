import 'package:flutter_test/flutter_test.dart';
import 'package:llm_chess_arena/src/agent/agent_config.dart';
import 'package:llm_chess_arena/src/arena/scheduler.dart';
import 'package:llm_chess_arena/src/arena/tournament.dart';
import 'package:llm_chess_arena/src/chess/piece.dart';
import 'package:llm_chess_arena/src/llm/provider.dart';
import 'package:llm_chess_arena/src/ui/backend/arena_runner.dart';
import 'package:llm_chess_arena/src/ui/backend/telemetry_logs.dart';

void main() {
  test('Arena gives each side 600 turns before adjudicating the cap', () async {
    final variants = VariantReviewLog();
    final runner = ArenaRunner(
      log: StatsLog(),
      reviews: ReviewLog(),
      variantReviews: variants,
    );
    final config = TournamentConfig(
      id: 'arena-limit',
      name: 'Move limit',
      agentIds: ['white', 'black'],
      games: 1,
      mode: 'chaotic',
    );
    const pairing = Pairing(
      gameId: 'limit-game',
      whiteAgentId: 'white',
      blackAgentId: 'black',
      roundIndex: 0,
    );
    const agents = {
      'white': AgentConfig(
        id: 'white',
        name: 'White',
        providerId: ProviderId.mock,
        model: 'mock',
      ),
      'black': AgentConfig(
        id: 'black',
        name: 'Black',
        providerId: ProviderId.mock,
        model: 'mock',
      ),
    };

    var limit = 0;
    await runner.runStandard(
      config: config,
      pairing: pairing,
      agents: agents,
      seed: 1,
      isCancelled: () => true,
      onOrchestrator: (orch) => limit = orch?.config.maxMoves ?? limit,
      turnProviderFactory: (_, _, {seed, phrase}) async =>
          throw StateError('should not start a provider'),
    );
    expect(limit, 1200);

    var white = 0;
    var black = 0;
    final result = await runner.runChaotic(
      config: config,
      pairing: pairing,
      agents: agents,
      seed: 1,
      humanTurns: {
        PieceColor.white: (_) async => (white++).isEven ? 'g1f3' : 'f3g1',
        PieceColor.black: (_) async => (black++).isEven ? 'g8f6' : 'f6g8',
      },
      turnProviderFactory: (_, _, {seed, phrase}) async =>
          throw StateError('should not start a provider'),
    );
    expect(white, 600);
    expect(black, 600);
    expect(variants.latest?.plies.length, 1200);
    expect(variants.latest?.reason, 'maxMoves');
    expect(variants.latest?.outcome, '1/2-1/2');
    expect(result.result, TournamentGameResult.draw);
  });
}
