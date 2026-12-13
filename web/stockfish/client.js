(() => {
  const workerUrl = new URL('stockfish-19-lite-single.js', document.currentScript.src);

  window.lmChessReviewEngine = () => {
    const worker = new Worker(workerUrl);
    let pending;
    let closed = false;

    function settle(error, lines) {
      const request = pending;
      pending = undefined;
      if (!request) return;
      clearTimeout(request.timer);
      if (error) request.reject(error);
      else request.resolve(lines);
    }

    function dispose(error = new Error('Review engine closed')) {
      if (closed) return;
      closed = true;
      worker.terminate();
      settle(error);
    }

    worker.onerror = () => dispose(new Error('Browser Stockfish worker failed'));
    worker.onmessage = ({data}) => {
      if (!pending || typeof data !== 'string') return;
      for (const rawLine of data.split('\n')) {
        const line = rawLine.trim();
        if (line.startsWith('info ') || line.startsWith('bestmove ')) {
          pending.lines.push(line);
        }
        if (line.startsWith(pending.end)) {
          settle(null, pending.lines);
          break;
        }
      }
    };

    function command(commands, end) {
      return new Promise((resolve, reject) => {
        if (closed || pending) {
          reject(new Error(closed ? 'Review engine is closed' : 'Review engine is busy'));
          return;
        }
        pending = {
          end, resolve, reject, lines: [],
          timer: setTimeout(() => dispose(new Error('Browser Stockfish timed out')), 15000),
        };
        try {
          for (const line of commands) worker.postMessage(line);
        } catch (error) {
          dispose(error);
        }
      });
    }

    return {
      async connect() {
        await command(['uci'], 'uciok');
        await command(['setoption name Hash value 16', 'isready'], 'readyok');
      },
      search(fen, depth, move) {
        return command([
          'position fen ' + fen,
          'go depth ' + depth + (move ? ' searchmoves ' + move : ''),
        ], 'bestmove ');
      },
      dispose,
    };
  };
})();
