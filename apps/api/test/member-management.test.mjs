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

test('API HTTP: invitations, rôles, révocation, réactivation et isolation tenant', { timeout: 120_000 }, async () => {
  try {
    await withTimeout(setup(), 'setup', 20_000);
    const ownerToken = await tokenFor({ sub: `owner-${suffix}`, email: ownerEmail, name: 'Owner' });
  const inviteeToken = await tokenFor({ sub: `member-${suffix}`, email: inviteeEmail, name: 'Member' });
  const outsiderToken = await tokenFor({ sub: `outsider-${suffix}`, email: outsiderEmail, name: 'Outsider' });

  console.log('integration: tokens signed');
  const created = await call('POST', '/v1/tenants', ownerToken, {
    name: 'API Integration Tenant',
    slug: tenantSlugs[0],
    defaultCurrency: 'USD',
  });
  console.log('integration: create tenant response', created.status);
  assert.equal(created.status, 201, JSON.stringify(created.data));
  const tenantId = created.data.tenantId;
  const ownerMembershipId = created.data.membershipId;
  assert.ok(tenantId && ownerMembershipId);

  const invite = await call('POST', `/v1/tenants/${tenantId}/members/invitations`, ownerToken, {
    email: inviteeEmail,
    roleId: salesAgentRoleId,
  });
  console.log('integration: invite response', invite.status);
  assert.equal(invite.status, 201, JSON.stringify(invite.data));
  assert.equal(invite.data.deliveryStatus, 'sent');
  assert.equal(Object.hasOwn(invite.data, 'invitationToken'), false);
  const deliveredToken = globalThis.__edenLastResendToken;
  assert.equal(typeof deliveredToken, 'string');
  assert.equal(deliveredToken.length, 43);
  const delivery = await adminPool.query(
    'SELECT delivery_status, provider_message_id, email_sent_at FROM public.tenant_invitations WHERE id = $1',
    [invite.data.invitationId],
  );
  assert.equal(delivery.rows[0].delivery_status, 'sent');
  assert.equal(typeof delivery.rows[0].provider_message_id, 'string');
  assert.ok(delivery.rows[0].email_sent_at);

  // Le jeton n'est jamais retourné par l'API : le test utilise le lien intercepté
  // par le faux endpoint Resend, puis vérifie l'acceptation atomique.
  const acceptanceAttempts = await Promise.all([
    call('POST', '/v1/invitations/accept', inviteeToken, { token: deliveredToken }),
    call('POST', '/v1/invitations/accept', inviteeToken, { token: deliveredToken }),
  ]);
  const acceptedResponses = acceptanceAttempts.filter((response) => response.status === 201);
  const rejectedResponses = acceptanceAttempts.filter((response) => response.status === 403);
  assert.equal(acceptedResponses.length, 1, JSON.stringify(acceptanceAttempts));
  assert.equal(rejectedResponses.length, 1, JSON.stringify(acceptanceAttempts));
  const accepted = acceptedResponses[0];
  const memberId = accepted.data.membershipId;
  assert.ok(memberId);

  const memberList = await call('GET', `/v1/tenants/${tenantId}/members`, ownerToken);
  console.log('integration: member list response', memberList.status);
  assert.equal(memberList.status, 200, JSON.stringify(memberList.data));
  assert.equal(memberList.data.members.length, 2);

  const forbiddenList = await call('GET', `/v1/tenants/${tenantId}/members`, inviteeToken);
  assert.equal(forbiddenList.status, 403);

  const deniedInvite = await call('POST', `/v1/tenants/${tenantId}/members/invitations`, inviteeToken, {
    email: `blocked-${suffix}@example.invalid`,
    roleId: salesAgentRoleId,
  });
  assert.equal(deniedInvite.status, 403);

  // Un gestionnaire membres sans tenant.manage ne peut ni inviter ni attribuer
  // un rôle élevé. Le rôle de test ne reçoit volontairement que members.manage.
  const managerToken = await tokenFor({
    sub: `manager-${suffix}`,
    email: managerEmail,
    name: 'Membership Manager',
  });
  const managerInvite = await call('POST', `/v1/tenants/${tenantId}/members/invitations`, ownerToken, {
    email: managerEmail,
    roleId: salesAgentRoleId,
  });
  assert.equal(managerInvite.status, 201, JSON.stringify(managerInvite.data));
  const managerAccepted = await call('POST', '/v1/invitations/accept', managerToken, {
    token: globalThis.__edenLastResendToken,
  });
  assert.equal(managerAccepted.status, 201, JSON.stringify(managerAccepted.data));

  const managerRole = await adminPool.query(
    `INSERT INTO public.roles (tenant_id, code, name, is_system)
     VALUES ($1, $2, 'Membership Manager', false) RETURNING id`,
    [tenantId, `api_member_manager_${suffix}`],
  );
  const managerRoleId = managerRole.rows[0].id;
  await adminPool.query(
    `INSERT INTO public.role_permissions (role_id, permission_code)
     VALUES ($1, 'members.manage')`,
    [managerRoleId],
  );
  await adminPool.query(
    'UPDATE public.memberships SET role_id = $1 WHERE tenant_id = $2 AND id = $3',
    [managerRoleId, tenantId, managerAccepted.data.membershipId],
  );

  const managerCanList = await call('GET', `/v1/tenants/${tenantId}/members`, managerToken);
  assert.equal(managerCanList.status, 200, JSON.stringify(managerCanList.data));

  const channelsRole = await adminPool.query(
    `INSERT INTO public.roles (tenant_id, code, name, is_system)
     VALUES ($1, $2, 'Channel Administrator', false) RETURNING id`,
    [tenantId, `api_channels_admin_${suffix}`],
  );
  const channelsRoleId = channelsRole.rows[0].id;
  await adminPool.query(
    `INSERT INTO public.role_permissions (role_id, permission_code)
     VALUES ($1, 'channels.manage')`,
    [channelsRoleId],
  );

  const ownerWithoutMfa = await tokenFor({
    sub: `owner-${suffix}`, email: ownerEmail, name: 'Owner', aal: 'aal1',
  });
  const ownerMfaRequired = await call('GET', `/v1/tenants/${tenantId}/members`, ownerWithoutMfa);
  assert.equal(ownerMfaRequired.status, 403, JSON.stringify(ownerMfaRequired.data));
  const managerCannotInviteAdmin = await call(
    'POST', `/v1/tenants/${tenantId}/members/invitations`, managerToken,
    { email: `elevated-invite-${suffix}@example.invalid`, roleId: companyAdminRoleId },
  );
  assert.equal(managerCannotInviteAdmin.status, 403);
  const managerCannotPromote = await call(
    'PATCH', `/v1/tenants/${tenantId}/members/${memberId}/role`, managerToken,
    { roleId: companyAdminRoleId },
  );
  assert.equal(managerCannotPromote.status, 403);

  // Un rôle sans tenant.manage/members.manage peut néanmoins conférer
  // des permissions sensibles : chaque permission doit être détenue par l'acteur.
  const managerCannotInviteAccountant = await call(
    'POST', `/v1/tenants/${tenantId}/members/invitations`, managerToken,
    { email: `accountant-invite-${suffix}@example.invalid`, roleId: accountantRoleId },
  );
  assert.equal(managerCannotInviteAccountant.status, 403);
  const managerCannotInviteChannelAdmin = await call(
    'POST', `/v1/tenants/${tenantId}/members/invitations`, managerToken,
    { email: `channel-invite-${suffix}@example.invalid`, roleId: channelsRoleId },
  );
  assert.equal(managerCannotInviteChannelAdmin.status, 403);
  const managerCannotPromoteAccountant = await call(
    'PATCH', `/v1/tenants/${tenantId}/members/${memberId}/role`, managerToken,
    { roleId: accountantRoleId },
  );
  assert.equal(managerCannotPromoteAccountant.status, 403);

  const lastAdminDowngrade = await call(
    'PATCH',
    `/v1/tenants/${tenantId}/members/${ownerMembershipId}/role`,
    ownerToken,
    { roleId: salesAgentRoleId },
  );
  assert.equal(lastAdminDowngrade.status, 409);

  const selfRevoke = await call('DELETE', `/v1/tenants/${tenantId}/members/${ownerMembershipId}`, ownerToken);
  assert.equal(selfRevoke.status, 409);

  // La réactivation doit aussi vérifier toutes les permissions du rôle conservé.
  const assignAccountant = await call(
    'PATCH', `/v1/tenants/${tenantId}/members/${memberId}/role`, ownerToken,
    { roleId: accountantRoleId },
  );
  assert.equal(assignAccountant.status, 200, JSON.stringify(assignAccountant.data));
  const disableAccountant = await call(
    'DELETE', `/v1/tenants/${tenantId}/members/${memberId}`, ownerToken,
  );
  assert.equal(disableAccountant.status, 200, JSON.stringify(disableAccountant.data));
  const managerCannotReactivateAccountant = await call(
    'POST', `/v1/tenants/${tenantId}/members/${memberId}/reactivate`, managerToken,
  );
  assert.equal(managerCannotReactivateAccountant.status, 403);
  const ownerReactivatesAccountant = await call(
    'POST', `/v1/tenants/${tenantId}/members/${memberId}/reactivate`, ownerToken,
  );
  assert.equal(ownerReactivatesAccountant.status, 201, JSON.stringify(ownerReactivatesAccountant.data));

  const changed = await call(
    'PATCH',
    `/v1/tenants/${tenantId}/members/${memberId}/role`,
    ownerToken,
    { roleId: analystRoleId },
  );
  assert.equal(changed.status, 200, JSON.stringify(changed.data));

  const revoked = await call('DELETE', `/v1/tenants/${tenantId}/members/${memberId}`, ownerToken);
  assert.equal(revoked.status, 200, JSON.stringify(revoked.data));

  // Deux révocations simultanées du même membership : une seule transition active -> disabled.
  const revokeAttempts = await Promise.all([
    call('DELETE', `/v1/tenants/${tenantId}/members/${memberId}`, ownerToken),
    call('DELETE', `/v1/tenants/${tenantId}/members/${memberId}`, ownerToken),
  ]);
  assert.equal(revokeAttempts.filter((response) => response.status === 200).length, 0);
  assert.equal(revokeAttempts.filter((response) => response.status === 400).length, 2);

  // Deux réactivations simultanées : une seule transition disabled -> active.
  const reactivationAttempts = await Promise.all([
    call('POST', `/v1/tenants/${tenantId}/members/${memberId}/reactivate`, ownerToken),
    call('POST', `/v1/tenants/${tenantId}/members/${memberId}/reactivate`, ownerToken),
  ]);
  assert.equal(reactivationAttempts.filter((response) => response.status === 201).length, 1);
  assert.equal(reactivationAttempts.filter((response) => response.status === 400).length, 1);

  const outsiderTenant = await call('POST', '/v1/tenants', outsiderToken, {
    name: 'Outsider Tenant',
    slug: tenantSlugs[1],
    defaultCurrency: 'CDF',
  });
  assert.equal(outsiderTenant.status, 201, JSON.stringify(outsiderTenant.data));

  const idor = await call('GET', `/v1/tenants/${outsiderTenant.data.tenantId}/members`, ownerToken);
  assert.equal(idor.status, 403);

  const unverifiedToken = await tokenFor({
    sub: `unverified-${suffix}`,
    email: `unverified-${suffix}@example.invalid`,
    emailVerified: false,
  });
  const unverified = await call('GET', '/v1/tenants', unverifiedToken);
  assert.equal(unverified.status, 401);

  const wrongAudience = await tokenFor({
    sub: `wrong-audience-${suffix}`,
    email: `wrong-audience-${suffix}@example.invalid`,
    audience: 'wrong-audience',
  });
  const rejectedAudience = await call('GET', '/v1/tenants', wrongAudience);
  assert.equal(rejectedAudience.status, 401);

  const expiredToken = await tokenFor({
    sub: `expired-${suffix}`,
    email: `expired-${suffix}@example.invalid`,
    expires: '-1m',
  });
  const rejectedExpired = await call('GET', '/v1/tenants', expiredToken);
  assert.equal(rejectedExpired.status, 401);

  const wrongIssuerToken = await tokenFor({
    sub: `wrong-issuer-${suffix}`,
    email: `wrong-issuer-${suffix}@example.invalid`,
    tokenIssuer: 'https://issuer.invalid/',
  });
  const rejectedIssuer = await call('GET', '/v1/tenants', wrongIssuerToken);
  assert.equal(rejectedIssuer.status, 401);

  const { privateKey: unknownSigningKey } = await generateKeyPair('ES256');
  const unknownKidToken = await tokenFor({
    sub: `unknown-kid-${suffix}`,
    email: `unknown-kid-${suffix}@example.invalid`,
    signingKey: unknownSigningKey,
    kid: 'unknown-signing-key',
  });
  const rejectedUnknownKid = await call('GET', '/v1/tenants', unknownKidToken);
  assert.equal(rejectedUnknownKid.status, 401);

  // Rotation à chaud : le fournisseur publie une nouvelle clé avec un nouveau kid.
  const { publicKey: rotatedPublicKey, privateKey: rotatedPrivateKey } = await generateKeyPair('ES256');
  const rotatedJwk = await exportJWK(rotatedPublicKey);
  jwksDocument = {
    keys: [{ ...rotatedJwk, kid: 'eden-rotated-key', alg: 'ES256', use: 'sig' }],
  };
  const rotatedToken = await tokenFor({
    sub: `rotated-key-${suffix}`,
    email: `rotated-key-${suffix}@example.invalid`,
    signingKey: rotatedPrivateKey,
    kid: 'eden-rotated-key',
  });
  const acceptedRotatedKey = await call('GET', '/v1/tenants', rotatedToken);
  assert.equal(acceptedRotatedKey.status, 200, JSON.stringify(acceptedRotatedKey.data));

  // Une panne de rafraîchissement JWKS ne doit pas être présentée comme un JWT invalide.
  const { privateKey: unavailableKey } = await generateKeyPair('ES256');
  jwksUnavailable = true;
  const unavailableKidToken = await tokenFor({
    sub: `jwks-down-${suffix}`,
    email: `jwks-down-${suffix}@example.invalid`,
    signingKey: unavailableKey,
    kid: 'eden-unavailable-key',
  });
  const unavailableJwks = await call('GET', '/v1/tenants', unavailableKidToken);
  assert.equal(unavailableJwks.status, 503, JSON.stringify(unavailableJwks.data));
  } finally {
    await cleanup();
  }
});
