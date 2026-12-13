(() => {
  const workerUrl = new URL('worker.js', document.currentScript.src);
  let worker;
  let nextId = 0;
  const pending = new Map();

  function reset(error) {
    worker?.terminate();
    worker = undefined;
    for (const request of pending.values()) request.finish(error);
    pending.clear();
  }

  window.lmChessPawn = (fen, legal) => new Promise((resolve, reject) => {
    if (!worker) {
      worker = new Worker(workerUrl);
      worker.onmessage = ({data: {id, result, error}}) => {
        const request = pending.get(id);
        pending.delete(id);
        request?.finish(error ? new Error(error) : null, result);
      };
      worker.onerror = () => reset(new Error('Pawn worker failed to start or run'));
    }
    const id = nextId++;
    const timeout = setTimeout(() => reset(new Error('Pawn timed out')), 15000);
    pending.set(id, {
      finish(error, result) {
        clearTimeout(timeout);
        if (error) reject(error);
        else resolve(result);
      }
    });
    try {
      worker.postMessage({id, fen, legal});
    } catch (error) {
      reset(error);
    }
  });
})();
