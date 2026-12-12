// Node host for the stt-core round-trip benchmark (via wasm-bindgen).
// usage: node roundtrip.cjs <path to pkg-node/stt_wasm.js> [minutes]
const { WasmCore, syntheticAudio } = require(require('path').resolve(process.argv[2]));
const minutes = +(process.argv[3] || 60);
console.log(JSON.stringify(require('./roundtrip-lib.cjs').run(WasmCore, syntheticAudio, minutes, 'wasm-node')));
