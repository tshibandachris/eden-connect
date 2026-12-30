import {
  BadRequestException, ConflictException, ForbiddenException, CanActivate, Controller, ExecutionContext, Get, HttpException, Injectable, Module, Post, Patch, Delete, Req, Body, Param,
  ServiceUnavailableException, SetMetadata, UnauthorizedException, UseGuards,
} from '@nestjs/common';
import { APP_GUARD, Reflector } from '@nestjs/core';
import { createRemoteJWKSet, errors, jwtVerify } from 'jose';
import type { JWTPayload } from 'jose';
import { Pool, PoolClient } from 'pg';
import type { Request, Response as ExpressResponse } from 'express';
import { createHash, randomBytes } from 'node:crypto';

interface AuthenticatedUser { sub: string; email: string; email_verified: true; aal: 'aal1' | 'aal2'; name?: string; }
type AuthRequest = Request & { user?: AuthenticatedUser };

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

/** Lit un entier positif dans l'environnement, sinon retourne la valeur par défaut. */
function positiveIntEnv(name: string, fallback: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw === '') return fallback;
  const value = Number(raw);
  return Number.isInteger(value) && value > 0 ? value : fallback;
}

/** Permissions dont la détention impose l'AAL2 (MFA), quel que soit le code du rôle. */
const MFA_REQUIRED_PERMISSIONS = ['tenant.manage', 'members.manage', 'channels.manage', 'billing.manage'];

const RATE_LIMIT_CLASS = 'eden:rate-limit-class';
/** Marque une route « sensible » (création de tenant, invitations) : quota par IP plus strict. */
const SensitiveRoute = () => SetMetadata(RATE_LIMIT_CLASS, 'sensitive');

/**
 * Limitation de débit par adresse IP, en mémoire (fenêtre fixe d'une minute), appliquée AVANT
 * l'authentification pour protéger aussi la vérification JWT. Limite assumée : le compteur est
 * propre à chaque instance et repart à zéro au redémarrage ; un stockage partagé (Redis) viendra
 * avec le Lot 2. Derrière un proxy, définir TRUST_PROXY (nombre de sauts) pour lire la vraie IP.
 */
@Injectable()
class RateLimitGuard implements CanActivate {
  private readonly buckets = new Map<string, { count: number; resetAt: number }>();
  private readonly generalLimit = positiveIntEnv('RATE_LIMIT_GENERAL_PER_MINUTE', 600);
  private readonly sensitiveLimit = positiveIntEnv('RATE_LIMIT_SENSITIVE_PER_MINUTE', 60);
  private readonly maxKeys = positiveIntEnv('RATE_LIMIT_MAX_KEYS', 50_000);
  private readonly windowMs = 60_000;

  constructor(private readonly reflector: Reflector) {}

  canActivate(context: ExecutionContext): boolean {
    const http = context.switchToHttp();
    const req = http.getRequest<Request>();
    const res = http.getResponse<ExpressResponse>();
    const klass = this.reflector.getAllAndOverride<string | undefined>(RATE_LIMIT_CLASS, [context.getHandler(), context.getClass()]) ?? 'general';
    const limit = klass === 'sensitive' ? this.sensitiveLimit : this.generalLimit;
    const now = Date.now();
    const key = `${klass}:${req.ip ?? 'unknown'}`;
    let bucket = this.buckets.get(key);
    if (!bucket || bucket.resetAt <= now) {
      this.makeRoom(now);
      bucket = { count: 0, resetAt: now + this.windowMs };
      this.buckets.set(key, bucket);
    }
    bucket.count += 1;
    const resetSeconds = Math.max(1, Math.ceil((bucket.resetAt - now) / 1000));
    res.setHeader('RateLimit-Limit', String(limit));
    res.setHeader('RateLimit-Remaining', String(Math.max(0, limit - bucket.count)));
    res.setHeader('RateLimit-Reset', String(resetSeconds));
    if (bucket.count > limit) {
      res.setHeader('Retry-After', String(resetSeconds));
      throw new HttpException({ statusCode: 429, message: 'Too many requests' }, 429);
    }
    return true;
  }

  /** Borne la mémoire : purge les fenêtres expirées, puis les plus anciennes si nécessaire. */
  private makeRoom(now: number): void {
    if (this.buckets.size < this.maxKeys) return;
    for (const [key, bucket] of this.buckets) if (bucket.resetAt <= now) this.buckets.delete(key);
    if (this.buckets.size < this.maxKeys) return;
    let toDrop = Math.ceil(this.maxKeys / 10);
    for (const key of this.buckets.keys()) {
      if (toDrop-- <= 0) break;
      this.buckets.delete(key);
    }
  }
}


@Injectable()
class JwtGuard implements CanActivate {
  private readonly issuer = process.env.OIDC_ISSUER;
  private readonly audience = process.env.OIDC_AUDIENCE;
  private readonly jwks = this.createJwks();

  private createJwks() {
    const uri = process.env.OIDC_JWKS_URI;
    if (!this.issuer || !this.audience || !uri) return null;
    try {
      const url = new URL(uri);
      if (url.protocol !== 'https:' && process.env.NODE_ENV === 'production') return null;
      return createRemoteJWKSet(url, {
        timeoutDuration: 5_000,
        cooldownDuration: process.env.NODE_ENV === 'test' ? 0 : 30_000,
        cacheMaxAge: 600_000,
      });
    } catch { return null; }
  }

  async canActivate(context: ExecutionContext): Promise<boolean> {
    if (!this.jwks || !this.issuer || !this.audience) {
      throw new ServiceUnavailableException('OIDC is not configured');
    }
    const req = context.switchToHttp().getRequest<AuthRequest>();
    const header = req.headers.authorization;
    if (!header?.startsWith('Bearer ')) throw new UnauthorizedException('Bearer token required');
    const token = header.slice(7).trim();
    if (!token || token.length > 16_384) throw new UnauthorizedException('Invalid bearer token');
    try {
      const { payload } = await jwtVerify(token, this.jwks, {
        algorithms: ['ES256'], issuer: this.issuer, audience: this.audience,
        requiredClaims: ['sub', 'exp', 'iat'], clockTolerance: 5, maxTokenAge: '1h',
      });
      req.user = this.toUser(payload);
      return true;
    } catch (error) {
      if (error instanceof errors.JWKSTimeout) {
        throw new ServiceUnavailableException('Identity provider keys temporarily unavailable');
      }
      if (error instanceof errors.JWKSNoMatchingKey) {
        throw new UnauthorizedException('Unknown signing key');
      }
      if (error instanceof UnauthorizedException) throw error;
      throw new UnauthorizedException('Invalid or expired access token');
    }
  }

  private toUser(p: JWTPayload): AuthenticatedUser {
    if (typeof p.sub !== 'string' || p.sub.length < 1 || p.sub.length > 255) {
      throw new UnauthorizedException('Invalid token subject');
    }
    if (typeof p.email !== 'string' || p.email.length > 320 || !EMAIL_RE.test(p.email) || p.email_verified !== true) {
      throw new UnauthorizedException('A verified email is required');
    }
    const user: AuthenticatedUser = { sub: p.sub, email: p.email, email_verified: true, aal: p.aal === 'aal2' ? 'aal2' : 'aal1' };
    if (typeof p.name === 'string' && p.name.length <= 200) user.name = p.name;
    return user;
  }
}

@Injectable()
class DatabaseService {
  private readonly pool: Pool;
  constructor() {
    const connectionString = process.env.DATABASE_URL;
    if (!connectionString) throw new Error('DATABASE_URL is required');
    this.pool = new Pool({
      connectionString, max: 10, connectionTimeoutMillis: 5_000, idleTimeoutMillis: 30_000,
      statement_timeout: 10_000, application_name: 'eden-connect-api',
      ssl: process.env.DATABASE_SSL === 'true' ? { rejectUnauthorized: true } : undefined,
    });
    this.pool.on('error', () => { /* Do not log connection details. */ });
  }
  async onModuleDestroy(): Promise<void> { await this.pool.end(); }

  async withIdentity<T>(user: AuthenticatedUser, work: (client: PoolClient, id: string) => Promise<T>): Promise<T> {
    const client = await this.pool.connect().catch(() => { throw new ServiceUnavailableException('Database unavailable'); });
    try {
      await client.query('BEGIN');
      await client.query('SET LOCAL ROLE eden_app');
      const result = await client.query<{ user_id: string }>(
        'SELECT user_id FROM app.ensure_identity($1, $2, $3, $4)',
        [user.sub, user.email, user.name ?? null, user.email_verified],
      );
      const id = result.rows[0]?.user_id;
      if (!id) throw new Error('Identity synchronization returned no user');
      const value = await work(client, id);
      await client.query('COMMIT');
      return value;
    } catch (error) {
      await client.query('ROLLBACK').catch(() => undefined);
      const code = (error as { code?: string })?.code;
      if (code === '23505') throw new ConflictException('Resource already exists');
      if (code === '42501') throw new ForbiddenException('Access denied');
      if (code === '22023') throw new BadRequestException('Invalid request');
      throw error;
    } finally { client.release(); }
  }

  async withTenant<T>(
    user: AuthenticatedUser,
    tenantId: string,
    work: (client: PoolClient, id: string) => Promise<T>,
  ): Promise<T> {
    return this.withIdentity(user, async (client, id) => {
      await client.query('SELECT app.set_tenant_context($1)', [tenantId]);
      const membership = await client.query<{ role_code: string; mfa_required: boolean }>(`
        SELECT r.code AS role_code,
               EXISTS (
                 SELECT 1 FROM unnest($1::text[]) AS sensitive(code)
                 WHERE app.membership_has_permission(m.id, sensitive.code)
               ) AS mfa_required
        FROM public.memberships m
        JOIN public.roles r ON r.id = m.role_id
        WHERE m.tenant_id = app.current_tenant_id()
          AND m.user_id = app.current_user_id()
          AND m.status = 'active'
      `, [MFA_REQUIRED_PERMISSIONS]);
      const row = membership.rows[0];
      if (row && (row.role_code === 'company_admin' || row.mfa_required) && user.aal !== 'aal2') {
        throw new ForbiddenException('MFA (AAL2) is required for members holding administrative permissions');
      }
      return work(client, id);
    });
  }

  async requirePermission(client: PoolClient, userId: string, permission: string): Promise<void> {
    const result = await client.query<{ allowed: boolean }>(`
      SELECT (
        EXISTS (
          SELECT 1
          FROM public.memberships m
          JOIN public.role_permissions rp ON rp.role_id = m.role_id
          WHERE m.tenant_id = app.current_tenant_id()
            AND m.user_id = $1 AND m.status = 'active'
            AND rp.permission_code = $2
        )
        OR EXISTS (
          SELECT 1
          FROM public.memberships m
          JOIN public.membership_permission_overrides o
            ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
          WHERE m.tenant_id = app.current_tenant_id()
            AND m.user_id = $1 AND m.status = 'active'
            AND o.permission_code = $2 AND o.effect = 'grant'
        )
      ) AND NOT EXISTS (
        SELECT 1
        FROM public.memberships m
        JOIN public.membership_permission_overrides o
          ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
        WHERE m.tenant_id = app.current_tenant_id()
          AND m.user_id = $1 AND m.status = 'active'
          AND o.permission_code = $2 AND o.effect = 'deny'
      ) AS allowed
    `, [userId, permission]);
    if (result.rows[0]?.allowed !== true) throw new ForbiddenException('Permission required: ' + permission);
  }

  async requireCanAssignRole(client: PoolClient, userId: string, roleId: string): Promise<void> {
    const result = await client.query<{ has_unheld_permission: boolean }>(`
      SELECT EXISTS (
        SELECT 1
        FROM public.role_permissions target_permission
        WHERE target_permission.role_id = $2
          AND NOT (
            (
              EXISTS (
                SELECT 1
                FROM public.memberships m
                JOIN public.role_permissions actor_permission ON actor_permission.role_id = m.role_id
                WHERE m.tenant_id = app.current_tenant_id()
                  AND m.user_id = $1 AND m.status = 'active'
                  AND actor_permission.permission_code = target_permission.permission_code
              )
              OR EXISTS (
                SELECT 1
                FROM public.memberships m
                JOIN public.membership_permission_overrides o
                  ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
                WHERE m.tenant_id = app.current_tenant_id()
                  AND m.user_id = $1 AND m.status = 'active'
                  AND o.permission_code = target_permission.permission_code AND o.effect = 'grant'
              )
            )
            AND NOT EXISTS (
              SELECT 1
              FROM public.memberships m
              JOIN public.membership_permission_overrides o
                ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
              WHERE m.tenant_id = app.current_tenant_id()
                AND m.user_id = $1 AND m.status = 'active'
                AND o.permission_code = target_permission.permission_code AND o.effect = 'deny'
            )
          )
      ) AS has_unheld_permission
    `, [userId, roleId]);
    if (result.rows[0]?.has_unheld_permission === true) {
      throw new ForbiddenException('You cannot assign a role containing permissions you do not hold');
    }
  }

  /**
   * Interdit d'agir sur un membre qui détient des permissions que l'acteur n'a pas
   * (rétrogradation, désactivation). Complète requireCanAssignRole, qui ne contrôle que le rôle attribué.
   */
  async requireCanManageTarget(client: PoolClient, actorUserId: string, targetMembershipId: string): Promise<void> {
    const result = await client.query<{ exceeds: boolean }>(`
      SELECT EXISTS (
        SELECT 1
        FROM public.permissions p
        WHERE app.membership_has_permission($2::uuid, p.code)
          AND NOT COALESCE(app.membership_has_permission(
            (SELECT m.id FROM public.memberships m
              WHERE m.tenant_id = app.current_tenant_id()
                AND m.user_id = $1 AND m.status = 'active'),
            p.code), false)
      ) AS exceeds
    `, [actorUserId, targetMembershipId]);
    if (result.rows[0]?.exceeds === true) {
      throw new ForbiddenException('You cannot manage a member who holds permissions you do not hold');
    }
  }

  async lockTenantMemberships(client: PoolClient, tenantId: string): Promise<void> {
    await client.query('SELECT pg_advisory_xact_lock(hashtextextended($1, 0))', [tenantId]);
  }

  async preventLastAdminRemoval(client: PoolClient, tenantId: string, membershipId: string): Promise<void> {
    const target = await client.query<{ role_code: string }>(`
      SELECT r.code AS role_code
      FROM public.memberships m JOIN public.roles r ON r.id = m.role_id
      WHERE m.tenant_id = $1 AND m.id = $2 AND m.status = 'active'
      FOR UPDATE OF m
    `, [tenantId, membershipId]);
    if (target.rowCount !== 1) throw new BadRequestException('Active membership not found');
    if (target.rows[0].role_code !== 'company_admin') return;
    const count = await client.query<{ count: string }>(`
      SELECT count(*)::text AS count
      FROM public.memberships m JOIN public.roles r ON r.id = m.role_id
      WHERE m.tenant_id = $1 AND m.status = 'active' AND r.code = 'company_admin'
    `, [tenantId]);
    if (Number(count.rows[0]?.count ?? 0) <= 1) {
      throw new ConflictException('The last company administrator cannot be removed or downgraded');
    }
  }
}

@Controller('auth')
@UseGuards(JwtGuard)
class AuthController {
  constructor(private readonly db: DatabaseService) {}
  @Get('me')
  me(@Req() req: AuthRequest) {
    if (!req.user) throw new UnauthorizedException();
    return this.db.withIdentity(req.user, async (_client, id) => ({
      id, subject: req.user!.sub, email: req.user!.email, fullName: req.user!.name ?? null,
    }));
  }
}

@Controller('tenants')
@UseGuards(JwtGuard)
class TenantController {
  constructor(private readonly db: DatabaseService) {}
  @Get()
  list(@Req() req: AuthRequest) {
    if (!req.user) throw new UnauthorizedException();
    return this.db.withIdentity(req.user, async (client) => {
      const result = await client.query(
        'SELECT tenant_id, name, slug, tenant_status, default_currency, membership_id, membership_status, role_id FROM app.list_my_tenants()',
      );
      return { tenants: result.rows };
    });
  }

  @Get(':tenantId/permissions')
  permissions(@Req() req: AuthRequest, @Param('tenantId') tenantId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId)) throw new BadRequestException('Invalid tenant ID');
    return this.db.withTenant(req.user, tenantId, async (client) => {
      const result = await client.query<{ code: string }>(`
        SELECT p.code
        FROM public.permissions p
        WHERE (
          EXISTS (
            SELECT 1 FROM public.memberships m
            JOIN public.role_permissions rp ON rp.role_id = m.role_id
            WHERE m.tenant_id = app.current_tenant_id()
              AND m.user_id = app.current_user_id() AND m.status = 'active'
              AND rp.permission_code = p.code
          )
          OR EXISTS (
            SELECT 1 FROM public.memberships m
            JOIN public.membership_permission_overrides o
              ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
            WHERE m.tenant_id = app.current_tenant_id()
              AND m.user_id = app.current_user_id() AND m.status = 'active'
              AND o.permission_code = p.code AND o.effect = 'grant'
          )
        )
        AND NOT EXISTS (
          SELECT 1 FROM public.memberships m
          JOIN public.membership_permission_overrides o
            ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
          WHERE m.tenant_id = app.current_tenant_id()
            AND m.user_id = app.current_user_id() AND m.status = 'active'
            AND o.permission_code = p.code AND o.effect = 'deny'
        )
        ORDER BY p.code
      `);
      return { tenantId, permissions: result.rows.map((row) => row.code) };
    });
  }

  @Post(':tenantId/select')
  select(@Req() req: AuthRequest, @Param('tenantId') tenantId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId)) throw new BadRequestException('Invalid tenant ID');
    return this.db.withTenant(req.user, tenantId, async () => ({ selectedTenantId: tenantId }));
  }

  @Post()
  @SensitiveRoute()
  create(@Req() req: AuthRequest, @Body() body: unknown) {
    if (!req.user) throw new UnauthorizedException();
    if (!body || typeof body !== 'object' || Array.isArray(body)) throw new BadRequestException('Invalid tenant payload');
    const input = body as Record<string, unknown>;
    const name = typeof input.name === 'string' ? input.name.trim() : '';
    const slug = typeof input.slug === 'string' ? input.slug.trim() : '';
    const currency = input.defaultCurrency === undefined ? 'USD' : input.defaultCurrency;
    if (name.length < 2 || name.length > 120 ||
        !/^[a-z0-9]([a-z0-9-]{1,46}[a-z0-9])?$/.test(slug) ||
        (currency !== 'USD' && currency !== 'CDF')) throw new BadRequestException('Invalid tenant fields');
    return this.db.withIdentity(req.user, async (client) => {
      const maxTenants = positiveIntEnv('MAX_ADMIN_TENANTS_PER_USER', 10);
      const owned = await client.query<{ n: string }>(`
        SELECT count(*)::text AS n
        FROM app.list_my_tenants() t
        WHERE t.membership_status = 'active'
          AND t.role_id = (SELECT r.id FROM public.roles r WHERE r.code = 'company_admin' AND r.tenant_id IS NULL)
      `);
      if (Number(owned.rows[0]?.n ?? 0) >= maxTenants) {
        throw new HttpException({ statusCode: 429, message: 'Tenant limit reached for this account' }, 429);
      }
      const result = await client.query<{ tenant_id: string; membership_id: string }>(
        'SELECT tenant_id, membership_id FROM app.create_tenant_for_current_user($1, $2, $3)',
        [name, slug, currency],
      );
      const row = result.rows[0];
      if (!row) throw new Error('Tenant bootstrap returned no result');
      return { tenantId: row.tenant_id, membershipId: row.membership_id, currency };
    });
  }
}

@Injectable()
class ResendEmailService {
  async sendInvitation(input: { to: string; invitationId: string; tenantName: string; token: string; expiresAt: string }): Promise<string> {
    const apiKey = process.env.RESEND_API_KEY;
    const from = process.env.RESEND_FROM_EMAIL;
    const acceptUrl = process.env.INVITATION_ACCEPT_URL;
    if (!apiKey || !from || !acceptUrl) {
      throw new ServiceUnavailableException('Invitation email delivery is not configured');
    }
    let link: URL;
    try {
      link = new URL(acceptUrl);
      if (link.protocol !== 'https:' && process.env.NODE_ENV !== 'test') throw new Error('HTTPS required');
      link.hash = new URLSearchParams({ token: input.token }).toString();
    } catch {
      throw new ServiceUnavailableException('Invitation email configuration is invalid');
    }
    const escapeHtml = (value: string) => value.replace(/[&<>"']/g, (char) => ({
      '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
    })[char]!);
    const tenant = escapeHtml(input.tenantName);
    const href = escapeHtml(link.toString());
    const expiry = new Date(input.expiresAt).toISOString();
    let response: Response;
    try {
      response = await fetch('https://api.resend.com/emails', {
        method: 'POST',
        signal: AbortSignal.timeout(8_000),
        headers: {
          authorization: `Bearer ${apiKey}`,
          'content-type': 'application/json',
          'idempotency-key': `eden-connect/invitation/${input.invitationId}`,
        },
        body: JSON.stringify({
          from, to: [input.to], subject: `Invitation à rejoindre ${input.tenantName} sur Eden Connect`,
          html: `<p>Vous êtes invité à rejoindre <strong>${tenant}</strong> sur Eden Connect.</p><p><a href="${href}">Accepter l’invitation</a></p><p>Ce lien expire le ${escapeHtml(expiry)}.</p><p>Si vous n’attendiez pas cette invitation, ignorez ce message.</p>`,
          text: `Vous êtes invité à rejoindre ${input.tenantName} sur Eden Connect. Acceptez l’invitation : ${link.toString()} (expiration : ${expiry}). Si vous n’attendiez pas cette invitation, ignorez ce message.`,
        }),
      });
    } catch {
      throw new ServiceUnavailableException('Resend is temporarily unavailable');
    }
    if (!response.ok) throw new ServiceUnavailableException('Resend rejected the invitation email');
    let payload: { id?: unknown };
    try { payload = await response.json() as { id?: unknown }; } catch {
      throw new ServiceUnavailableException('Resend returned an invalid response');
    }
    if (typeof payload.id !== 'string' || payload.id.length > 200) {
      throw new ServiceUnavailableException('Resend returned an invalid message identifier');
    }
    return payload.id;
  }
}

@Controller('tenants/:tenantId/members')
@UseGuards(JwtGuard)
class MemberController {
  constructor(private readonly db: DatabaseService, private readonly email: ResendEmailService) {}

  @Get()
  list(@Req() req: AuthRequest, @Param('tenantId') tenantId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId)) throw new BadRequestException('Invalid tenant ID');
    return this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      const result = await client.query(`
        SELECT m.id AS membership_id, m.user_id, u.email, u.full_name,
               m.role_id, r.code AS role_code, r.name AS role_name,
               m.status, m.created_at
        FROM public.memberships m
        JOIN public.users u ON u.id = m.user_id
        JOIN public.roles r ON r.id = m.role_id
        WHERE m.tenant_id = app.current_tenant_id()
        ORDER BY u.email
      `);
      return { members: result.rows };
    });
  }

  @Post('invitations')
  @SensitiveRoute()
  async invite(@Req() req: AuthRequest, @Param('tenantId') tenantId: string, @Body() body: unknown) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId)) throw new BadRequestException('Invalid tenant ID');
    if (!body || typeof body !== 'object' || Array.isArray(body)) throw new BadRequestException('Invalid invitation payload');
    const input = body as Record<string, unknown>;
    const email = typeof input.email === 'string' ? input.email.trim().toLowerCase() : '';
    const roleId = typeof input.roleId === 'string' ? input.roleId : '';
    if (!EMAIL_RE.test(email) || email.length > 320 || !UUID_RE.test(roleId)) {
      throw new BadRequestException('A valid email and roleId are required');
    }
    const token = randomBytes(32).toString('base64url');
    const tokenHash = createHash('sha256').update(token, 'utf8').digest();
    const invitation = await this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      const hourlyQuota = positiveIntEnv('INVITATIONS_PER_TENANT_PER_HOUR', 50);
      const recent = await client.query<{ n: string }>(`
        SELECT count(*)::text AS n FROM public.tenant_invitations
        WHERE tenant_id = app.current_tenant_id() AND created_at > now() - interval '1 hour'
      `);
      if (Number(recent.rows[0]?.n ?? 0) >= hourlyQuota) {
        throw new HttpException({ statusCode: 429, message: 'Invitation quota exceeded for this tenant; retry later' }, 429);
      }
      const role = await client.query<{ id: string }>(`
        SELECT r.id
        FROM public.roles r
        WHERE r.id = $1 AND (r.tenant_id IS NULL OR r.tenant_id = app.current_tenant_id())
      `, [roleId]);
      if (role.rowCount !== 1) throw new BadRequestException('Role is not available in this tenant');
      await this.db.requireCanAssignRole(client, userId, roleId);
      const existing = await client.query<{ status: string }>(`
        SELECT m.status FROM public.memberships m
        JOIN public.users u ON u.id = m.user_id
        WHERE m.tenant_id = app.current_tenant_id() AND u.email = $1
      `, [email]);
      if (existing.rowCount) throw new ConflictException('This user already has a membership; use membership management');
      await client.query(`
        UPDATE public.tenant_invitations SET revoked_at = now()
        WHERE tenant_id = app.current_tenant_id() AND email = $1
          AND accepted_at IS NULL AND revoked_at IS NULL AND expires_at <= now()
      `, [email]);
      const result = await client.query<{ id: string; expires_at: string; tenant_name: string }>(`
        INSERT INTO public.tenant_invitations
          (tenant_id, email, role_id, token_hash, invited_by_membership_id, expires_at)
        VALUES (
          app.current_tenant_id(), $1, $2, $3,
          (SELECT id FROM public.memberships WHERE tenant_id = app.current_tenant_id()
             AND user_id = app.current_user_id() AND status = 'active'),
          now() + interval '7 days'
        )
        RETURNING id, expires_at, (SELECT name FROM public.tenants WHERE id = app.current_tenant_id()) AS tenant_name
      `, [email, roleId, tokenHash]);
      const invitation = result.rows[0];
      await client.query(`
        INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id, metadata)
        VALUES (app.current_tenant_id(), $1, 'membership.invitation.created',
                'invitation', $2, jsonb_build_object('email', $3::text, 'role_id', $4::text))
      `, [userId, invitation.id, email, roleId]);
      return {
        id: invitation.id, email, expiresAt: invitation.expires_at,
        tenantName: invitation.tenant_name,
      };
    });
    try {
      const providerMessageId = await this.email.sendInvitation({
        to: invitation.email, invitationId: invitation.id,
        tenantName: invitation.tenantName, token, expiresAt: invitation.expiresAt,
      });
      await this.db.withTenant(req.user, tenantId, async (client) => {
        await client.query(`
          UPDATE public.tenant_invitations
          SET delivery_status = 'sent', provider_message_id = $1, email_sent_at = now()
          WHERE id = $2 AND tenant_id = app.current_tenant_id()
            AND accepted_at IS NULL AND revoked_at IS NULL
        `, [providerMessageId, invitation.id]);
      });
      return { invitationId: invitation.id, email: invitation.email,
        expiresAt: invitation.expiresAt, deliveryStatus: 'sent' };
    } catch (error) {
      await this.db.withTenant(req.user, tenantId, async (client) => {
        await client.query(`
          UPDATE public.tenant_invitations
          SET delivery_status = 'failed', revoked_at = now()
          WHERE id = $1 AND tenant_id = app.current_tenant_id()
            AND accepted_at IS NULL AND revoked_at IS NULL
        `, [invitation.id]);
      }).catch(() => undefined);
      throw error instanceof ServiceUnavailableException ? error
        : new ServiceUnavailableException('Invitation email could not be delivered');
    }
  }

  @Get('invitations')
  invitations(@Req() req: AuthRequest, @Param('tenantId') tenantId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId)) throw new BadRequestException('Invalid tenant ID');
    return this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      const result = await client.query(`
        SELECT i.id, i.email, i.role_id, r.code AS role_code, i.expires_at,
               i.accepted_at, i.revoked_at, i.delivery_status, i.email_sent_at, i.created_at
        FROM public.tenant_invitations i
        JOIN public.roles r ON r.id = i.role_id
        WHERE i.tenant_id = app.current_tenant_id()
        ORDER BY i.created_at DESC
      `);
      return { invitations: result.rows };
    });
  }

  @Delete('invitations/:invitationId')
  revokeInvitation(@Req() req: AuthRequest, @Param('tenantId') tenantId: string,
    @Param('invitationId') invitationId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId) || !UUID_RE.test(invitationId)) throw new BadRequestException('Invalid identifier');
    return this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      const result = await client.query(`
        UPDATE public.tenant_invitations SET revoked_at = now()
        WHERE id = $1 AND tenant_id = app.current_tenant_id()
          AND accepted_at IS NULL AND revoked_at IS NULL
        RETURNING id, email
      `, [invitationId]);
      if (result.rowCount !== 1) throw new BadRequestException('Pending invitation not found');
      await client.query(`
        INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id, metadata)
        VALUES (app.current_tenant_id(), $1, 'membership.invitation.revoked',
                'invitation', $2, jsonb_build_object('email', $3::text))
      `, [userId, invitationId, result.rows[0].email]);
      return { revoked: true, invitationId };
    });
  }

  @Patch(':membershipId/role')
  changeRole(@Req() req: AuthRequest, @Param('tenantId') tenantId: string,
    @Param('membershipId') membershipId: string, @Body() body: unknown) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId) || !UUID_RE.test(membershipId)) throw new BadRequestException('Invalid identifier');
    if (!body || typeof body !== 'object' || Array.isArray(body)) throw new BadRequestException('Invalid role payload');
    const roleId = (body as Record<string, unknown>).roleId;
    if (typeof roleId !== 'string' || !UUID_RE.test(roleId)) throw new BadRequestException('Valid roleId required');
    return this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      await this.db.lockTenantMemberships(client, tenantId);
      await this.db.requireCanManageTarget(client, userId, membershipId);
      const role = await client.query<{ id: string; code: string }>(`
        SELECT r.id, r.code
        FROM public.roles r
        WHERE r.id = $1 AND (r.tenant_id IS NULL OR r.tenant_id = app.current_tenant_id())
      `, [roleId]);
      if (role.rowCount !== 1) throw new BadRequestException('Role is not available in this tenant');
      await this.db.requireCanAssignRole(client, userId, roleId);
      if (role.rows[0].code !== 'company_admin') {
        await this.db.preventLastAdminRemoval(client, tenantId, membershipId);
      }
      const result = await client.query<{ role_id: string }>(`
        UPDATE public.memberships SET role_id = $1
        WHERE id = $2 AND tenant_id = app.current_tenant_id() AND status = 'active'
        RETURNING role_id
      `, [roleId, membershipId]);
      if (result.rowCount !== 1) throw new BadRequestException('Active membership not found');
      await client.query(`
        INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id, metadata)
        VALUES (app.current_tenant_id(), $1, 'membership.role.updated',
                'membership', $2, jsonb_build_object('role_id', $3::text))
      `, [userId, membershipId, roleId]);
      return { membershipId, roleId };
    });
  }

  @Post(':membershipId/reactivate')
  reactivate(@Req() req: AuthRequest, @Param('tenantId') tenantId: string,
    @Param('membershipId') membershipId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId) || !UUID_RE.test(membershipId)) throw new BadRequestException('Invalid identifier');
    return this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      await this.db.lockTenantMemberships(client, tenantId);
      const target = await client.query<{ role_id: string }>(`
        SELECT m.role_id
        FROM public.memberships m
        WHERE m.id = $1 AND m.tenant_id = app.current_tenant_id() AND m.status = 'disabled'
        FOR UPDATE OF m
      `, [membershipId]);
      if (target.rowCount !== 1) throw new BadRequestException('Disabled membership not found');
      await this.db.requireCanAssignRole(client, userId, target.rows[0].role_id);
      const result = await client.query(`
        UPDATE public.memberships SET status = 'active'
        WHERE id = $1 AND tenant_id = app.current_tenant_id() AND status = 'disabled'
        RETURNING id
      `, [membershipId]);
      if (result.rowCount !== 1) throw new BadRequestException('Disabled membership not found');
      await client.query(`
        INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id)
        VALUES (app.current_tenant_id(), $1, 'membership.reactivated', 'membership', $2)
      `, [userId, membershipId]);
      return { reactivated: true, membershipId };
    });
  }

  @Delete(':membershipId')
  revokeMembership(@Req() req: AuthRequest, @Param('tenantId') tenantId: string,
    @Param('membershipId') membershipId: string) {
    if (!req.user) throw new UnauthorizedException();
    if (!UUID_RE.test(tenantId) || !UUID_RE.test(membershipId)) throw new BadRequestException('Invalid identifier');
    return this.db.withTenant(req.user, tenantId, async (client, userId) => {
      await this.db.requirePermission(client, userId, 'members.manage');
      const self = await client.query(
        'SELECT 1 FROM public.memberships WHERE id = $1 AND user_id = $2 AND tenant_id = app.current_tenant_id()',
        [membershipId, userId],
      );
      if (self.rowCount) throw new ConflictException('You cannot revoke your own membership');
      await this.db.lockTenantMemberships(client, tenantId);
      await this.db.requireCanManageTarget(client, userId, membershipId);
      await this.db.preventLastAdminRemoval(client, tenantId, membershipId);
      const result = await client.query(`
        UPDATE public.memberships SET status = 'disabled'
        WHERE id = $1 AND tenant_id = app.current_tenant_id() AND status = 'active'
        RETURNING id
      `, [membershipId]);
      if (result.rowCount !== 1) throw new BadRequestException('Active membership not found');
      await client.query(`
        INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id)
        VALUES (app.current_tenant_id(), $1, 'membership.disabled', 'membership', $2)
      `, [userId, membershipId]);
      return { revoked: true, membershipId };
    });
  }
}

@Controller('invitations')
@UseGuards(JwtGuard)
class InvitationAcceptanceController {
  constructor(private readonly db: DatabaseService) {}

  @Post('accept')
  @SensitiveRoute()
  accept(@Req() req: AuthRequest, @Body() body: unknown) {
    if (!req.user) throw new UnauthorizedException();
    if (!body || typeof body !== 'object' || Array.isArray(body)) throw new BadRequestException('Invalid invitation payload');
    const token = (body as Record<string, unknown>).token;
    if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(token)) {
      throw new BadRequestException('Invalid invitation token');
    }
    const tokenHash = createHash('sha256').update(token, 'utf8').digest();
    return this.db.withIdentity(req.user, async (client) => {
      const result = await client.query<{ tenant_id: string; membership_id: string }>(
        'SELECT tenant_id, membership_id FROM app.accept_tenant_invitation($1)',
        [tokenHash],
      );
      const row = result.rows[0];
      if (!row) throw new Error('Invitation acceptance returned no membership');
      return { accepted: true, tenantId: row.tenant_id, membershipId: row.membership_id };
    });
  }
}

@Module({
  controllers: [AuthController, TenantController, MemberController, InvitationAcceptanceController],
  providers: [DatabaseService, JwtGuard, ResendEmailService, { provide: APP_GUARD, useClass: RateLimitGuard }],
})
export class AppModule {}
