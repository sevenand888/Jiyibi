package api

const (
	ProtocolVersion = 2

	defaultSyncPageItems = 100
	maxSyncPageItems     = 500
	maxSyncPageBytes     = 1 << 20 // 1 MiB
	maxSnapshotTxsLimit  = 3000
)

// ServerCapabilities declares only features that are both implemented and enabled.
// Each subsequent package flips its corresponding bit to true once its real path
// and compatibility tests are in place.
type ServerCapabilities struct {
	PurposeConsent bool `json:"purpose_consent"`
	FinanceWindow  bool `json:"finance_window"`
	SyncPagination bool `json:"sync_pagination"`
	ReportSeq      bool `json:"report_seq"`
	AsyncJobs      bool `json:"async_jobs"`
	RequestBudget  bool `json:"request_budget"`
}

type ServerLimits struct {
	MaxBodyBytes     int `json:"max_body_bytes"`
	MaxSnapshotTxs   int `json:"max_snapshot_txs"`
	MaxSyncPageItems int `json:"max_sync_page_items"`
	MaxSyncPageBytes int `json:"max_sync_page_bytes"`
}

type ServerPaging struct {
	DefaultPageItems int `json:"default_page_items"`
	MaxPageItems     int `json:"max_page_items"`
	MaxPageBytes     int `json:"max_page_bytes"`
}

func (s *Server) capabilities() ServerCapabilities {
	return ServerCapabilities{
		PurposeConsent: true,
		FinanceWindow:  true,
		SyncPagination: true,
		ReportSeq:      true,
		AsyncJobs:      true,
		RequestBudget:  true,
	}
}

// DataPolicy exposes only safe non-secret booleans describing which optional
// external data flows this deployment allows.
type DataPolicy struct {
	XiaoerImportEnabled      bool `json:"xiaoer_import_enabled"`
	IRecorderImportEnabled   bool `json:"irecorder_import_enabled"`
	AnalyzeAllowExternalData bool `json:"analyze_allow_external"`
	FinanceAllowOSS          bool `json:"finance_allow_oss"`
}

func (s *Server) limits() ServerLimits {
	return ServerLimits{
		MaxBodyBytes:     maxBodyBytes,
		MaxSnapshotTxs:   maxSnapshotTxsLimit,
		MaxSyncPageItems: maxSyncPageItems,
		MaxSyncPageBytes: maxSyncPageBytes,
	}
}

func (s *Server) pagingLimits() ServerPaging {
	return ServerPaging{
		DefaultPageItems: defaultSyncPageItems,
		MaxPageItems:     maxSyncPageItems,
		MaxPageBytes:     maxSyncPageBytes,
	}
}
