-- sqlc pilot (P1-5, 2026-12-22): stable server_meta CRUD only.
-- Hand-written SQL elsewhere in store remains the escape hatch; expand
-- this file only for queries that have settled. Regenerate with
-- `sqlc generate` in server/diary and commit the generated diff.

-- name: GetMeta :one
SELECT value FROM server_meta WHERE key = ?;

-- name: SetMeta :exec
INSERT INTO server_meta(key, value) VALUES (?, ?)
ON CONFLICT(key) DO UPDATE SET value = excluded.value;
