package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

func (s *Store) Sync(ctx context.Context, req SyncRequest, nowMs int64) (SyncResponse, error) {
	resp := SyncResponse{
		ServerTime:        nowMs,
		AcceptedIDs:       make([]string, 0),
		Conflicts:         make([]SyncConflict, 0),
		Changes:           make([]DiaryEntry, 0),
		Reports:           make([]AnalysisReport, 0),
		DigestAcceptedIDs: make([]string, 0),
		DigestConflicts:   make([]DigestConflict, 0),
		DigestChanges:     make([]DailyDigest, 0),
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return resp, err
	}
	defer tx.Rollback()

	var currentSeq int64
	if err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM server_meta WHERE key = 'seq'`).Scan(&currentSeq); err != nil {
		return resp, err
	}
	var currentDigestSeq int64
	if err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM server_meta WHERE key = 'digest_seq'`).Scan(&currentDigestSeq); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			currentDigestSeq = 0
		} else {
			return resp, err
		}
	}

	pushedAccepted := make(map[string]struct{}, len(req.Entries))
	pushedConflicts := make(map[string]struct{}, len(req.Entries))

	for _, incoming := range req.Entries {
		incoming.ID = strings.ToLower(strings.TrimSpace(incoming.ID))
		if incoming.ID == "" || incoming.DayKey == "" {
			continue
		}
		incoming.normalize()

		existing, found, err := getEntryTx(ctx, tx, incoming.ID)
		if err != nil {
			return resp, err
		}

		if !found {
			currentSeq++
			incoming.ServerSeq = currentSeq
			if err := upsertEntryTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
			pushedAccepted[incoming.ID] = struct{}{}
			continue
		}

		existing.normalize()
		switch {
		case incoming.Revision > existing.Revision:
			currentSeq++
			incoming.ServerSeq = currentSeq
			if err := upsertEntryTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
			pushedAccepted[incoming.ID] = struct{}{}

		case incoming.Revision == existing.Revision:
			if incoming.contentEqual(existing) {
				resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
				pushedAccepted[incoming.ID] = struct{}{}
			} else if incoming.UpdatedAt > existing.UpdatedAt {
				currentSeq++
				incoming.ServerSeq = currentSeq
				if err := upsertEntryTx(ctx, tx, incoming); err != nil {
					return resp, err
				}
				resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
				pushedAccepted[incoming.ID] = struct{}{}
			} else {
				if _, duplicate := pushedConflicts[incoming.ID]; duplicate {
					continue
				}
				pushedConflicts[incoming.ID] = struct{}{}
				resp.Conflicts = append(resp.Conflicts, SyncConflict{
					ID:          incoming.ID,
					Reason:      "same_revision_conflict",
					ServerEntry: existing,
				})
			}

		default:
			// incoming.Revision < existing.Revision: keep server newer revision and surface conflict
			if _, duplicate := pushedConflicts[incoming.ID]; duplicate {
				continue
			}
			pushedConflicts[incoming.ID] = struct{}{}
			resp.Conflicts = append(resp.Conflicts, SyncConflict{
				ID:          incoming.ID,
				Reason:      "server_newer_revision",
				ServerEntry: existing,
			})
		}
	}

	if _, err := tx.ExecContext(ctx, `UPDATE server_meta SET value = ? WHERE key = 'seq'`, fmt.Sprintf("%d", currentSeq)); err != nil {
		return resp, err
	}

	pushedDigestAccepted := make(map[string]struct{}, len(req.Digests))
	pushedDigestConflicts := make(map[string]struct{}, len(req.Digests))
	for _, incoming := range req.Digests {
		incoming.normalize()
		if incoming.LogicalDate == "" {
			continue
		}
		existing, found, err := getDigestTx(ctx, tx, incoming.LogicalDate)
		if err != nil {
			return resp, err
		}
		if !found {
			currentDigestSeq++
			incoming.ServerSeq = currentDigestSeq
			if err := upsertDigestTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
			pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
			continue
		}
		existing.normalize()
		switch {
		case incoming.Revision > existing.Revision:
			currentDigestSeq++
			incoming.ServerSeq = currentDigestSeq
			if err := upsertDigestTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
			pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
		case incoming.Revision == existing.Revision:
			if incoming.contentEqual(existing) {
				resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
				pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
			} else if incoming.UpdatedAt > existing.UpdatedAt {
				currentDigestSeq++
				incoming.ServerSeq = currentDigestSeq
				if err := upsertDigestTx(ctx, tx, incoming); err != nil {
					return resp, err
				}
				resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
				pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
			} else {
				if _, duplicate := pushedDigestConflicts[incoming.LogicalDate]; duplicate {
					continue
				}
				pushedDigestConflicts[incoming.LogicalDate] = struct{}{}
				resp.DigestConflicts = append(resp.DigestConflicts, DigestConflict{
					LogicalDate:  incoming.LogicalDate,
					Reason:       "same_revision_conflict",
					ServerDigest: existing,
				})
			}
		default:
			if _, duplicate := pushedDigestConflicts[incoming.LogicalDate]; duplicate {
				continue
			}
			pushedDigestConflicts[incoming.LogicalDate] = struct{}{}
			resp.DigestConflicts = append(resp.DigestConflicts, DigestConflict{
				LogicalDate:  incoming.LogicalDate,
				Reason:       "server_newer_revision",
				ServerDigest: existing,
			})
		}
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO server_meta(key, value) VALUES ('digest_seq', ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value;`,
		fmt.Sprintf("%d", currentDigestSeq),
	); err != nil {
		return resp, err
	}

	if req.DailySpendingWindow != nil || len(req.DailySpending) > 0 {
		if err := applyDailySpendingWindowTx(ctx, tx, req.DailySpendingWindow, req.DailySpending, nowMs); err != nil {
			return resp, err
		}
	}

	if req.RecentTxWindow != nil || len(req.RecentTxs) > 0 {
		if err := applyRecentTxsWindowTx(ctx, tx, req.RecentTxWindow, req.RecentTxs, nowMs); err != nil {
			return resp, err
		}
	}

	// Bounded paging when v2 or explicit paging options are supplied.
	usePaging := req.ProtocolVersion >= 2 || req.Paging != nil
	pageItems := 100
	pageBytes := 512 << 10
	if req.Paging != nil {
		if req.Paging.PageItems > 0 {
			pageItems = req.Paging.PageItems
			if pageItems > 500 {
				pageItems = 500
			}
		}
		if req.Paging.PageBytes > 0 {
			pageBytes = req.Paging.PageBytes
			if pageBytes > 1<<20 {
				pageBytes = 1 << 20
			}
		}
	}

	var currentReportSeq int64
	if err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM server_meta WHERE key = 'report_seq'`).Scan(&currentReportSeq); err != nil {
		if !errors.Is(err, sql.ErrNoRows) {
			return resp, err
		}
	}
	var instanceID string
	_ = tx.QueryRowContext(ctx, `SELECT value FROM server_meta WHERE key = 'server_instance_id'`).Scan(&instanceID)
	var recoveryGen int64 = 1
	_ = tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM server_meta WHERE key = 'recovery_generation'`).Scan(&recoveryGen)
	if recoveryGen < 1 {
		recoveryGen = 1
	}

	// Pull changes newer than cursor (skipping rows just accepted from this same request).
	entryHighWater := currentSeq
	entryNextCursor := req.Cursor
	entryHasMore := false
	entryBytesUsed := 0
	rows, err := tx.QueryContext(ctx, `
		SELECT id, day_key, created_at, updated_at, text, raw_text, source,
		       mood_json, topics_json, people_json, linked_tx_ids_json, photos_json,
		       revision, deleted_at, server_seq
		FROM diary_entries
		WHERE server_seq > ? AND server_seq <= ?
		ORDER BY server_seq ASC;`, req.Cursor, entryHighWater)
	if err != nil {
		return resp, err
	}
	for rows.Next() {
		entry, err := scanEntry(rows)
		if err != nil {
			rows.Close()
			return resp, err
		}
		if _, skip := pushedAccepted[entry.ID]; skip {
			entryNextCursor = entry.ServerSeq
			continue
		}
		if _, skip := pushedConflicts[entry.ID]; skip {
			entryNextCursor = entry.ServerSeq
			continue
		}
		if usePaging {
			raw, _ := json.Marshal(entry)
			if len(resp.Changes) > 0 && (len(resp.Changes) >= pageItems || entryBytesUsed+len(raw) > pageBytes) {
				entryHasMore = true
				break
			}
			entryBytesUsed += len(raw)
		}
		resp.Changes = append(resp.Changes, entry)
		entryNextCursor = entry.ServerSeq
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return resp, err
	}
	if err := rows.Close(); err != nil {
		return resp, err
	}
	if !entryHasMore && entryNextCursor < entryHighWater {
		entryNextCursor = entryHighWater
	}

	// Pull reports either by monotonic report_seq (v2) or created_at (v1 legacy).
	var reportsPage *SyncPageState
	if req.ReportsSeqCursor != nil {
		rCursor := *req.ReportsSeqCursor
		rNextCursor := rCursor
		rHasMore := false
		rBytesUsed := 0
		rRows, err := tx.QueryContext(ctx, `
			SELECT id, period_start, period_end, title, body_markdown, created_at, read_at, report_seq
			FROM analysis_reports
			WHERE report_seq > ? AND report_seq <= ?
			ORDER BY report_seq ASC;`, rCursor, currentReportSeq)
		if err != nil {
			return resp, err
		}
		for rRows.Next() {
			var rep AnalysisReport
			var readAt sql.NullInt64
			if err := rRows.Scan(&rep.ID, &rep.PeriodStart, &rep.PeriodEnd, &rep.Title, &rep.BodyMarkdown, &rep.CreatedAt, &readAt, &rep.ReportSeq); err != nil {
				rRows.Close()
				return resp, err
			}
			if readAt.Valid {
				v := readAt.Int64
				rep.ReadAt = &v
			}
			if usePaging {
				raw, _ := json.Marshal(rep)
				if len(resp.Reports) > 0 && (len(resp.Reports) >= pageItems || rBytesUsed+len(raw) > pageBytes) {
					rHasMore = true
					break
				}
				rBytesUsed += len(raw)
			}
			resp.Reports = append(resp.Reports, rep)
			rNextCursor = rep.ReportSeq
		}
		if err := rRows.Err(); err != nil {
			rRows.Close()
			return resp, err
		}
		if err := rRows.Close(); err != nil {
			return resp, err
		}
		if !rHasMore && rNextCursor < currentReportSeq {
			rNextCursor = currentReportSeq
		}
		reportsPage = &SyncPageState{
			Cursor:     rCursor,
			HighWater:  currentReportSeq,
			NextCursor: rNextCursor,
			HasMore:    rHasMore,
		}
	} else {
		rRows, err := tx.QueryContext(ctx, `
			SELECT id, period_start, period_end, title, body_markdown, created_at, read_at
			FROM analysis_reports
			WHERE created_at > ?
			ORDER BY period_end DESC, created_at DESC;`, req.ReportsSince)
		if err != nil {
			return resp, err
		}
		for rRows.Next() {
			rep, err := scanReport(rRows)
			if err != nil {
				rRows.Close()
				return resp, err
			}
			resp.Reports = append(resp.Reports, rep)
		}
		if err := rRows.Err(); err != nil {
			rRows.Close()
			return resp, err
		}
		if err := rRows.Close(); err != nil {
			return resp, err
		}
	}

	// Pull daily digest changes newer than digest_cursor.
	digestHighWater := currentDigestSeq
	digestNextCursor := req.DigestCursor
	digestHasMore := false
	digestBytesUsed := 0
	dRows, err := tx.QueryContext(ctx, `
		SELECT logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
		       edited_manually, updated_at, revision, server_seq
		FROM daily_digests
		WHERE server_seq > ? AND server_seq <= ?
		ORDER BY server_seq ASC;`, req.DigestCursor, digestHighWater)
	if err != nil {
		return resp, err
	}
	for dRows.Next() {
		d, err := scanDigest(dRows)
		if err != nil {
			dRows.Close()
			return resp, err
		}
		if _, skip := pushedDigestAccepted[d.LogicalDate]; skip {
			digestNextCursor = d.ServerSeq
			continue
		}
		if _, skip := pushedDigestConflicts[d.LogicalDate]; skip {
			digestNextCursor = d.ServerSeq
			continue
		}
		if usePaging {
			raw, _ := json.Marshal(d)
			if len(resp.DigestChanges) > 0 && (len(resp.DigestChanges) >= pageItems || digestBytesUsed+len(raw) > pageBytes) {
				digestHasMore = true
				break
			}
			digestBytesUsed += len(raw)
		}
		resp.DigestChanges = append(resp.DigestChanges, d)
		digestNextCursor = d.ServerSeq
	}
	if err := dRows.Err(); err != nil {
		dRows.Close()
		return resp, err
	}
	if err := dRows.Close(); err != nil {
		return resp, err
	}
	if !digestHasMore && digestNextCursor < digestHighWater {
		digestNextCursor = digestHighWater
	}

	if usePaging {
		resp.ProtocolVersion = 2
		resp.ServerInstanceID = instanceID
		resp.RecoveryGeneration = recoveryGen
		resp.ServerCursor = entryNextCursor
		resp.DigestCursor = digestNextCursor
		resp.EntriesPage = &SyncPageState{
			Cursor:     req.Cursor,
			HighWater:  entryHighWater,
			NextCursor: entryNextCursor,
			HasMore:    entryHasMore,
		}
		resp.DigestsPage = &SyncPageState{
			Cursor:     req.DigestCursor,
			HighWater:  digestHighWater,
			NextCursor: digestNextCursor,
			HasMore:    digestHasMore,
		}
		if reportsPage != nil {
			resp.ReportsPage = reportsPage
		}
	} else {
		resp.ServerCursor = currentSeq
		resp.DigestCursor = currentDigestSeq
	}
	if err := tx.Commit(); err != nil {
		return resp, err
	}
	return resp, nil
}
