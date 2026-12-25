package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

const (
	JobStatusQueued      = "queued"
	JobStatusRunning     = "running"
	JobStatusSucceeded   = "succeeded"
	JobStatusRetry       = "retry"
	JobStatusNeedsReview = "needs_review"
	JobStatusSkipped     = "skipped"
	JobStatusFailed      = "failed"
)

// ErrStaleLease indicates a worker tried to renew or finalize a job after its
// lease expired or was reclaimed by another owner.
var ErrStaleLease = errors.New("job lease owner or version mismatch")

type ServiceJob struct {
	ID              string `json:"id"`
	JobType         string `json:"job_type"`
	ScopeKey        string `json:"scope_key,omitempty"`
	IdempotencyKey  string `json:"idempotency_key"`
	Status          string `json:"status"`
	Attempts        int    `json:"attempts"`
	MaxAttempts     int    `json:"max_attempts"`
	NextRunAt       int64  `json:"next_run_at"`
	LeaseOwner      string `json:"lease_owner,omitempty"`
	LeaseVersion    int64  `json:"lease_version"`
	LeaseExpiresAt  int64  `json:"lease_expires_at,omitempty"`
	PaidCallStarted bool   `json:"paid_call_started"`
	ErrorCategory   string `json:"error_category,omitempty"`
	ErrorDetail     string `json:"error_detail,omitempty"`
	ResultRef       string `json:"result_ref,omitempty"`
	CreatedAt       int64  `json:"created_at"`
	UpdatedAt       int64  `json:"updated_at"`
}

func scanServiceJob(r rowScanner) (ServiceJob, error) {
	var j ServiceJob
	var paid int
	err := r.Scan(
		&j.ID, &j.JobType, &j.ScopeKey, &j.IdempotencyKey, &j.Status,
		&j.Attempts, &j.MaxAttempts, &j.NextRunAt, &j.LeaseOwner, &j.LeaseVersion,
		&j.LeaseExpiresAt, &paid, &j.ErrorCategory, &j.ErrorDetail, &j.ResultRef,
		&j.CreatedAt, &j.UpdatedAt,
	)
	j.PaidCallStarted = paid != 0
	return j, err
}

const serviceJobCols = `id, job_type, scope_key, idempotency_key, status,
	attempts, max_attempts, next_run_at, lease_owner, lease_version,
	lease_expires_at, paid_call_started, error_category, error_detail,
	result_ref, created_at, updated_at`

// EnqueueJob inserts a new job keyed uniquely by idempotency_key. If a job
// with the same idempotency_key already exists, it returns the existing job
// with created=false without duplicating work.
func (s *Store) EnqueueJob(ctx context.Context, job ServiceJob, nowMs int64) (ServiceJob, bool, error) {
	job.ID = strings.TrimSpace(job.ID)
	job.IdempotencyKey = strings.TrimSpace(job.IdempotencyKey)
	if job.ID == "" || job.JobType == "" || job.IdempotencyKey == "" {
		return ServiceJob{}, false, errors.New("job requires id, job_type, and idempotency_key")
	}
	if job.MaxAttempts < 1 {
		job.MaxAttempts = 3
	}
	if job.Status == "" {
		job.Status = JobStatusQueued
	}
	if job.NextRunAt == 0 {
		job.NextRunAt = nowMs
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ServiceJob{}, false, err
	}
	defer tx.Rollback()

	res, err := tx.ExecContext(ctx, `
		INSERT OR IGNORE INTO service_jobs(
			id, job_type, scope_key, idempotency_key, status, attempts, max_attempts,
			next_run_at, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?);`,
		job.ID, job.JobType, job.ScopeKey, job.IdempotencyKey, job.Status,
		job.MaxAttempts, job.NextRunAt, nowMs, nowMs,
	)
	if err != nil {
		return ServiceJob{}, false, err
	}
	affected, _ := res.RowsAffected()
	existing, err := scanServiceJob(tx.QueryRowContext(ctx,
		`SELECT `+serviceJobCols+` FROM service_jobs WHERE idempotency_key = ?`, job.IdempotencyKey,
	))
	if err != nil {
		return ServiceJob{}, false, err
	}
	if err := tx.Commit(); err != nil {
		return ServiceJob{}, false, err
	}
	return existing, affected > 0, nil
}

func (s *Store) GetJob(ctx context.Context, id string) (ServiceJob, bool, error) {
	j, err := scanServiceJob(s.db.QueryRowContext(ctx,
		`SELECT `+serviceJobCols+` FROM service_jobs WHERE id = ?`, strings.TrimSpace(id),
	))
	if errors.Is(err, sql.ErrNoRows) {
		return ServiceJob{}, false, nil
	}
	if err != nil {
		return ServiceJob{}, false, err
	}
	return j, true, nil
}

// ClaimJob atomically acquires a lease on a queued/retry job whose next_run_at <= nowMs.
// Returns claimed=false when another worker already holds or completed the job.
func (s *Store) ClaimJob(ctx context.Context, id, owner string, lease time.Duration, nowMs int64) (ServiceJob, bool, error) {
	if lease <= 0 {
		lease = 2 * time.Minute
	}
	expiresAt := nowMs + lease.Milliseconds()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ServiceJob{}, false, err
	}
	defer tx.Rollback()

	res, err := tx.ExecContext(ctx, `
		UPDATE service_jobs
		SET status = ?,
		    attempts = attempts + 1,
		    lease_owner = ?,
		    lease_version = lease_version + 1,
		    lease_expires_at = ?,
		    updated_at = ?
		WHERE id = ?
		  AND status IN (?, ?)
		  AND next_run_at <= ?
		  AND attempts < max_attempts;`,
		JobStatusRunning, owner, expiresAt, nowMs,
		strings.TrimSpace(id), JobStatusQueued, JobStatusRetry, nowMs,
	)
	if err != nil {
		return ServiceJob{}, false, err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ServiceJob{}, false, nil
	}
	claimed, err := scanServiceJob(tx.QueryRowContext(ctx,
		`SELECT `+serviceJobCols+` FROM service_jobs WHERE id = ?`, strings.TrimSpace(id),
	))
	if err != nil {
		return ServiceJob{}, false, err
	}
	if err := tx.Commit(); err != nil {
		return ServiceJob{}, false, err
	}
	return claimed, true, nil
}

// RenewJobLease extends the lease ONLY if owner and leaseVersion still match.
func (s *Store) RenewJobLease(ctx context.Context, id, owner string, leaseVersion int64, lease time.Duration, nowMs int64) error {
	if lease <= 0 {
		lease = 2 * time.Minute
	}
	res, err := s.db.ExecContext(ctx, `
		UPDATE service_jobs
		SET lease_expires_at = ?, updated_at = ?
		WHERE id = ? AND status = ? AND lease_owner = ? AND lease_version = ?;`,
		nowMs+lease.Milliseconds(), nowMs, strings.TrimSpace(id), JobStatusRunning, owner, leaseVersion,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrStaleLease
	}
	return nil
}

// MarkJobPaidCallStarted records that a potentially billed external model call
// has started so a subsequent crash transitions the job to needs_review instead
// of blindly re-billing on retry.
func (s *Store) MarkJobPaidCallStarted(ctx context.Context, id, owner string, leaseVersion int64, nowMs int64) error {
	res, err := s.db.ExecContext(ctx, `
		UPDATE service_jobs
		SET paid_call_started = 1, updated_at = ?
		WHERE id = ? AND status = ? AND lease_owner = ? AND lease_version = ?;`,
		nowMs, strings.TrimSpace(id), JobStatusRunning, owner, leaseVersion,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrStaleLease
	}
	return nil
}

// CompleteJob finalizes a running job using fencing token validation.
// A stale worker whose lease was reclaimed receives ErrStaleLease and cannot
// overwrite the newer worker's result.
func (s *Store) CompleteJob(ctx context.Context, id, owner string, leaseVersion int64, status, resultRef, errCat, errDetail string, nextRunAt, nowMs int64) error {
	res, err := s.db.ExecContext(ctx, `
		UPDATE service_jobs
		SET status = ?,
		    result_ref = ?,
		    error_category = ?,
		    error_detail = ?,
		    next_run_at = ?,
		    lease_owner = '',
		    lease_expires_at = 0,
		    updated_at = ?
		WHERE id = ? AND status = ? AND lease_owner = ? AND lease_version = ?;`,
		status, resultRef, errCat, errDetail, nextRunAt, nowMs,
		strings.TrimSpace(id), JobStatusRunning, owner, leaseVersion,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrStaleLease
	}
	return nil
}

// ReclaimExpiredLeases recovers running jobs whose lease expired:
//   - paid_call_started=1 -> needs_review (never blindly double-bill!)
//   - attempts < max_attempts -> retry with bounded backoff
//   - otherwise -> failed
func (s *Store) ReclaimExpiredLeases(ctx context.Context, nowMs int64) (int64, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()

	rows, err := tx.QueryContext(ctx, `
		SELECT id, attempts, max_attempts, paid_call_started
		FROM service_jobs
		WHERE status = ? AND lease_expires_at > 0 AND lease_expires_at <= ?;`,
		JobStatusRunning, nowMs,
	)
	if err != nil {
		return 0, err
	}
	type expired struct {
		id              string
		attempts        int
		maxAttempts     int
		paidCallStarted bool
	}
	var list []expired
	for rows.Next() {
		var e expired
		var paid int
		if err := rows.Scan(&e.id, &e.attempts, &e.maxAttempts, &paid); err != nil {
			rows.Close()
			return 0, err
		}
		e.paidCallStarted = paid != 0
		list = append(list, e)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return 0, err
	}
	rows.Close()

	var reclaimed int64
	for _, e := range list {
		var nextStatus, errCat string
		var nextRunAt int64
		switch {
		case e.paidCallStarted:
			nextStatus = JobStatusNeedsReview
			errCat = "paid_call_unknown_after_crash"
		case e.attempts < e.maxAttempts:
			nextStatus = JobStatusRetry
			errCat = "lease_expired"
			backoff := int64(30_000) << min(e.attempts, 5)
			if backoff > 30*60_000 {
				backoff = 30 * 60_000
			}
			nextRunAt = nowMs + backoff
		default:
			nextStatus = JobStatusFailed
			errCat = "max_attempts_exceeded"
		}
		if _, err := tx.ExecContext(ctx, `
			UPDATE service_jobs
			SET status = ?,
			    error_category = ?,
			    error_detail = ?,
			    next_run_at = ?,
			    lease_owner = '',
			    lease_version = lease_version + 1,
			    lease_expires_at = 0,
			    updated_at = ?
			WHERE id = ?;`,
			nextStatus, errCat, fmt.Sprintf("reclaimed at %d", nowMs), nextRunAt, nowMs, e.id,
		); err != nil {
			return reclaimed, err
		}
		reclaimed++
	}
	if err := tx.Commit(); err != nil {
		return reclaimed, err
	}
	return reclaimed, nil
}
