#!/usr/bin/env node
/**
 * Writes `<dmg>.sig` next to a release DMG: a one-line base64 Ed25519 signature over the DMG's
 * 32-byte SHA-256 digest, made with the PEM private key in `UPDATE_SIGNING_KEY`. The in-app
 * updater refuses any DMG whose `.sig` doesn't verify against the public key built into the app.
 *
 * Usage: UPDATE_SIGNING_KEY="$(cat key.pem)" node .github/scripts/sign-release.mjs dist/BarTune-X.Y.Z.dmg
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';

export function signRelease(dmgPath, privateKeyPem) {
  const key = crypto.createPrivateKey(privateKeyPem);
  if (key.asymmetricKeyType !== 'ed25519') {
    throw new Error(`UPDATE_SIGNING_KEY must be an Ed25519 private key, got ${key.asymmetricKeyType}.`);
  }
  const digest = crypto.createHash('sha256').update(fs.readFileSync(dmgPath)).digest();
  const sigPath = `${dmgPath}.sig`;
  fs.writeFileSync(sigPath, `${crypto.sign(null, digest, key).toString('base64')}\n`);
  return sigPath;
}

function main() {
  const dmgPath = process.argv[2];
  const privateKeyPem = process.env.UPDATE_SIGNING_KEY ?? '';
  if (!dmgPath) {
    console.error('Usage: node .github/scripts/sign-release.mjs <path to .dmg>');
    process.exit(1);
  }
  if (!privateKeyPem.trim()) {
    console.error(
      '::error::UPDATE_SIGNING_KEY is empty. Add the release signing key as a repository secret; ' +
        'without a .sig the in-app updater refuses the release.',
    );
    process.exit(1);
  }
  console.log(`Signed ${dmgPath} -> ${signRelease(dmgPath, privateKeyPem)}`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    main();
  } catch (err) {
    console.error(`::error::${err.message}`);
    process.exit(1);
  }
}
