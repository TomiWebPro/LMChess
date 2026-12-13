import 'dart:js_interop';

import 'engine_adapter.dart';

@JS('lmChessReviewEngine')
external _WorkerClient _createClient();

extension type _WorkerClient(JSObject _) implements JSObject {
  external JSPromise<JSAny?> connect();
  external JSPromise<JSArray<JSString>> search(
    JSString fen,
    JSNumber depth,
    JSString move,
  );
  external void dispose();
}

Future<({PositionEvaluator evaluator, void Function() dispose})?>
connectBrowserStockfish() async {
  final client = _createClient();
  try {
    await client.connect().toDart;
    return (
      evaluator: _BrowserStockfish(client),
      dispose: () => client.dispose(),
    );
  } catch (_) {
    client.dispose();
    rethrow;
  }
}

class _BrowserStockfish implements RootMoveEvaluator {
  final _WorkerClient _client;

  _BrowserStockfish(this._client);

  @override
  String get name => EngineSources.stockfishUci;

  @override
  bool get supportsVariant => false;

  @override
  Future<EvalResult> evaluate(String fenOrVariantJson) =>
      _search(fenOrVariantJson, '');

  @override
  Future<EvalResult> evaluateMove(String fen, String uci) => isUciMove(uci)
      ? _search(fen, uci)
      : Future.value(EvalResult.unsupported(name));

  Future<EvalResult> _search(String input, String uci) async {
    final fen = extractUciFen(input);
    if (fen == null) return EvalResult.unsupported(name);

    final lines = await _client.search(fen.toJS, 12.toJS, uci.toJS).toDart;
    ({int depth, int scoreStm})? score;
    String? bestMove;
    for (final item in lines.toDart) {
      final line = item.toDart;
      if (line.startsWith('bestmove ')) {
        final move = line.split(RegExp(r'\s+'))[1];
        if (isUciMove(move)) bestMove = move;
      } else {
        final parsed = parseUciInfoScore(line);
        if (parsed != null && (score == null || parsed.depth >= score.depth)) {
          score = parsed;
        }
      }
    }
    if (score == null || (uci.isNotEmpty && bestMove != uci)) {
      return EvalResult.unsupported(name);
    }
    return EvalResult(
      scoreCp: uciWhiteToMove(fen) ? score.scoreStm : -score.scoreStm,
      source: name,
      depth: score.depth,
      bestMoveUci: bestMove,
    );
  }
}
