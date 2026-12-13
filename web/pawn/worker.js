// Inference port of d3xvn/pawn's model.py and board.py (MIT, see LICENSE).
// Checkpoint: https://huggingface.co/d3xvn/pawn/tree/9ea0dd5fe91b95b2cb8b1cb8b7960c6a2f23a616
const squares = 64;
const width = 96;
const heads = 4;
const headWidth = width / heads;
const policyWidth = 32;

async function loadWeights() {
  const response = await fetch(new URL('pawn-1m.safetensors', self.location.href));
  if (!response.ok) throw new Error('Pawn weights could not be loaded');
  const buffer = await response.arrayBuffer();
  const view = new DataView(buffer);
  const start = 8 + Number(view.getBigUint64(0, true));
  const header = JSON.parse(new TextDecoder().decode(new Uint8Array(buffer, 8, start - 8)));
  const tensors = {};
  const bits = new DataView(new ArrayBuffer(4));
  for (const [name, descriptor] of Object.entries(header)) {
    if (name === '__metadata__') continue;
    const {dtype, shape, data_offsets: [offset, end]} = descriptor;
    if (dtype !== 'BF16' && dtype !== 'F32') throw new Error('Unsupported Pawn weights');
    const size = dtype === 'BF16' ? 2 : 4;
    const data = new Float32Array((end - offset) / size);
    for (let i = 0; i < data.length; i++) {
      const address = start + offset + i * size;
      if (dtype === 'BF16') {
        bits.setUint32(0, view.getUint16(address, true) << 16, true);
        data[i] = bits.getFloat32(0, true);
      } else {
        data[i] = view.getFloat32(address, true);
      }
    }
    tensors[name] = {data, shape};
  }
  return tensors;
}

function encode(fen) {
  const [placement, side, rights, ep] = fen.split(' ');
  const flip = side === 'b' ? 56 : 0;
  const pieces = new Uint8Array(squares);
  let rank = 7;
  let file = 0;
  for (const ch of placement) {
    if (ch === '/') {
      rank--;
      file = 0;
    } else if (ch >= '1' && ch <= '8') {
      file += Number(ch);
    } else {
      const upper = ch.toUpperCase();
      const own = (ch === upper) !== Boolean(flip);
      pieces[(rank * 8 + file++) ^ flip] = 'PNBRQK'.indexOf(upper) + (own ? 1 : 7);
    }
  }
  let castle = 0;
  for (const [bit, right] of [...(flip ? 'kqKQ' : 'KQkq')].entries()) {
    if (rights.includes(right)) castle |= 1 << bit;
  }
  return {pieces, flip, castle, epFile: ep === '-' ? 0 : ep.charCodeAt(0) - 96};
}

function dot(a, aOffset, b, bOffset, length) {
  let sum = 0;
  for (let i = 0; i < length; i++) sum += a[aOffset + i] * b[bOffset + i];
  return sum;
}

function linear(tensors, name, input) {
  const {data: weight, shape: [outputWidth, inputWidth]} = tensors[name + '.weight'];
  const bias = tensors[name + '.bias']?.data;
  const rows = input.length / inputWidth;
  const result = new Float32Array(rows * outputWidth);
  for (let row = 0; row < rows; row++) {
    for (let channel = 0; channel < outputWidth; channel++) {
      result[row * outputWidth + channel] =
        dot(input, row * inputWidth, weight, channel * inputWidth, inputWidth) +
        (bias?.[channel] ?? 0);
    }
  }
  return result;
}

function rmsNorm(input, weight, offset = 0) {
  const length = weight.length;
  const scale = 1 / Math.sqrt(dot(input, offset, input, offset, length) / length + 1e-5);
  for (let i = 0; i < length; i++) input[offset + i] *= weight[i] * scale;
}

function geluNorm(input, tensors, name) {
  const weight = tensors[name + '.weight'].data;
  const bias = tensors[name + '.bias'].data;
  const length = weight.length;
  for (let row = 0; row < input.length; row += length) {
    let mean = 0;
    for (let i = row; i < row + length; i++) {
      const x = input[i];
      input[i] = 0.5 * x * (1 + Math.tanh(0.7978845608 * (x + 0.044715 * x ** 3)));
      mean += input[i] / length;
    }
    let variance = 0;
    for (let i = row; i < row + length; i++) variance += (input[i] - mean) ** 2 / length;
    const scale = 1 / Math.sqrt(variance + 1e-5);
    for (let i = 0; i < length; i++) {
      input[row + i] = (input[row + i] - mean) * scale * weight[i] + bias[i];
    }
  }
  return input;
}

function attention(tensors, prefix, input) {
  const gab = prefix + 'gab.';
  const pooled = new Float32Array(squares * 4);
  for (let i = 0; i < input.length; i++) pooled[Math.floor(i / 24)] += input[i] / 24;
  const compressed = geluNorm(linear(tensors, gab + 'compress', pooled), tensors, gab + 'norm1');
  const mix = geluNorm(linear(tensors, gab + 'mix', compressed), tensors, gab + 'norm2');
  const bias = linear(tensors, 'templates', mix);
  const qkv = linear(tensors, prefix + 'qkv', input);
  const queryNorm = tensors[prefix + 'qn.weight'].data;
  const keyNorm = tensors[prefix + 'kn.weight'].data;
  const output = new Float32Array(input.length);
  const logits = new Float32Array(squares);
  const scale = 1 / Math.sqrt(headWidth);
  for (let head = 0; head < heads; head++) {
    const channel = head * headWidth;
    for (let token = 0; token < squares; token++) {
      const offset = token * 3 * width + channel;
      rmsNorm(qkv, queryNorm, offset);
      rmsNorm(qkv, keyNorm, offset + width);
    }
    for (let from = 0; from < squares; from++) {
      let max = -Infinity;
      for (let to = 0; to < squares; to++) {
        logits[to] = dot(qkv, from * 3 * width + channel, qkv,
          to * 3 * width + width + channel, headWidth) * scale +
          bias[(head * squares + from) * squares + to];
        max = Math.max(max, logits[to]);
      }
      let total = 0;
      for (let to = 0; to < squares; to++) {
        logits[to] = Math.exp(logits[to] - max);
        total += logits[to];
      }
      for (let to = 0; to < squares; to++) {
        const probability = logits[to] / total;
        const value = to * 3 * width + 2 * width + channel;
        for (let i = 0; i < headWidth; i++) {
          output[from * width + channel + i] += probability * qkv[value + i];
        }
      }
    }
  }
  return linear(tensors, prefix + 'proj', output);
}

function normalized(input, weight) {
  const result = input.slice();
  for (let i = 0; i < result.length; i += width) rmsNorm(result, weight, i);
  return result;
}

function move(tensors, fen, legal) {
  const {pieces, flip, castle, epFile} = encode(fen);
  const board = new Float32Array(squares * width);
  const piece = tensors['piece.weight'].data;
  const square = tensors.square.data;
  const rights = tensors['castle.weight'].data;
  const ep = tensors['ep.weight'].data;
  for (let token = 0; token < squares; token++) {
    for (let i = 0; i < width; i++) {
      const offset = token * width + i;
      board[offset] = piece[pieces[token] * width + i] + square[offset] +
        rights[castle * width + i] + ep[epFile * width + i];
    }
  }
  for (let layer = 0; layer < 8; layer++) {
    const prefix = 'blocks.' + layer + '.';
    const attended = attention(tensors, prefix, normalized(board, tensors[prefix + 'n1.weight'].data));
    for (let i = 0; i < board.length; i++) board[i] += attended[i];
    const up = linear(tensors, prefix + 'up', normalized(board, tensors[prefix + 'n2.weight'].data));
    const hiddenWidth = width * 2;
    const hidden = new Float32Array(squares * hiddenWidth);
    for (let token = 0; token < squares; token++) {
      for (let i = 0; i < hiddenWidth; i++) {
        const offset = token * hiddenWidth * 2 + i;
        const gate = up[offset];
        hidden[token * hiddenWidth + i] = gate / (1 + Math.exp(-gate)) * up[offset + hiddenWidth];
      }
    }
    const down = linear(tensors, prefix + 'down', hidden);
    for (let i = 0; i < board.length; i++) board[i] += down[i];
  }
  const output = normalized(board, tensors['norm.weight'].data);
  const from = linear(tensors, 'pq', output);
  const to = linear(tensors, 'pk', output);
  let best;
  let bestScore = -Infinity;
  for (const uci of legal) {
    // Promotions share a policy slot. Prefer the queen when offered.
    if (uci.length === 5 && uci[4] !== 'q' && legal.includes(uci.slice(0, 4) + 'q')) continue;
    const a = (uci.charCodeAt(0) - 97 + 8 * (uci.charCodeAt(1) - 49)) ^ flip;
    const b = (uci.charCodeAt(2) - 97 + 8 * (uci.charCodeAt(3) - 49)) ^ flip;
    const score = dot(from, a * policyWidth, to, b * policyWidth, policyWidth);
    if (score > bestScore) {
      best = uci;
      bestScore = score;
    }
  }
  if (!best) throw new Error('Pawn returned no legal move');
  return best;
}

let weights;
self.onmessage = async ({data: {id, fen, legal}}) => {
  try {
    weights ??= loadWeights().catch(error => {
      weights = null;
      throw error;
    });
    const tensors = await weights;
    self.postMessage({id, result: fen ? move(tensors, fen, legal) : 'ready'});
  } catch (error) {
    self.postMessage({id, error: error.message});
  }
};
