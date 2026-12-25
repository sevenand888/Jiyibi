package store

import (
	"slices"
	"sort"
	"strings"
)

// DiaryPhotoMeta stores only photo metadata; image binaries are NEVER stored on this server.
type DiaryPhotoMeta struct {
	ID        string  `json:"id"`
	CreatedAt int64   `json:"created_at"`
	OSSKey    *string `json:"oss_key,omitempty"`
	OSSURL    *string `json:"oss_url,omitempty"`
}

func optStrEqual(a, b *string) bool {
	av := ""
	if a != nil {
		av = *a
	}
	bv := ""
	if b != nil {
		bv = *b
	}
	return av == bv
}

func photosEqual(a, b []DiaryPhotoMeta) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].ID != b[i].ID || a[i].CreatedAt != b[i].CreatedAt ||
			!optStrEqual(a[i].OSSKey, b[i].OSSKey) || !optStrEqual(a[i].OSSURL, b[i].OSSURL) {
			return false
		}
	}
	return true
}

type DiaryEntry struct {
	ID          string           `json:"id"`
	DayKey      string           `json:"day_key"`
	CreatedAt   int64            `json:"created_at"`
	UpdatedAt   int64            `json:"updated_at"`
	Text        string           `json:"text"`
	RawText     string           `json:"raw_text"`
	Source      string           `json:"source"`
	Mood        []string         `json:"mood"`
	Topics      []string         `json:"topics"`
	People      []string         `json:"people"`
	LinkedTxIDs []string         `json:"linked_tx_ids"`
	Photos      []DiaryPhotoMeta `json:"photos"`
	Revision    int              `json:"revision"`
	DeletedAt   *int64           `json:"deleted_at"`
	ServerSeq   int64            `json:"server_seq,omitempty"`
}

func (e *DiaryEntry) normalize() {
	if e.Mood == nil {
		e.Mood = []string{}
	}
	if e.Topics == nil {
		e.Topics = []string{}
	}
	if e.People == nil {
		e.People = []string{}
	}
	if e.LinkedTxIDs == nil {
		e.LinkedTxIDs = []string{}
	}
	if e.Photos == nil {
		e.Photos = []DiaryPhotoMeta{}
	} else {
		// Sanitize metadata-only fields (strip whitespace on optional OSS fields).
		clean := make([]DiaryPhotoMeta, 0, len(e.Photos))
		for _, p := range e.Photos {
			p.ID = strings.ToLower(strings.TrimSpace(p.ID))
			if p.ID == "" {
				continue
			}
			if p.OSSKey != nil {
				v := strings.TrimSpace(*p.OSSKey)
				if v == "" {
					p.OSSKey = nil
				} else {
					p.OSSKey = &v
				}
			}
			if p.OSSURL != nil {
				v := strings.TrimSpace(*p.OSSURL)
				if v == "" {
					p.OSSURL = nil
				} else {
					p.OSSURL = &v
				}
			}
			clean = append(clean, p)
		}
		e.Photos = clean
	}
	if e.Source == "" {
		e.Source = "text"
	}
	if e.Revision < 1 {
		e.Revision = 1
	}
}

func (e DiaryEntry) contentEqual(o DiaryEntry) bool {
	if e.DayKey != o.DayKey || e.Text != o.Text || e.RawText != o.RawText || e.Source != o.Source {
		return false
	}
	if !slices.Equal(e.Mood, o.Mood) || !slices.Equal(e.Topics, o.Topics) ||
		!slices.Equal(e.People, o.People) || !slices.Equal(e.LinkedTxIDs, o.LinkedTxIDs) ||
		!photosEqual(e.Photos, o.Photos) {
		return false
	}
	if (e.DeletedAt == nil) != (o.DeletedAt == nil) {
		return false
	}
	if e.DeletedAt != nil && o.DeletedAt != nil && *e.DeletedAt != *o.DeletedAt {
		return false
	}
	return true
}

type DailySpending struct {
	DayKey         string         `json:"day_key"`
	ExpenseCents   int64          `json:"expense_cents"`
	IncomeCents    int64          `json:"income_cents"`
	TxCount        int            `json:"tx_count"`
	CategoryTotals map[string]int `json:"category_totals"`
}

type AnalysisReport struct {
	ID           string `json:"id"`
	PeriodStart  string `json:"period_start"`
	PeriodEnd    string `json:"period_end"`
	Title        string `json:"title"`
	BodyMarkdown string `json:"body_markdown"`
	CreatedAt    int64  `json:"created_at"`
	ReadAt       *int64 `json:"read_at"`
	ReportSeq    int64  `json:"report_seq,omitempty"`
}

type SyncConflict struct {
	ID          string     `json:"id"`
	Reason      string     `json:"reason"`
	ServerEntry DiaryEntry `json:"server_entry"`
}

// DailyDigest stores an independently organized plain-text summary for a logical day.
type DailyDigest struct {
	LogicalDate       string   `json:"logical_date"`
	Text              string   `json:"text"`
	GeneratedAt       *int64   `json:"generated_at"`
	SourceFragmentIDs []string `json:"source_fragment_ids"`
	SourceFingerprint string   `json:"source_fingerprint"`
	EditedManually    bool     `json:"edited_manually"`
	UpdatedAt         int64    `json:"updated_at"`
	Revision          int      `json:"revision"`
	ServerSeq         int64    `json:"server_seq,omitempty"`
}

func (d *DailyDigest) normalize() {
	d.LogicalDate = strings.TrimSpace(d.LogicalDate)
	if d.SourceFragmentIDs == nil {
		d.SourceFragmentIDs = []string{}
	} else {
		clean := make([]string, 0, len(d.SourceFragmentIDs))
		for _, id := range d.SourceFragmentIDs {
			v := strings.ToLower(strings.TrimSpace(id))
			if v != "" {
				clean = append(clean, v)
			}
		}
		d.SourceFragmentIDs = clean
	}
	if d.Revision < 1 {
		d.Revision = 1
	}
}

func (d DailyDigest) contentEqual(o DailyDigest) bool {
	if d.LogicalDate != o.LogicalDate || d.Text != o.Text ||
		d.SourceFingerprint != o.SourceFingerprint || d.EditedManually != o.EditedManually {
		return false
	}
	if (d.GeneratedAt == nil) != (o.GeneratedAt == nil) {
		return false
	}
	if d.GeneratedAt != nil && o.GeneratedAt != nil && *d.GeneratedAt != *o.GeneratedAt {
		return false
	}
	aIDs := append([]string(nil), d.SourceFragmentIDs...)
	bIDs := append([]string(nil), o.SourceFragmentIDs...)
	sort.Strings(aIDs)
	sort.Strings(bIDs)
	return slices.Equal(aIDs, bIDs)
}

type DigestConflict struct {
	LogicalDate  string      `json:"logical_date"`
	Reason       string      `json:"reason"`
	ServerDigest DailyDigest `json:"server_digest"`
}

type SyncPagingOptions struct {
	PageItems int `json:"page_items,omitempty"`
	PageBytes int `json:"page_bytes,omitempty"`
}

type SyncPageState struct {
	Cursor     int64 `json:"cursor"`
	HighWater  int64 `json:"high_water"`
	NextCursor int64 `json:"next_cursor"`
	HasMore    bool  `json:"has_more"`
}

type SyncRequest struct {
	ProtocolVersion     int                `json:"protocol_version,omitempty"`
	Cursor              int64              `json:"cursor"`
	Entries             []DiaryEntry       `json:"entries"`
	DailySpending       []DailySpending    `json:"daily_spending,omitempty"`
	DailySpendingWindow *FinanceWindowMeta `json:"daily_spending_window,omitempty"`
	RecentTxs           []FinanceTxRecord  `json:"recent_txs,omitempty"`
	RecentTxWindow      *FinanceWindowMeta `json:"recent_txs_window,omitempty"`
	ReportsSince        int64              `json:"reports_since"`
	ReportsSeqCursor    *int64             `json:"reports_seq_cursor,omitempty"`
	DigestCursor        int64              `json:"digest_cursor"`
	Digests             []DailyDigest      `json:"digests"`
	Paging              *SyncPagingOptions `json:"paging,omitempty"`
}

type SyncResponse struct {
	ProtocolVersion    int              `json:"protocol_version,omitempty"`
	ServerInstanceID   string           `json:"server_instance_id,omitempty"`
	RecoveryGeneration int64            `json:"recovery_generation,omitempty"`
	ServerCursor       int64            `json:"server_cursor"`
	ServerTime         int64            `json:"server_time"`
	AcceptedIDs        []string         `json:"accepted_ids"`
	Conflicts          []SyncConflict   `json:"conflicts"`
	Changes            []DiaryEntry     `json:"changes"`
	Reports            []AnalysisReport `json:"reports"`
	DigestCursor       int64            `json:"digest_cursor"`
	DigestAcceptedIDs  []string         `json:"digest_accepted_ids"`
	DigestConflicts    []DigestConflict `json:"digest_conflicts"`
	DigestChanges      []DailyDigest    `json:"digest_changes"`
	EntriesPage        *SyncPageState   `json:"entries_page,omitempty"`
	DigestsPage        *SyncPageState   `json:"digests_page,omitempty"`
	ReportsPage        *SyncPageState   `json:"reports_page,omitempty"`
}

type HealthStats struct {
	EntriesCount      int
	DigestsCount      int
	ReportsCount      int
	SpendingDaysCount int
	LastAnalyzeAt     int64
	LastAnalyzeStatus string
	LastAnalyzeError  string
	LastBackupAt      int64
}
