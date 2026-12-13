import 'dart:js_interop';

const pawnFallbackEnabled = true;

@JS('lmChessPawn')
external JSPromise<JSString> _requestPawn(
  JSString fen,
  JSArray<JSString> legal,
);

Future<String> pawnMove(String fen, List<String> legal) async {
  final result = await _requestPawn(
    fen.toJS,
    legal.map((move) => move.toJS).toList().toJS,
  ).toDart;
  return result.toDart;
}

Future<bool> pawnAvailable() async => await pawnMove('', const []) == 'ready';
