// In-memory D1-compatible adapter for tests, backed by Node 22's built-in
// node:sqlite. Real migration SQL files from control-plane/migrations are
// applied so tests exercise the actual production schema and constraints.

import { DatabaseSync } from 'node:sqlite';
import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const MIGRATIONS_DIR = path.resolve(HERE, '../../../migrations');

function normalizeParam(value) {
  if (value === undefined) return null;
  if (typeof value === 'boolean') return value ? 1 : 0;
  if (typeof value === 'bigint') return Number(value);
  return value;
}

class MemoryStatement {
  constructor(sqlite, sql, params = []) {
    this.sqlite = sqlite;
    this.sql = sql;
    this.params = params;
  }

  bind(...params) {
    return new MemoryStatement(this.sqlite, this.sql, params.map(normalizeParam));
  }

  async first(column) {
    const row = this.sqlite.prepare(this.sql).get(...this.params);
    if (!row) return null;
    return column ? row[column] : { ...row };
  }

  async all() {
    const rows = this.sqlite.prepare(this.sql).all(...this.params);
    return { success: true, results: rows.map((row) => ({ ...row })), meta: { changes: 0 } };
  }

  async run() {
    const info = this.sqlite.prepare(this.sql).run(...this.params);
    return {
      success: true,
      meta: {
        changes: Number(info.changes ?? 0),
        last_row_id: Number(info.lastInsertRowid ?? 0),
      },
    };
  }

  /** Synchronous execution used by batch() inside its transaction. */
  executeSync() {
    const stmt = this.sqlite.prepare(this.sql);
    const isQuery = /^\s*(SELECT|WITH|EXPLAIN)\b/i.test(this.sql);
    if (isQuery) {
      return { success: true, results: stmt.all(...this.params).map((row) => ({ ...row })), meta: {} };
    }
    const info = stmt.run(...this.params);
    return {
      success: true,
      results: [],
      meta: {
        changes: Number(info.changes ?? 0),
        last_row_id: Number(info.lastInsertRowid ?? 0),
      },
    };
  }
}

export class MemoryD1 {
  constructor({ applyMigrations = true, upToVersion } = {}) {
    this.sqlite = new DatabaseSync(':memory:');
    this.sqlite.exec('PRAGMA foreign_keys = ON;');
    if (applyMigrations) this.applyMigrations({ upToVersion });
    this.prepare = this.prepare.bind(this);
    this.batch = this.batch.bind(this);
    this.exec = this.exec.bind(this);
  }

  prepare(sql) {
    return new MemoryStatement(this.sqlite, sql);
  }

  /** D1 batch semantics: statements run atomically in one transaction. */
  async batch(statements) {
    this.sqlite.exec('BEGIN IMMEDIATE');
    try {
      const results = [];
      for (const statement of statements) {
        if (typeof statement?.executeSync !== 'function') {
          throw new TypeError('batch() accepts statements created by prepare()');
        }
        results.push(statement.executeSync());
      }
      this.sqlite.exec('COMMIT');
      return results;
    } catch (error) {
      this.sqlite.exec('ROLLBACK');
      throw error;
    }
  }

  async exec(sql) {
    this.sqlite.exec(sql);
    return { count: 1 };
  }

  /**
   * Applies migration files in numeric order, each inside its own transaction
   * (mirroring D1's per-migration implicit transaction).
   * Returns the list of applied migration filenames.
   */
  applyMigrations({ upToVersion } = {}) {
    const files = readdirSync(MIGRATIONS_DIR)
      .filter((name) => /^\d+_.+\.sql$/.test(name))
      .sort((a, b) => Number(a.split('_', 1)[0]) - Number(b.split('_', 1)[0]));
    const applied = [];
    for (const name of files) {
      const version = Number(name.split('_', 1)[0]);
      if (upToVersion !== undefined && version > upToVersion) break;
      const sql = readFileSync(path.join(MIGRATIONS_DIR, name), 'utf8');
      this.sqlite.exec('BEGIN IMMEDIATE');
      try {
        this.sqlite.exec(sql);
        this.sqlite.exec('COMMIT');
      } catch (error) {
        try {
          this.sqlite.exec('ROLLBACK');
        } catch {
          // ignore rollback failure; the original error is more useful
        }
        throw new Error(`migration ${name} failed: ${error.message}`);
      }
      applied.push(name);
    }
    return applied;
  }

  close() {
    this.sqlite.close();
  }
}

export function createMemoryD1(options) {
  return new MemoryD1(options);
}
