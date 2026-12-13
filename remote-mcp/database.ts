import { createHash } from "node:crypto";
import { errors } from "oidc-provider";
import pg from "pg";
import type { Caller, Task } from "../supabase/functions/lekon-mcp/caller.ts";
import type { Configuration } from "./config.ts";

type Payload = Record<string, unknown>;

const lookupKey = (value: string) =>
  createHash("sha256").update(value).digest("hex");

export function database(config: Configuration) {
  const pool = new pg.Pool({
    connectionString: config.database,
    ssl: config.local ? false : { ca: config.databaseCA, rejectUnauthorized: true },
    connectionTimeoutMillis: 5_000,
    statement_timeout: 5_000,
  });
  // Driver errors can contain connection details. Publish only static messages.
  pool.on("error", () => console.error("Connector database connection interrupted"));

  const active = async (account: string): Promise<boolean> => {
    const { rows } = await pool.query(
      "select lekon_connector.account_active($1) as active",
      [account],
    );
    return rows[0]?.active === true;
  };

  function caller(account: string): Caller {
    async function tasks(limit: number, cursor?: string, id?: string): Promise<Task[]> {
      return (await pool.query(
        "select * from lekon_connector.tasks($1, $2, $3, $4)",
        [account, cursor, id, limit],
      )).rows;
    }
    return {
      id: account,
      list: (limit, cursor) => tasks(limit, cursor),
      task: async (id) => (await tasks(1, undefined, id))[0],
      pushCapture: async (_id, title, _millis, reference) => {
        const { rows } = await pool.query(
          "select lekon_connector.capture($1, $2, $3) as result",
          [account, reference, title],
        );
        return rows[0].result;
      },
    };
  }

  class Adapter {
    private readonly kind: string;

    constructor(kind: string) {
      this.kind = kind;
    }

    async upsert(id: string, payload: Payload, ttl: number) {
      // Opaque tokens have their bearer value in jti. Keep only its hash in storage.
      const { jti, ...rest } = payload;
      await pool.query(
        `insert into lekon_connector.oauth_state (kind, lookup_key, payload, expires_at)
         values ($1, $2, $3, now() + $4 * interval '1 second')
         on conflict (kind, lookup_key) do update
         set payload = excluded.payload, expires_at = excluded.expires_at`,
        [this.kind, lookupKey(id), this.kind === "Session" ? { ...rest, jti } : rest, ttl],
      );
    }

    async find(id: string): Promise<Payload | undefined> {
      const { rows } = await pool.query(
        `select payload from lekon_connector.oauth_state
         where kind = $1 and lookup_key = $2 and expires_at > now()`,
        [this.kind, lookupKey(id)],
      );
      return rows[0] ? { ...rows[0].payload, jti: id } : undefined;
    }

    async findByUid(uid: string): Promise<Payload | undefined> {
      const { rows } = await pool.query(
        `select payload from lekon_connector.oauth_state
         where kind = 'Session' and payload->>'uid' = $1 and expires_at > now()`,
        [uid],
      );
      return rows[0]?.payload;
    }

    findByUserCode(): Promise<undefined> {
      // The provider's device authorization grant is disabled.
      return Promise.resolve(undefined);
    }

    async destroy(id: string) {
      await pool.query(
        "delete from lekon_connector.oauth_state where kind = $1 and lookup_key = $2",
        [this.kind, lookupKey(id)],
      );
    }

    async consume(id: string) {
      const { rowCount } = await pool.query(
        `update lekon_connector.oauth_state
         set payload = jsonb_set(payload, '{consumed}', to_jsonb(floor(extract(epoch from now()))))
         where kind = $1 and lookup_key = $2 and not (payload ? 'consumed') and expires_at > now()`,
        [this.kind, lookupKey(id)],
      );
      if (rowCount !== 1) throw new errors.InvalidGrant("Credential already used or expired");
    }

    async revokeByGrantId(grantId: string) {
      await pool.query(
        "delete from lekon_connector.oauth_state where kind = $1 and payload->>'grantId' = $2",
        [this.kind, grantId],
      );
    }
  }

  return { Adapter, active, caller, close: () => pool.end() };
}

export type Database = ReturnType<typeof database>;
