import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { test } from 'node:test';

// Démarre le VRAI point d'entrée (dist/main.js) : les autres tests créent l'application sans main.ts
// et ne peuvent donc pas détecter un défaut de démarrage ni l'absence des en-têtes posés dans main.ts.
function freePort() {
  return new Promise((resolve, reject) => {
    const server = createServer();
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
    server.on('error', reject);
  });
}

test('Le serveur démarre avec main.js, refuse les appels sans jeton et pose les en-têtes de sécurité', { timeout: 40_000 }, async () => {
  const port = await freePort();
  const child = spawn(process.execPath, [new URL('../dist/main.js', import.meta.url).pathname], {
    env: { ...process.env, PORT: String(port), NODE_ENV: process.env.NODE_ENV ?? 'test' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let output = '';
  child.stdout.on('data', (d) => { output += d; });
  child.stderr.on('data', (d) => { output += d; });
  let exited = null;
  child.on('exit', (code) => { exited = code; });
  try {
    let response = null;
    for (let i = 0; i < 100 && response === null; i += 1) {
      if (exited !== null) break;
      try {
        response = await fetch(`http://127.0.0.1:${port}/v1/tenants`);
      } catch {
        await new Promise((resolve) => setTimeout(resolve, 200));
      }
    }
    assert.notEqual(response, null, `le serveur n'a pas démarré (code ${exited}) :\n${output.slice(-1500)}`);
    // Sans JWKS configuré le serveur refuse tout en 503 (fail-closed) ; avec JWKS, un appel sans jeton donne 401.
    assert.ok([401, 503].includes(response.status), `sans jeton : 401 ou 503, reçu ${response.status}`);
    assert.equal(response.headers.get('x-powered-by'), null, 'X-Powered-By masqué');
    assert.equal(response.headers.get('x-content-type-options'), 'nosniff');
    assert.equal(response.headers.get('ratelimit-limit'), '600', 'limite générale appliquée au vrai serveur');
  } finally {
    child.kill('SIGTERM');
  }
});
