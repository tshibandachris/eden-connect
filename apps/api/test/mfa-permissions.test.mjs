import 'reflect-metadata';
import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { randomBytes } from 'node:crypto';
import { generateKeyPair, exportJWK, SignJWT } from 'jose';
import { NestFactory } from '@nestjs/core';
import pg from 'pg';
const { Pool } = pg;
import { AppModule } from '../dist/app.module.js';

let app;
let server;
let adminPool;
let baseUrl;
let privateKey;
let issuer;
let jwksDocument;
let jwksUnavailable = false;
let salesAgentRoleId;
let analystRoleId;
let companyAdminRoleId;
let accountantRoleId;
const suffix = `${Date.now().toString(36)}-${randomBytes(4).toString('hex')}`;
const ownerEmail = `owner-${suffix}@example.invalid`;
const inviteeEmail = `member-${suffix}@example.invalid`;
const managerEmail = `manager-${suffix}@example.invalid`;
const outsiderEmail = `outsider-${suffix}@example.invalid`;
const tenantSlugs = [`api-it-${suffix}`, `api-outsider-${suffix}`];

async function tokenFor({
  sub, email, name = 'Integration User', emailVerified = true,
  audience = 'authenticated', expires = '5m', signingKey = privateKey,
  kid = 'eden-it-key', tokenIssuer = issuer, aal = 'aal2',
}) {
  return new SignJWT({ email, email_verified: emailVerified, name, aal })
    .setProtectedHeader({ alg: 'ES256', kid })
    .setIssuer(tokenIssuer)
    .setAudience(audience)
    .setSubject(sub)
    .setIssuedAt()
    .setExpirationTime(expires)
    .sign(signingKey);
}

async function call(method, path, token, body) {
  const response = await fetch(`${baseUrl}${path}`, {
    signal: AbortSignal.timeout(8_000),
    method,
    headers: {
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...(body === undefined ? {} : { 'content-type': 'application/json' }),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const raw = await response.text();
  let data = null;
  try { data = raw ? JSON.parse(raw) : null; } catch { data = raw; }
  return { status: response.status, data };
}

async function withTimeout(promise, label, ms = 10_000) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms); }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function setup() {
  console.log('integration: before started');
  if (!process.env.DATABASE_URL || !process.env.TEST_ADMIN_DATABASE_URL) {
    throw new Error('DATABASE_URL and TEST_ADMIN_DATABASE_URL are required');
  }

  const { publicKey, privateKey: signingKey } = await generateKeyPair('ES256');
  console.log('integration: signing keys ready');
  privateKey = signingKey;
  const jwk = await exportJWK(publicKey);
  jwksDocument = { keys: [{ ...jwk, kid: 'eden-it-key', alg: 'ES256', use: 'sig' }] };

  server = createServer((req, res) => {
    if (req.url === '/jwks') {
      if (jwksUnavailable) return;
      res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'public, max-age=60' });
      res.end(JSON.stringify(jwksDocument));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  console.log('integration: jwks server ready');
  const jwksAddress = server.address();
  if (!jwksAddress || typeof jwksAddress === 'string') throw new Error('JWKS server did not bind');
  issuer = `http://127.0.0.1:${jwksAddress.port}/issuer`;

  process.env.NODE_ENV = 'test';
  process.env.RESEND_API_KEY = 're_test_only';
  process.env.RESEND_FROM_EMAIL = 'Eden Connect <invites@example.invalid>';
  process.env.INVITATION_ACCEPT_URL = 'http://127.0.0.1/invitations/accept';
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    if (String(input) === 'https://api.resend.com/emails') {
      const payload = JSON.parse(String(init?.body ?? '{}'));
      const href = payload.html.match(/href="([^"]+)"/)?.[1];
      globalThis.__edenLastResendToken = href
        ? new URLSearchParams(new URL(href).hash.slice(1)).get('token')
        : null;
      assert.equal(new Headers(init?.headers).get('idempotency-key')?.startsWith('eden-connect/invitation/'), true);
      return new Response(JSON.stringify({ id: 'resend-test-message-id' }), {
        status: 200, headers: { 'content-type': 'application/json' },
      });
    }
    return originalFetch(input, init);
  };
  process.env.OIDC_ISSUER = issuer;
  process.env.OIDC_AUDIENCE = 'authenticated';
  process.env.OIDC_JWKS_URI = `http://127.0.0.1:${jwksAddress.port}/jwks`;

  adminPool = new Pool({ connectionString: process.env.TEST_ADMIN_DATABASE_URL });
  console.log('integration: database pools ready');
  const roles = await adminPool.query(
    `SELECT code, id FROM public.roles WHERE tenant_id IS NULL AND code = ANY($1::text[])`,
    [['sales_agent', 'analyst', 'company_admin', 'accountant']],
  );
  const roleMap = new Map(roles.rows.map((row) => [row.code, row.id]));
  salesAgentRoleId = roleMap.get('sales_agent');
  analystRoleId = roleMap.get('analyst');
  companyAdminRoleId = roleMap.get('company_admin');
  accountantRoleId = roleMap.get('accountant');
  assert.ok(salesAgentRoleId && analystRoleId && companyAdminRoleId && accountantRoleId, 'system roles must exist');

  console.log('integration: roles loaded');
  app = await NestFactory.create(AppModule, { logger: ['error', 'warn'] });
  console.log('integration: nest app created');
  app.setGlobalPrefix('v1');
  await app.listen(0, '127.0.0.1');
  console.log('integration: api listening');
  const address = app.getHttpServer().address();
  if (!address || typeof address === 'string') throw new Error('API server did not bind');
  baseUrl = `http://127.0.0.1:${address.port}`;
}

async function cleanup() {
  console.log('integration: cleanup started');
  if (app) {
    app.getHttpServer().closeAllConnections?.();
    try {
      await withTimeout(app.close(), 'app.close', 10_000);
      console.log('integration: app closed');
    } catch (error) {
      console.error('integration: app close warning', error instanceof Error ? error.message : String(error));
    }
  }
  if (adminPool) {
    try {
      // La base CI est éphémère ; les audit_logs sont immuables et ne sont pas supprimés.
      console.log('integration: keeping isolated CI fixture rows');
    } catch (error) {
      console.error('integration: database cleanup warning', error instanceof Error ? error.message : String(error));
    } finally {
      try {
        await withTimeout(adminPool.end(), 'adminPool.end', 10_000);
        console.log('integration: admin pool closed');
      } catch (error) {
        console.error('integration: admin pool close warning', error instanceof Error ? error.message : String(error));
      }
    }
  }
  if (server) {
    server.closeAllConnections?.();
    try {
      await withTimeout(new Promise((resolve) => server.close(resolve)), 'jwks server close', 10_000);
      console.log('integration: jwks server closed');
    } catch (error) {
      console.error('integration: jwks close warning', error instanceof Error ? error.message : String(error));
    }
  }
}

async function invite(tid, token, email, roleId) {
  const r = await call('POST', `/v1/tenants/${tid}/members/invitations`, token, { email, roleId });
  return { ...r, inviteToken: globalThis.__edenLastResendToken };
}
async function join(tid, adminToken, email, roleId, sub, extra = {}) {
  const inv = await invite(tid, adminToken, email, roleId);
  assert.equal(inv.status, 201, JSON.stringify(inv.data));
  const tok = await tokenFor({ sub, email, name: sub, ...extra });
  const acc = await call('POST', '/v1/invitations/accept', tok, { token: inv.inviteToken });
  assert.equal(acc.status, 201, JSON.stringify(acc.data));
  return { token: tok, membershipId: acc.data.membershipId };
}
test('MFA (AAL2) exigée selon les permissions détenues, pas selon le code du rôle', { timeout: 120_000 }, async () => {
  try {
    await withTimeout(setup(), 'setup', 20_000);
    const owner = await tokenFor({ sub: `own-${suffix}`, email: `own-${suffix}@example.invalid` });
    const created = await call('POST', '/v1/tenants', owner, { name: 'MFA Tenant', slug: `mfa-${suffix}` });
    assert.equal(created.status, 201);
    const tid = created.data.tenantId;
    const hrRole = (await adminPool.query(`INSERT INTO public.roles (tenant_id, code, name) VALUES ($1,'hr','RH') RETURNING id`, [tid])).rows[0].id;
    await adminPool.query(`INSERT INTO public.role_permissions (role_id, permission_code) VALUES ($1,'members.manage'),($1,'conversations.read')`, [hrRole]);
    const readerRole = (await adminPool.query(`INSERT INTO public.roles (tenant_id, code, name) VALUES ($1,'reader','Lecteur') RETURNING id`, [tid])).rows[0].id;
    await adminPool.query(`INSERT INTO public.role_permissions (role_id, permission_code) VALUES ($1,'conversations.read')`, [readerRole]);

    await join(tid, owner, `hr-${suffix}@example.invalid`, hrRole, `hr-${suffix}`);
    await join(tid, owner, `rd-${suffix}@example.invalid`, readerRole, `rd-${suffix}`);
    await join(tid, owner, `ac-${suffix}@example.invalid`, accountantRoleId, `ac-${suffix}`);

    const get = async (sub, email, aal, path) => call('GET', `/v1/tenants/${tid}/${path}`, await tokenFor({ sub, email, aal }));
    // Rôle personnalisé avec members.manage : AAL2 exigée
    assert.equal((await get(`hr-${suffix}`, `hr-${suffix}@example.invalid`, 'aal1', 'members')).status, 403, 'RH en aal1');
    assert.equal((await get(`hr-${suffix}`, `hr-${suffix}@example.invalid`, 'aal2', 'members')).status, 200, 'RH en aal2');
    // Rôle système comptable (billing.manage) : AAL2 exigée
    assert.equal((await get(`ac-${suffix}`, `ac-${suffix}@example.invalid`, 'aal1', 'permissions')).status, 403, 'comptable en aal1');
    assert.equal((await get(`ac-${suffix}`, `ac-${suffix}@example.invalid`, 'aal2', 'permissions')).status, 200, 'comptable en aal2');
    // Rôle sans permission sensible : aal1 suffisant
    assert.equal((await get(`rd-${suffix}`, `rd-${suffix}@example.invalid`, 'aal1', 'permissions')).status, 200, 'lecteur en aal1');
    // Administrateur : toujours AAL2
    assert.equal((await get(`own-${suffix}`, `own-${suffix}@example.invalid`, 'aal1', 'members')).status, 403, 'company_admin en aal1');
    assert.equal((await get(`own-${suffix}`, `own-${suffix}@example.invalid`, 'aal2', 'members')).status, 200, 'company_admin en aal2');
  } finally {
    await cleanup();
  }
});
