package ossclient

// Read-only Aliyun OSS client for the diary service, backed by the official
// alibabacloud-oss-go-sdk-v2 (Apache-2.0) since P1-6 (2026-12-22). The SDK
// owns signing (V4), transport and XML decoding; this package keeps the
// policy layer that must not change: single-bucket allowlist, configured
// prefix confinement, text-extension allowlist, credential redaction, list
// paging/truncation semantics and the historical error string shape.
// Only List/Head/Get are exposed — there is intentionally no write path.

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/aliyun/alibabacloud-oss-go-sdk-v2/oss"
	"github.com/aliyun/alibabacloud-oss-go-sdk-v2/oss/credentials"
)

const (
	maxListPages       = 50
	defaultListMaxKeys = 1000

	// defaultRegion is only a signing-scope fallback for loopback/IP test
	// endpoints; real endpoints carry the region in the host name
	// (oss-cn-shanghai.aliyuncs.com) and it is derived from there.
	defaultRegion = "cn-shanghai"
)

var allowedTextExts = map[string]struct{}{
	".json":  {},
	".jsonl": {},
	".md":    {},
	".txt":   {},
	".csv":   {},
}

var (
	ErrForbiddenBucket = errors.New("oss bucket must be configured by the service operator and have a valid OSS name")
	ErrInvalidKey      = errors.New("invalid oss key or prefix")
	ErrDisallowedExt   = errors.New("only .json, .jsonl, .md, .txt, .csv objects are readable")
	ErrOutOfPrefix     = errors.New("key is outside configured oss prefix")
)

type Options struct {
	Endpoint        string
	Bucket          string
	Prefix          string
	AccessKeyID     string
	AccessKeySecret string
	HTTPClient      *http.Client
}

// Client is a strictly read-only Aliyun OSS client scoped to the deployment bucket.
// It intentionally implements only GET and HEAD operations (no PUT/POST/DELETE).
type Client struct {
	sdk             *oss.Client
	scheme          string
	endpointHost    string // host[:port] without bucket prefix
	region          string
	pathStyle       bool // true for loopback/IP test servers
	bucket          string
	prefix          string
	accessKeyID     string
	accessKeySecret string
}

type ObjectMeta struct {
	Key          string    `json:"key"`
	Size         int64     `json:"size"`
	LastModified time.Time `json:"last_modified"`
	ETag         string    `json:"etag"`
	Readable     bool      `json:"readable"`
}

type ListOptions struct {
	Prefix    string
	Recursive bool
	MaxItems  int
}

type ListResult struct {
	Bucket    string       `json:"bucket"`
	Prefix    string       `json:"prefix"`
	Recursive bool         `json:"recursive"`
	Dirs      []string     `json:"dirs"`
	Objects   []ObjectMeta `json:"objects"`
	Truncated bool         `json:"truncated"`
}

type RangeResult struct {
	Key          string
	Offset       int64
	Data         []byte
	TotalSize    int64
	EOF          bool
	ETag         string
	LastModified time.Time
}

type StreamResult struct {
	Key          string
	Body         io.ReadCloser
	TotalSize    int64
	ETag         string
	LastModified time.Time
}

func New(opts Options) (*Client, error) {
	bucket := strings.TrimSpace(opts.Bucket)
	if !ValidBucket(bucket) {
		return nil, ErrForbiddenBucket
	}

	ak := strings.TrimSpace(opts.AccessKeyID)
	sk := strings.TrimSpace(opts.AccessKeySecret)
	if ak == "" || sk == "" {
		return nil, errors.New("oss access key id and secret are required")
	}

	rawEndpoint := strings.TrimSpace(opts.Endpoint)
	if rawEndpoint == "" {
		return nil, errors.New("oss endpoint is required")
	}
	if !strings.Contains(rawEndpoint, "://") {
		rawEndpoint = "https://" + rawEndpoint
	}
	u, err := url.Parse(rawEndpoint)
	if err != nil || u.Host == "" {
		return nil, fmt.Errorf("invalid oss endpoint %q", rawEndpoint)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return nil, fmt.Errorf("unsupported oss endpoint scheme %q", scheme)
	}

	host := u.Host
	hostname := u.Hostname()
	bucketPrefix := strings.ToLower(bucket) + "."
	if strings.HasPrefix(strings.ToLower(hostname), bucketPrefix) {
		host = host[len(bucketPrefix):]
		hostname = hostname[len(bucketPrefix):]
	}

	pathStyle := isLoopbackOrIP(hostname)
	region := regionFromEndpointHost(hostname)

	prefix := strings.TrimLeft(strings.TrimSpace(opts.Prefix), "/")
	if prefix != "" {
		if err := validatePath(prefix, true); err != nil {
			return nil, fmt.Errorf("invalid oss prefix: %w", err)
		}
		prefix = strings.TrimRight(prefix, "/") + "/"
	}

	hc := opts.HTTPClient
	if hc == nil {
		hc = &http.Client{Timeout: 60 * time.Second}
	}

	cfg := oss.NewConfig().
		WithCredentialsProvider(credentials.NewStaticCredentialsProvider(ak, sk)).
		WithRegion(region).
		WithEndpoint(scheme + "://" + host).
		WithUsePathStyle(pathStyle).
		// The hand-written client made exactly one attempt; keep that
		// instead of the SDK default retry policy so callers' own
		// scheduling/budget logic sees failures immediately.
		WithRetryMaxAttempts(1).
		WithHttpClient(hc)

	return &Client{
		sdk:             oss.NewClient(cfg),
		scheme:          scheme,
		endpointHost:    host,
		region:          region,
		pathStyle:       pathStyle,
		bucket:          bucket,
		prefix:          prefix,
		accessKeyID:     ak,
		accessKeySecret: sk,
	}, nil
}

var bucketName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$`)

// ValidBucket validates the deployment-selected bucket. Request payloads and
// model tools cannot change the bucket stored in a Client.
func ValidBucket(bucket string) bool {
	return bucketName.MatchString(bucket)
}

// regionFromEndpointHost derives the V4 signing region from an Aliyun
// endpoint host such as oss-cn-shanghai.aliyuncs.com or
// oss-cn-shanghai-internal.aliyuncs.com. Anything else (loopback/IP test
// servers, custom hosts) falls back to defaultRegion, which only affects
// the signing scope string.
func regionFromEndpointHost(hostname string) string {
	h := strings.ToLower(strings.TrimSpace(hostname))
	if !strings.HasSuffix(h, ".aliyuncs.com") {
		return defaultRegion
	}
	label := strings.SplitN(h, ".", 2)[0]
	label = strings.TrimPrefix(label, "oss-")
	label = strings.TrimSuffix(label, "-internal")
	if label == "" || !strings.Contains(label, "-") {
		return defaultRegion
	}
	return label
}

func (c *Client) Bucket() string { return c.bucket }
func (c *Client) Prefix() string { return c.prefix }

// Redact removes any occurrence of the configured OSS credentials from s.
func (c *Client) Redact(s string) string {
	if c == nil || s == "" {
		return s
	}
	out := s
	if c.accessKeySecret != "" {
		out = strings.ReplaceAll(out, c.accessKeySecret, "[REDACTED]")
	}
	if c.accessKeyID != "" {
		out = strings.ReplaceAll(out, c.accessKeyID, "[REDACTED]")
	}
	return out
}

func IsAllowedTextKey(key string) bool {
	ext := strings.ToLower(path.Ext(strings.TrimSpace(key)))
	_, ok := allowedTextExts[ext]
	return ok
}

func IsJSONKey(key string) bool {
	return strings.EqualFold(path.Ext(strings.TrimSpace(key)), ".json")
}

func validatePath(p string, allowEmpty bool) error {
	if p == "" {
		if allowEmpty {
			return nil
		}
		return ErrInvalidKey
	}
	if strings.ContainsRune(p, '\x00') || strings.ContainsRune(p, '\\') {
		return ErrInvalidKey
	}
	for _, seg := range strings.Split(p, "/") {
		if seg == ".." || seg == "." {
			return ErrInvalidKey
		}
	}
	return nil
}

func (c *Client) normalizeAndCheckPrefix(raw string, allowEmpty bool) (string, error) {
	cleaned := strings.TrimLeft(strings.TrimSpace(raw), "/")
	if err := validatePath(cleaned, allowEmpty); err != nil {
		return "", err
	}
	if c.prefix != "" {
		if cleaned == "" && allowEmpty {
			return c.prefix, nil
		}
		base := strings.TrimSuffix(c.prefix, "/")
		if cleaned == base && allowEmpty {
			return c.prefix, nil
		}
		if !strings.HasPrefix(cleaned, c.prefix) {
			return "", ErrOutOfPrefix
		}
	}
	return cleaned, nil
}

// WithScope returns a derived read-only client confined to subPrefix inside
// the receiver's deployment prefix. It rejects traversal or sibling escapes.
func (c *Client) WithScope(subPrefix string) (*Client, error) {
	if c == nil {
		return nil, nil
	}
	cleaned := strings.TrimLeft(strings.TrimSpace(subPrefix), "/")
	if cleaned == "" {
		return c, nil
	}
	if err := validatePath(cleaned, true); err != nil {
		return nil, fmt.Errorf("invalid scoped oss prefix: %w", err)
	}
	cleaned = strings.TrimRight(cleaned, "/") + "/"
	if c.prefix != "" && !strings.HasPrefix(cleaned, c.prefix) {
		return nil, ErrOutOfPrefix
	}
	scoped := *c
	scoped.prefix = cleaned
	return &scoped, nil
}

// A listing response is untrusted metadata. Recheck each object and directory
// against both the deployment scope and the segment boundary of requestedPrefix.
func (c *Client) listKeyAllowed(key, requestedPrefix string) bool {
	if validatePath(key, false) != nil {
		return false
	}
	if c.prefix != "" && !strings.HasPrefix(key, c.prefix) {
		return false
	}
	if requestedPrefix != "" {
		bound := strings.TrimRight(requestedPrefix, "/") + "/"
		if key != strings.TrimRight(requestedPrefix, "/") && !strings.HasPrefix(key, bound) {
			return false
		}
	}
	return true
}

func strPtr(s string) *string { return &s }

func strVal(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func timeVal(t *time.Time) time.Time {
	if t == nil {
		return time.Time{}
	}
	return *t
}

// ListPageResult returns a single bounded listing page suitable for resumable
// checkpointed scans over buckets exceeding maxListPages / maxItems.
type ListPageResult struct {
	Bucket     string
	Prefix     string
	Dirs       []string
	Objects    []ObjectMeta
	NextMarker string
	Truncated  bool
}

// ListPage performs one bounded ListObjects call starting after marker.
// Returns an error if the service returns a duplicate or regressed marker.
func (c *Client) ListPage(ctx context.Context, opts ListOptions, marker string) (ListPageResult, error) {
	prefix, err := c.normalizeAndCheckPrefix(opts.Prefix, true)
	if err != nil {
		return ListPageResult{}, err
	}
	maxKeys := opts.MaxItems
	if maxKeys <= 0 || maxKeys > defaultListMaxKeys {
		maxKeys = defaultListMaxKeys
	}
	req := &oss.ListObjectsRequest{
		Bucket:  strPtr(c.bucket),
		MaxKeys: int32(maxKeys),
	}
	if prefix != "" {
		req.Prefix = strPtr(prefix)
	}
	if !opts.Recursive {
		req.Delimiter = strPtr("/")
	}
	if marker != "" {
		req.Marker = strPtr(marker)
	}

	parsed, err := c.sdk.ListObjects(ctx, req)
	if err != nil {
		return ListPageResult{}, c.opError("list", "", err)
	}

	out := ListPageResult{
		Bucket:    c.bucket,
		Prefix:    prefix,
		Dirs:      make([]string, 0),
		Objects:   make([]ObjectMeta, 0),
		Truncated: parsed.IsTruncated,
	}
	dirSeen := make(map[string]struct{})
	for _, cp := range parsed.CommonPrefixes {
		p := strVal(cp.Prefix)
		if p == "" || !c.listKeyAllowed(p, prefix) {
			continue
		}
		if _, ok := dirSeen[p]; !ok {
			dirSeen[p] = struct{}{}
			out.Dirs = append(out.Dirs, p)
		}
	}
	lastKey := ""
	for _, obj := range parsed.Contents {
		key := strVal(obj.Key)
		lastKey = key
		if !c.listKeyAllowed(key, prefix) {
			continue
		}
		if strings.HasSuffix(key, "/") && obj.Size == 0 {
			if !opts.Recursive && key != prefix {
				if _, ok := dirSeen[key]; !ok {
					dirSeen[key] = struct{}{}
					out.Dirs = append(out.Dirs, key)
				}
			}
			continue
		}
		out.Objects = append(out.Objects, ObjectMeta{
			Key:          key,
			Size:         obj.Size,
			LastModified: timeVal(obj.LastModified),
			ETag:         strings.Trim(strings.TrimSpace(strVal(obj.ETag)), `"`),
			Readable:     IsAllowedTextKey(key),
		})
	}
	if parsed.IsTruncated {
		next := strVal(parsed.NextMarker)
		if next == "" {
			next = lastKey
		}
		if next == "" || (marker != "" && next <= marker) {
			return ListPageResult{}, fmt.Errorf("oss list pagination failed: stalled or regressed marker %q (prev %q)", next, marker)
		}
		out.NextMarker = next
	}
	return out, nil
}

// List lists objects using OSS ListObjects (GET /?prefix=...&delimiter=...&marker=...&max-keys=...).
func (c *Client) List(ctx context.Context, opts ListOptions) (ListResult, error) {
	prefix, err := c.normalizeAndCheckPrefix(opts.Prefix, true)
	if err != nil {
		return ListResult{}, err
	}
	maxItems := opts.MaxItems
	if maxItems <= 0 {
		maxItems = 5000
	}

	res := ListResult{
		Bucket:    c.bucket,
		Prefix:    prefix,
		Recursive: opts.Recursive,
		Dirs:      make([]string, 0),
		Objects:   make([]ObjectMeta, 0),
	}
	dirSeen := make(map[string]struct{})
	marker := ""

	for page := 0; page < maxListPages; page++ {
		remaining := maxItems - len(res.Objects)
		if remaining <= 0 {
			res.Truncated = true
			break
		}
		maxKeys := defaultListMaxKeys
		if remaining < maxKeys {
			maxKeys = remaining
		}
		req := &oss.ListObjectsRequest{
			Bucket:  strPtr(c.bucket),
			MaxKeys: int32(maxKeys),
		}
		if prefix != "" {
			req.Prefix = strPtr(prefix)
		}
		if !opts.Recursive {
			req.Delimiter = strPtr("/")
		}
		if marker != "" {
			req.Marker = strPtr(marker)
		}

		parsed, err := c.sdk.ListObjects(ctx, req)
		if err != nil {
			return ListResult{}, c.opError("list", "", err)
		}
		for _, cp := range parsed.CommonPrefixes {
			p := strVal(cp.Prefix)
			if !c.listKeyAllowed(p, prefix) {
				continue
			}
			if _, ok := dirSeen[p]; !ok {
				dirSeen[p] = struct{}{}
				res.Dirs = append(res.Dirs, p)
			}
		}
		lastKey := ""
		hitCap := false
		for i, obj := range parsed.Contents {
			key := strVal(obj.Key)
			lastKey = key
			if !c.listKeyAllowed(key, prefix) {
				continue
			}
			// Skip zero-byte folder placeholder entries ending with '/' when listing files.
			if strings.HasSuffix(key, "/") && obj.Size == 0 {
				if opts.Recursive {
					continue
				}
				if key != prefix {
					if _, ok := dirSeen[key]; !ok {
						dirSeen[key] = struct{}{}
						res.Dirs = append(res.Dirs, key)
					}
				}
				continue
			}
			res.Objects = append(res.Objects, ObjectMeta{
				Key:          key,
				Size:         obj.Size,
				LastModified: timeVal(obj.LastModified),
				ETag:         strings.Trim(strings.TrimSpace(strVal(obj.ETag)), `"`),
				Readable:     IsAllowedTextKey(key),
			})
			if len(res.Objects) >= maxItems {
				res.Truncated = parsed.IsTruncated || (i+1 < len(parsed.Contents))
				hitCap = true
				break
			}
		}
		if hitCap {
			break
		}
		if !parsed.IsTruncated {
			res.Truncated = false
			break
		}
		nextMarker := strVal(parsed.NextMarker)
		if nextMarker == "" {
			nextMarker = lastKey
		}
		if nextMarker == "" || nextMarker == marker {
			res.Truncated = true
			break
		}
		marker = nextMarker
		res.Truncated = true
	}

	sort.Strings(res.Dirs)
	return res, nil
}

// Head returns metadata for a single object using HTTP HEAD.
func (c *Client) Head(ctx context.Context, rawKey string) (ObjectMeta, error) {
	key, err := c.normalizeAndCheckPrefix(rawKey, false)
	if err != nil {
		return ObjectMeta{}, err
	}
	resp, err := c.sdk.HeadObject(ctx, &oss.HeadObjectRequest{
		Bucket: strPtr(c.bucket),
		Key:    strPtr(key),
	})
	if err != nil {
		return ObjectMeta{}, c.opError("head", key, err)
	}
	return ObjectMeta{
		Key:          key,
		Size:         resp.ContentLength,
		LastModified: timeVal(resp.LastModified),
		ETag:         strings.Trim(strings.TrimSpace(strVal(resp.ETag)), `"`),
		Readable:     IsAllowedTextKey(key),
	}, nil
}

// GetRange reads at most `length` bytes starting at `offset` from an allowed text object.
func (c *Client) GetRange(ctx context.Context, rawKey string, offset, length int64) (RangeResult, error) {
	key, err := c.normalizeAndCheckPrefix(rawKey, false)
	if err != nil {
		return RangeResult{}, err
	}
	if !IsAllowedTextKey(key) {
		return RangeResult{}, ErrDisallowedExt
	}
	if offset < 0 || length <= 0 {
		return RangeResult{}, fmt.Errorf("invalid byte range offset=%d length=%d", offset, length)
	}

	end := offset + length - 1
	resp, err := c.sdk.GetObject(ctx, &oss.GetObjectRequest{
		Bucket: strPtr(c.bucket),
		Key:    strPtr(key),
		Range:  strPtr(fmt.Sprintf("bytes=%d-%d", offset, end)),
	})
	if err != nil {
		if svcErr := asServiceError(err); svcErr != nil && svcErr.StatusCode == http.StatusRequestedRangeNotSatisfiable {
			return RangeResult{
				Key:          key,
				Offset:       offset,
				Data:         []byte{},
				TotalSize:    parseTotalFromContentRange(svcErr.Headers.Get("Content-Range")),
				EOF:          true,
				ETag:         strings.Trim(strings.TrimSpace(svcErr.Headers.Get("ETag")), `"`),
				LastModified: parseHTTPTime(svcErr.Headers.Get("Last-Modified")),
			}, nil
		}
		return RangeResult{}, c.opError("get", key, err)
	}
	defer resp.Body.Close()

	data, err := io.ReadAll(io.LimitReader(resp.Body, length+1))
	if err != nil {
		return RangeResult{}, fmt.Errorf("oss get range read failed: %s", c.Redact(err.Error()))
	}

	var total int64 = -1
	eof := false
	if resp.StatusCode == http.StatusPartialContent {
		start, rEnd, parsedTotal := parseContentRange(strVal(resp.ContentRange))
		total = parsedTotal
		if len(data) > int(length) {
			data = data[:length]
		}
		if total >= 0 && start >= 0 && rEnd >= 0 {
			eof = (rEnd + 1) >= total
		} else if int64(len(data)) < length {
			eof = true
		}
	} else {
		// Server ignored Range header (returned full 200 OK).
		total = resp.ContentLength
		if total < 0 {
			total = int64(len(data))
		}
		if offset >= int64(len(data)) {
			data = []byte{}
			eof = true
		} else {
			slice := data[offset:]
			if int64(len(slice)) > length {
				data = slice[:length]
				eof = false
			} else {
				data = slice
				eof = true
			}
		}
	}

	return RangeResult{
		Key:          key,
		Offset:       offset,
		Data:         data,
		TotalSize:    total,
		EOF:          eof,
		ETag:         strings.Trim(strings.TrimSpace(strVal(resp.ETag)), `"`),
		LastModified: timeVal(resp.LastModified),
	}, nil
}

// OpenStream opens a streaming reader for an allowed text object, bounded to maxBytes.
func (c *Client) OpenStream(ctx context.Context, rawKey string, maxBytes int64) (StreamResult, error) {
	key, err := c.normalizeAndCheckPrefix(rawKey, false)
	if err != nil {
		return StreamResult{}, err
	}
	if !IsAllowedTextKey(key) {
		return StreamResult{}, ErrDisallowedExt
	}
	resp, err := c.sdk.GetObject(ctx, &oss.GetObjectRequest{
		Bucket: strPtr(c.bucket),
		Key:    strPtr(key),
	})
	if err != nil {
		return StreamResult{}, c.opError("get", key, err)
	}
	var reader io.Reader = resp.Body
	if maxBytes > 0 {
		reader = io.LimitReader(resp.Body, maxBytes)
	}
	return StreamResult{
		Key:          key,
		Body:         &limitedReadCloser{r: reader, c: resp.Body},
		TotalSize:    resp.ContentLength,
		ETag:         strings.Trim(strings.TrimSpace(strVal(resp.ETag)), `"`),
		LastModified: timeVal(resp.LastModified),
	}, nil
}

// ReadAllLimited reads an entire allowed text object in memory up to maxBytes.
// Returns an error if the object exceeds maxBytes.
func (c *Client) ReadAllLimited(ctx context.Context, rawKey string, maxBytes int64) (data []byte, meta ObjectMeta, err error) {
	if maxBytes <= 0 {
		maxBytes = 4 << 20
	}
	sr, err := c.OpenStream(ctx, rawKey, maxBytes+1)
	if err != nil {
		return nil, ObjectMeta{}, err
	}
	defer sr.Body.Close()
	buf, err := io.ReadAll(sr.Body)
	if err != nil {
		return nil, ObjectMeta{}, fmt.Errorf("oss read failed: %s", c.Redact(err.Error()))
	}
	if int64(len(buf)) > maxBytes {
		return nil, ObjectMeta{}, fmt.Errorf("object exceeds %d byte limit", maxBytes)
	}
	size := sr.TotalSize
	if size < 0 {
		size = int64(len(buf))
	}
	return buf, ObjectMeta{
		Key:          sr.Key,
		Size:         size,
		LastModified: sr.LastModified,
		ETag:         sr.ETag,
		Readable:     true,
	}, nil
}

func asServiceError(err error) *oss.ServiceError {
	var svcErr *oss.ServiceError
	if errors.As(err, &svcErr) {
		return svcErr
	}
	return nil
}

// opError preserves the historical error string shape
// (`oss <op> "<key>" HTTP <code>: <Code: Message>`) on top of SDK errors,
// with credentials redacted.
func (c *Client) opError(op, key string, err error) error {
	if svcErr := asServiceError(err); svcErr != nil && svcErr.StatusCode != 0 {
		detail := strings.TrimSpace(svcErr.Code + ": " + svcErr.Message)
		if svcErr.Code == "BadErrorResponse" {
			// SDK artifact when the error body is empty/unparseable
			// (always the case for HEAD); the old client reported
			// just the HTTP status then.
			detail = ""
		}
		detail = strings.Trim(detail, ": ")
		detail = c.Redact(detail)
		if key != "" {
			if detail != "" {
				return fmt.Errorf("oss %s %q HTTP %d: %s", op, key, svcErr.StatusCode, detail)
			}
			return fmt.Errorf("oss %s %q HTTP %d", op, key, svcErr.StatusCode)
		}
		if detail != "" {
			return fmt.Errorf("oss %s HTTP %d: %s", op, svcErr.StatusCode, detail)
		}
		return fmt.Errorf("oss %s HTTP %d", op, svcErr.StatusCode)
	}
	return fmt.Errorf("oss %s failed: %s", op, c.Redact(err.Error()))
}

type limitedReadCloser struct {
	r io.Reader
	c io.Closer
}

func (l *limitedReadCloser) Read(p []byte) (int, error) { return l.r.Read(p) }
func (l *limitedReadCloser) Close() error               { return l.c.Close() }

func isLoopbackOrIP(hostname string) bool {
	lh := strings.ToLower(hostname)
	if lh == "localhost" {
		return true
	}
	ip := net.ParseIP(hostname)
	return ip != nil
}

func parseHTTPTime(s string) time.Time {
	s = strings.TrimSpace(s)
	if s == "" {
		return time.Time{}
	}
	t, err := http.ParseTime(s)
	if err != nil {
		return time.Time{}
	}
	return t
}

func parseContentRange(header string) (start, end, total int64) {
	start, end, total = -1, -1, -1
	h := strings.TrimSpace(header)
	if !strings.HasPrefix(strings.ToLower(h), "bytes ") {
		return
	}
	spec := strings.TrimSpace(h[6:])
	slash := strings.IndexByte(spec, '/')
	if slash < 0 {
		return
	}
	rangePart := spec[:slash]
	totalPart := spec[slash+1:]
	if totalPart != "*" {
		if v, err := strconv.ParseInt(totalPart, 10, 64); err == nil {
			total = v
		}
	}
	if dash := strings.IndexByte(rangePart, '-'); dash >= 0 {
		if v, err := strconv.ParseInt(rangePart[:dash], 10, 64); err == nil {
			start = v
		}
		if v, err := strconv.ParseInt(rangePart[dash+1:], 10, 64); err == nil {
			end = v
		}
	}
	return
}

func parseTotalFromContentRange(header string) int64 {
	_, _, total := parseContentRange(header)
	return total
}
