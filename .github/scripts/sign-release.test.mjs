import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const script = path.join(path.dirname(fileURLToPath(import.meta.url)), 'sign-release.mjs');

function withFakeDMG(body) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'bartune-sign-'));
  try {
    const dmg = path.join(dir, 'BarTune-0.14.0.dmg');
    fs.writeFileSync(dmg, crypto.randomBytes(4096));
    body(dmg);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

function runSigner(dmg, signingKey) {
  return spawnSync(process.execPath, [script, dmg], {
    env: { ...process.env, UPDATE_SIGNING_KEY: signingKey },
    encoding: 'utf8',
  });
}

test('writes <dmg>.sig: one base64 line of Ed25519 over the DMG SHA-256 digest', () => {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  withFakeDMG((dmg) => {
    const result = runSigner(dmg, privateKey.export({ type: 'pkcs8', format: 'pem' }));
    assert.equal(result.status, 0, result.stderr);

    const sigText = fs.readFileSync(`${dmg}.sig`, 'utf8');
    assert.match(sigText, /^[A-Za-z0-9+/]+=*\n$/);
    const signature = Buffer.from(sigText.trim(), 'base64');
    assert.equal(signature.length, 64);

    const digest = crypto.createHash('sha256').update(fs.readFileSync(dmg)).digest();
    assert.equal(crypto.verify(null, digest, publicKey, signature), true);
    // The app checks the 32-byte digest, not the DMG bytes or the hex string.
    assert.equal(crypto.verify(null, fs.readFileSync(dmg), publicKey, signature), false);
    assert.equal(crypto.verify(null, Buffer.from(digest.toString('hex')), publicKey, signature), false);
  });
});

test('fails with a clear message and writes nothing when UPDATE_SIGNING_KEY is empty', () => {
  withFakeDMG((dmg) => {
    const result = runSigner(dmg, '');
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /UPDATE_SIGNING_KEY is empty/);
    assert.equal(fs.existsSync(`${dmg}.sig`), false);
  });
});

test('refuses a private key that is not Ed25519', () => {
  const { privateKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
  withFakeDMG((dmg) => {
    const result = runSigner(dmg, privateKey.export({ type: 'pkcs8', format: 'pem' }));
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /must be an Ed25519 private key/);
    assert.equal(fs.existsSync(`${dmg}.sig`), false);
  });
});
