package store

import (
	"context"
	"embed"
	"fmt"
	"io/fs"

	"github.com/pressly/goose/v3"
)

// Schema migrations are versioned SQL files applied by goose (P1-5,
// 2026-12-22). 00001_baseline.sql captures exactly the schema the previous
// hand-rolled CREATE ... IF NOT EXISTS migrate() produced, so upgrading an
// existing database only records goose version 1 and touches no data.
// New schema changes MUST be new numbered files in migrations/; never edit
// an applied migration. Deployments back up the database first (see
// DEPLOY.md); the baseline Down is intentionally a no-op.
//
//go:embed migrations/*.sql
var migrationsFS embed.FS

func (s *Store) migrate(ctx context.Context) error {
	sub, err := fs.Sub(migrationsFS, "migrations")
	if err != nil {
		return fmt.Errorf("migrations fs: %w", err)
	}
	provider, err := goose.NewProvider(goose.DialectSQLite3, s.db, sub)
	if err != nil {
		return fmt.Errorf("goose provider: %w", err)
	}
	if _, err := provider.Up(ctx); err != nil {
		return fmt.Errorf("goose up: %w", err)
	}
	// Legacy pre-photos databases: the baseline CREATE TABLE IF NOT EXISTS
	// cannot add a column to an existing diary_entries table, so keep the
	// old idempotent ensureColumn step. Fresh databases already have it.
	if err := s.ensureColumn(ctx, "diary_entries", "photos_json", "TEXT NOT NULL DEFAULT '[]'"); err != nil {
		return err
	}
	if err := s.ensureInstanceMeta(ctx); err != nil {
		return err
	}
	return nil
}
