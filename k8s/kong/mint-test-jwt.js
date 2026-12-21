#!/usr/bin/env node
// Mints an HS256 JWT signed with the same demo secret as
// jwt-plugin.yaml's Secret, so you have something to pass as
// `Authorization: Bearer <token>` when testing the gateway locally.
// No real identity provider exists here — see jwt-plugin.yaml's
// comment for why that's a deliberate, disclosed stand-in, not an
// oversight.
//
// Usage: node k8s/kong/mint-test-jwt.js
'use strict';
const crypto = require('crypto');

// Must match jwt-plugin.yaml's Secret exactly.
const ISSUER_KEY = 'demo-consumer-key';
const SECRET = 'local-demo-shared-secret-change-me';

function base64url(input) {
  return Buffer.from(input).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

const header = { alg: 'HS256', typ: 'JWT' };
const payload = {
  iss: ISSUER_KEY, // Kong's jwt plugin looks up the consumer/secret by this claim
  sub: 'demo-user',
  iat: Math.floor(Date.now() / 1000),
  exp: Math.floor(Date.now() / 1000) + 60 * 60, // 1 hour
};

const encodedHeader = base64url(JSON.stringify(header));
const encodedPayload = base64url(JSON.stringify(payload));
const signature = crypto
  .createHmac('sha256', SECRET)
  .update(`${encodedHeader}.${encodedPayload}`)
  .digest('base64')
  .replace(/\+/g, '-')
  .replace(/\//g, '_')
  .replace(/=+$/, '');

console.log(`${encodedHeader}.${encodedPayload}.${signature}`);
