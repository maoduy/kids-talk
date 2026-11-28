// Runs worker/public/crypto.js under Node (WebCrypto) for test/e2e_test.dart.
import { readFileSync } from 'node:fs';
const src = readFileSync(new URL('../../worker/public/crypto.js', import.meta.url), 'utf8');
let saved = null;
globalThis.indexedDB = { open() { // tiny stand-in: KT keeps its key in IndexedDB
  const store = { get: () => { const q = { result: saved }; return q; }, put: (v) => { saved = v; return {}; } };
  const r = { result: { transaction: () => { const t = { objectStore: () => store }; setTimeout(() => t.oncomplete && t.oncomplete()); return t; } } };
  setTimeout(() => r.onsuccess && r.onsuccess());
  return r;
} };
const KT = new Function(src + '\nreturn KT;')();
const [cmd, ...a] = process.argv.slice(2);
if (cmd === 'pair') { // same expression as worker/public/app.js (btnDevAdd)
  const [origin, tok, k, name] = a;
  console.log('kidstalk:' + btoa(unescape(encodeURIComponent(JSON.stringify({ u: origin, t: tok, k: k || undefined, n: name }))))
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''));
} else if (cmd === 'pairp') { // same as btnAppTok in app.js
  const [origin, token, k, who] = a;
  console.log('kidstalk:' + btoa(unescape(encodeURIComponent(JSON.stringify({ u: origin, t: token, k, r: 'p', w: who, n: who === 'me' ? 'Mẹ' : 'Bố' }))))
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''));
} else {
  const [key, arg] = a;
  if (cmd === 'fp') { await KT.set(key); console.log(await KT.fp()); process.exit(0); }
  await KT.set(key);
  if (cmd === 'enc') console.log(await KT.encText(arg));
  if (cmd === 'dec') console.log(await KT.decText(arg));
  if (cmd === 'encblob') console.log(Buffer.from(await KT.encBlob(Buffer.from(arg, 'base64'))).toString('base64'));
  if (cmd === 'decblob') console.log(Buffer.from(await KT.decBlob(Buffer.from(arg, 'base64'))).toString('base64'));
}
