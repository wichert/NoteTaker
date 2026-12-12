// Static server for the spike folder (with cross-origin isolation for threaded WASM)
// that also collects benchmark results: POST /result appends a JSON line, POST /done writes the summary.
//   node web/server.cjs <port> <results.jsonl>
// ?out=<name> on a POST writes results/<name>.jsonl / <name>.summary.json instead (truncated on first use).
const http = require('http');
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..');
const port = Number(process.argv[2] || 8766);
const out = path.resolve(process.argv[3] || path.join(root, 'results', 'webgpu.jsonl'));
const types = {
  '.html': 'text/html', '.mjs': 'text/javascript', '.js': 'text/javascript', '.wasm': 'application/wasm',
  '.json': 'application/json', '.tsv': 'text/plain; charset=utf-8', '.txt': 'text/plain; charset=utf-8',
};
fs.writeFileSync(out, '');
const started = new Set();
function target(req) {
  const name = new URL(req.url, 'http://x').searchParams.get('out');
  if (!name || !/^[a-z0-9-]+$/.test(name)) return out;
  const f = path.join(root, 'results', name + '.jsonl');
  if (!started.has(f)) { fs.writeFileSync(f, ''); started.add(f); }
  return f;
}

http.createServer((req, res) => {
  const headers = { 'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp' };
  if (req.method === 'POST') {
    let body = '';
    req.on('data', (c) => (body += c));
    req.on('end', () => {
      const route = new URL(req.url, 'http://x').pathname, f = target(req);
      if (route === '/result') fs.appendFileSync(f, body.trim() + '\n');
      else if (route === '/done') { fs.writeFileSync(f.replace(/\.jsonl$/, '.summary.json'), body); console.log('DONE ' + body.slice(0, 500)); }
      else console.log('LOG ' + body);
      res.writeHead(204, headers).end();
    });
    return;
  }
  const file = path.join(root, decodeURIComponent(new URL(req.url, 'http://x').pathname));
  if (!file.startsWith(root) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
    res.writeHead(404, headers).end();
    return;
  }
  res.writeHead(200, { ...headers, 'Content-Type': types[path.extname(file)] || 'application/octet-stream',
    'Content-Length': fs.statSync(file).size });
  fs.createReadStream(file).pipe(res);
}).listen(port, '127.0.0.1', () => console.log(`serving ${root} on http://127.0.0.1:${port}, results -> ${out}`));
