import {
  BadRequestException, ConflictException, ForbiddenException, CanActivate, Controller, ExecutionContext, Get, Injectable, Module, Post, Req, Body, Param,
  ServiceUnavailableException, UnauthorizedException, UseGuards,
} from '@nestjs/common';
import { createRemoteJWKSet, errors, jwtVerify } from 'jose';
import type { JWTPayload } from 'jose';
import { Pool, PoolClient } from 'pg';
import type { Request } from 'express';

interface AuthenticatedUser { sub: string; email: string; email_verified: true; name?: string; }
type AuthRequest = Request & { user?: AuthenticatedUser };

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
      return createRemoteJWKSet(url, { timeoutDuration: 5_000, cooldownDuration: 30_000, cacheMaxAge: 600_000 });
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
      if (error instanceof errors.JWKSNoMatchingKey || error instanceof errors.JWKSTimeout) {
        throw new ServiceUnavailableException('Identity provider keys temporarily unavailable');
      }
      if (error instanceof UnauthorizedException) throw error;
      throw new UnauthorizedException('Invalid or expired access token');
    }
  }

  private toUser(p: JWTPayload): AuthenticatedUser {
    if (typeof p.sub !== 'string' || p.sub.length < 1 || p.sub.length > 255) {
      throw new UnauthorizedException('Invalid token subject');
    }
    if (typeof p.email !== 'string' || p.email.length > 320 || !p.email.includes('@') || p.email_verified !== true) {
      throw new UnauthorizedException('A verified email is required');
    }
    const user: AuthenticatedUser = { sub: p.sub, email: p.email, email_verified: true };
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
      return work(client, id);
    });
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
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(tenantId)) {
      throw new BadRequestException('Invalid tenant ID');
    }
    return this.db.withTenant(req.user, tenantId, async (client) => {
      const result = await client.query<{ code: string }>(`
        SELECT p.code
        FROM public.permissions p
        WHERE (
          EXISTS (
            SELECT 1
            FROM public.memberships m
            JOIN public.role_permissions rp ON rp.role_id = m.role_id
            WHERE m.tenant_id = app.current_tenant_id()
              AND m.user_id = app.current_user_id()
              AND m.status = 'active'
              AND rp.permission_code = p.code
          )
          OR EXISTS (
            SELECT 1
            FROM public.memberships m
            JOIN public.membership_permission_overrides o
              ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
            WHERE m.tenant_id = app.current_tenant_id()
              AND m.user_id = app.current_user_id()
              AND m.status = 'active'
              AND o.permission_code = p.code AND o.effect = 'grant'
          )
        )
        AND NOT EXISTS (
          SELECT 1
          FROM public.memberships m
          JOIN public.membership_permission_overrides o
            ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
          WHERE m.tenant_id = app.current_tenant_id()
            AND m.user_id = app.current_user_id()
            AND m.status = 'active'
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
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(tenantId)) {
      throw new BadRequestException('Invalid tenant ID');
    }
    return this.db.withTenant(req.user, tenantId, async () => ({ selectedTenantId: tenantId }));
  }

  @Post()
  create(@Req() req: AuthRequest, @Body() body: unknown) {
    if (!req.user) throw new UnauthorizedException();
    if (!body || typeof body !== 'object' || Array.isArray(body)) {
      throw new BadRequestException('Invalid tenant payload');
    }
    const input = body as Record<string, unknown>;
    const name = typeof input.name === 'string' ? input.name.trim() : '';
    const slug = typeof input.slug === 'string' ? input.slug.trim() : '';
    const currency = input.defaultCurrency === undefined ? 'USD' : input.defaultCurrency;
    if (name.length < 2 || name.length > 120 ||
        !/^[a-z0-9]([a-z0-9-]{1,46}[a-z0-9])?$/.test(slug) ||
        (currency !== 'USD' && currency !== 'CDF')) {
      throw new BadRequestException('Invalid tenant fields');
    }
    return this.db.withIdentity(req.user, async (client) => {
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

@Module({
  controllers: [AuthController, TenantController],
  providers: [DatabaseService, JwtGuard],
})
export class AppModule {}
