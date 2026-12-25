package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"
)

const (
	metaServerInstanceID  = "server_instance_id"
	metaRecoveryGen       = "recovery_generation"
	defaultRecoveryGenStr = "1"
)

func generateUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

func (s *Store) ensureInstanceMeta(ctx context.Context) error {
	id, err := generateUUIDv4()
	if err != nil {
		return fmt.Errorf("generate server_instance_id: %w", err)
	}
	if _, err := s.db.ExecContext(ctx,
		`INSERT OR IGNORE INTO server_meta(key, value) VALUES (?, ?);`,
		metaServerInstanceID, id,
	); err != nil {
		return fmt.Errorf("init server_instance_id: %w", err)
	}
	if _, err := s.db.ExecContext(ctx,
		`INSERT OR IGNORE INTO server_meta(key, value) VALUES (?, ?);`,
		metaRecoveryGen, defaultRecoveryGenStr,
	); err != nil {
		return fmt.Errorf("init recovery_generation: %w", err)
	}
	return nil
}

// InstanceIdentity returns the persistent server instance identifier and
// recovery generation stored in server_meta.
func (s *Store) InstanceIdentity(ctx context.Context) (string, int64, error) {
	instanceID, err := s.q.GetMeta(ctx, metaServerInstanceID)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", 0, err
	}
	rawGen, err := s.q.GetMeta(ctx, metaRecoveryGen)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", 0, err
	}
	gen, parseErr := strconv.ParseInt(strings.TrimSpace(rawGen), 10, 64)
	if parseErr != nil || gen < 1 {
		gen = 1
	}
	return strings.TrimSpace(instanceID), gen, nil
}

// BumpRecoveryGeneration increments recovery_generation so clients detect
// backup restores or database rollbacks and pause stale incremental cursors.
func (s *Store) BumpRecoveryGeneration(ctx context.Context) (int64, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()

	var rawGen string
	err = tx.QueryRowContext(ctx, `SELECT value FROM server_meta WHERE key = ?`, metaRecoveryGen).Scan(&rawGen)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	gen, parseErr := strconv.ParseInt(strings.TrimSpace(rawGen), 10, 64)
	if parseErr != nil || gen < 1 {
		gen = 1
	}
	next := gen + 1
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO server_meta(key, value) VALUES (?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value;`,
		metaRecoveryGen, strconv.FormatInt(next, 10),
	); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return next, nil
}
