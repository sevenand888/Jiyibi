package ossclient

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestDeploymentBucketValidation(t *testing.T) {
	for _, bad := range []string{"", "../other", "Uppercase", "bad_name", "a"} {
		_, err := New(Options{
			Endpoint:        "https://oss-cn-shanghai.aliyuncs.com",
			Bucket:          bad,
			AccessKeyID:     "dummy-ak",
			AccessKeySecret: "dummy-sk",
		})
		if !errors.Is(err, ErrForbiddenBucket) {
			t.Fatalf("bucket %q: got err=%v, want ErrForbiddenBucket", bad, err)
		}
	}
	c, err := New(Options{
		Endpoint:        "https://example-imports.oss-cn-shanghai.aliyuncs.com/",
		Bucket:          "example-imports",
		AccessKeyID:     "dummy-ak",
		AccessKeySecret: "dummy-sk",
	})
	if err != nil {
		t.Fatalf("valid client init failed: %v", err)
	}
	if c.endpointHost != "oss-cn-shanghai.aliyuncs.com" || c.pathStyle {
		t.Fatalf("unexpected endpoint normalization: host=%q pathStyle=%v", c.endpointHost, c.pathStyle)
	}
}

func TestPrefixUsesDirectoryBoundary(t *testing.T) {
	c, err := New(Options{
		Endpoint: "https://oss-cn-shanghai.aliyuncs.com", Bucket: "synthetic-imports",
		Prefix: "materials", AccessKeyID: "synthetic-id", AccessKeySecret: "synthetic-secret",
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.normalizeAndCheckPrefix("materials-other/private.txt", false); !errors.Is(err, ErrOutOfPrefix) {
		t.Fatalf("adjacent prefix must be rejected: %v", err)
	}
	if _, err := c.normalizeAndCheckPrefix("materials/note.txt", false); err != nil {
		t.Fatalf("child of configured directory must be allowed: %v", err)
	}
}

func TestListConfinesSDKRequestAndReturnedMetadataToDeploymentDirectory(t *testing.T) {
	// The real SDK receives a deliberately overbroad OSS XML response. Neither
	// CommonPrefixes nor Contents may expose adjacent directories or objects.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("prefix") != "materials/" {
			t.Errorf("SDK list prefix = %q, want canonical directory", r.URL.Query().Get("prefix"))
		}
		w.Header().Set("Content-Type", "application/xml")
		_, _ = w.Write([]byte(`<ListBucketResult>
<IsTruncated>false</IsTruncated>
<CommonPrefixes><Prefix>materials/sub/</Prefix></CommonPrefixes>
<CommonPrefixes><Prefix>materials-other/private/</Prefix></CommonPrefixes>
<CommonPrefixes><Prefix>materials/../private/</Prefix></CommonPrefixes>
<Contents><Key>materials/note.txt</Key><Size>4</Size></Contents>
<Contents><Key>materials-other/private.txt</Key><Size>99</Size></Contents>
<Contents><Key>materials-other/</Key><Size>0</Size></Contents>
<Contents><Key>materials/../private.txt</Key><Size>88</Size></Contents>
<Contents><Key>materials</Key><Size>77</Size></Contents>
</ListBucketResult>`))
	}))
	defer srv.Close()
	for _, configured := range []string{"materials", "materials/", "materials///"} {
		c, err := New(Options{
			Endpoint: srv.URL, Bucket: "synthetic-imports", Prefix: configured,
			AccessKeyID: "synthetic-id", AccessKeySecret: "synthetic-secret",
		})
		if err != nil {
			t.Fatal(err)
		}
		if c.Prefix() != "materials/" {
			t.Fatalf("deployment prefix = %q", c.Prefix())
		}
		for _, requested := range []string{"", "materials", "materials/"} {
			for _, recursive := range []bool{false, true} {
				result, err := c.List(context.Background(), ListOptions{Prefix: requested, Recursive: recursive})
				if err != nil {
					t.Fatal(err)
				}
				if result.Prefix != "materials/" || result.Bucket != "synthetic-imports" {
					t.Fatalf("unexpected list scope: %+v", result)
				}
				if len(result.Objects) != 1 || result.Objects[0].Key != "materials/note.txt" {
					t.Fatalf("out-of-scope object metadata returned: %+v", result.Objects)
				}
				if len(result.Dirs) != 1 || result.Dirs[0] != "materials/sub/" {
					t.Fatalf("out-of-scope directory metadata returned: %v", result.Dirs)
				}
			}
		}
	}
}

func TestListAndRangeWithSDKAndChineseKey(t *testing.T) {
	const (
		ak     = "TESTAKID12345"
		sk     = "TESTSECRET67890"
		bucket = "example-imports"
		key    = "饭耳/记录/2026/12/21/饭耳总结.json"
		body   = `{"summary":"今天聊了架构和睡眠","note":"测试中文分段读取"}`
	)

	var listCalls int
	// The official SDK signs with V4; assert the credential scope carries
	// our access key and the derived region, and the secret never travels.
	verifySig := func(r *http.Request, _ string) error {
		auth := r.Header.Get("Authorization")
		if !strings.HasPrefix(auth, "OSS4-HMAC-SHA256 Credential="+ak+"/") {
			return fmt.Errorf("bad V4 auth header: %q", auth)
		}
		if !strings.Contains(auth, "/cn-shanghai/oss/aliyun_v4_request") {
			return fmt.Errorf("auth header missing region scope: %q", auth)
		}
		if strings.Contains(auth, sk) {
			return fmt.Errorf("auth header leaked secret")
		}
		return nil
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			t.Errorf("unexpected non-readonly method: %s", r.Method)
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		if r.URL.Path == "/"+bucket+"/" {
			if err := verifySig(r, "/"+bucket+"/"); err != nil {
				t.Errorf("%v", err)
				w.WriteHeader(http.StatusForbidden)
				return
			}
			listCalls++
			w.Header().Set("Content-Type", "application/xml")
			if r.URL.Query().Get("marker") == "" {
				_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult>
  <IsTruncated>true</IsTruncated>
  <NextMarker>` + key + `</NextMarker>
  <CommonPrefixes><Prefix>饭耳/记录/2026/12/</Prefix></CommonPrefixes>
  <Contents>
    <Key>` + key + `</Key>
    <LastModified>2026-12-21T06:00:00.000Z</LastModified>
    <ETag>"ETAG1"</ETag>
    <Size>70</Size>
  </Contents>
</ListBucketResult>`))
				return
			}
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult>
  <IsTruncated>false</IsTruncated>
  <Contents>
    <Key>饭耳/记录/2026/12/21/录音.m4a</Key>
    <LastModified>2026-12-21T06:01:00.000Z</LastModified>
    <ETag>"ETAG2"</ETag>
    <Size>12345</Size>
  </Contents>
</ListBucketResult>`))
			return
		}

		// Object GET/HEAD
		gotKey := strings.TrimPrefix(r.URL.Path, "/"+bucket+"/")
		if gotKey != key {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if err := verifySig(r, "/"+bucket+"/"+key); err != nil {
			t.Errorf("%v", err)
			w.WriteHeader(http.StatusForbidden)
			return
		}
		raw := []byte(body)
		w.Header().Set("ETag", `"ETAG1"`)
		w.Header().Set("Last-Modified", "Mon, 21 Dec 2026 06:00:00 GMT")
		if rng := r.Header.Get("Range"); strings.HasPrefix(rng, "bytes=") {
			var start, end int
			_, _ = fmt.Sscanf(rng, "bytes=%d-%d", &start, &end)
			if start >= len(raw) {
				w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", len(raw)))
				w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
				return
			}
			if end >= len(raw) {
				end = len(raw) - 1
			}
			w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, len(raw)))
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write(raw[start : end+1])
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(raw)
	}))
	defer srv.Close()

	c, err := New(Options{
		Endpoint:        srv.URL,
		Bucket:          bucket,
		AccessKeyID:     ak,
		AccessKeySecret: sk,
	})
	if err != nil {
		t.Fatalf("new client: %v", err)
	}

	ctx := context.Background()
	listed, err := c.List(ctx, ListOptions{Prefix: "饭耳/记录/", Recursive: false})
	if err != nil {
		t.Fatalf("list failed: %v", err)
	}
	if listCalls != 2 || len(listed.Dirs) != 1 || len(listed.Objects) != 2 {
		t.Fatalf("unexpected list result: calls=%d %+v", listCalls, listed)
	}
	if !listed.Objects[0].Readable || listed.Objects[1].Readable {
		t.Fatalf("unexpected readable flags: %+v", listed.Objects)
	}
	if listed.Objects[0].ETag != "ETAG1" {
		t.Fatalf("etag quotes not trimmed: %q", listed.Objects[0].ETag)
	}

	// Range read
	rr, err := c.GetRange(ctx, key, 0, 20)
	if err != nil {
		t.Fatalf("get range failed: %v", err)
	}
	if len(rr.Data) != 20 || rr.EOF || rr.TotalSize != int64(len(body)) {
		t.Fatalf("unexpected range result: len=%d eof=%v total=%d", len(rr.Data), rr.EOF, rr.TotalSize)
	}

	// Past EOF range returns empty + EOF
	eofRes, err := c.GetRange(ctx, key, 999, 100)
	if err != nil || !eofRes.EOF || len(eofRes.Data) != 0 {
		t.Fatalf("expected EOF on past-end range, got %+v err=%v", eofRes, err)
	}

	// Traversal and non-text blocked
	if _, err := c.GetRange(ctx, "../secret.json", 0, 10); !errors.Is(err, ErrInvalidKey) {
		t.Fatalf("expected ErrInvalidKey for traversal, got %v", err)
	}
	if _, err := c.GetRange(ctx, "饭耳/记录/2026/12/21/录音.m4a", 0, 10); !errors.Is(err, ErrDisallowedExt) {
		t.Fatalf("expected ErrDisallowedExt for m4a, got %v", err)
	}

	// Redact hides secrets
	redacted := c.Redact("bad auth ak=" + ak + " sk=" + sk)
	if strings.Contains(redacted, ak) || strings.Contains(redacted, sk) {
		t.Fatalf("redact leaked secret: %s", redacted)
	}
}

func TestRegionFromEndpointHost(t *testing.T) {
	cases := map[string]string{
		"oss-cn-shanghai.aliyuncs.com":          "cn-shanghai",
		"oss-cn-shanghai-internal.aliyuncs.com": "cn-shanghai",
		"oss-ap-southeast-1.aliyuncs.com":       "ap-southeast-1",
		"127.0.0.1":                             defaultRegion,
		"localhost":                             defaultRegion,
		"example.com":                           defaultRegion,
	}
	for host, want := range cases {
		if got := regionFromEndpointHost(host); got != want {
			t.Fatalf("regionFromEndpointHost(%q) = %q, want %q", host, got, want)
		}
	}
}

func TestServiceErrorFormatAndRedaction(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`<?xml version="1.0"?><Error><Code>AccessDenied</Code><Message>denied for TESTSECRET67890</Message></Error>`))
	}))
	defer srv.Close()
	c, err := New(Options{Endpoint: srv.URL, Bucket: "example-imports", AccessKeyID: "TESTAKID12345", AccessKeySecret: "TESTSECRET67890"})
	if err != nil {
		t.Fatalf("new client: %v", err)
	}
	_, err = c.Head(context.Background(), "饭耳/a.json")
	if err == nil {
		t.Fatalf("expected head error")
	}
	msg := err.Error()
	// HEAD responses carry no body, so no Code/Message detail is available;
	// the historical format is just op + key + HTTP status.
	if msg != `oss head "饭耳/a.json" HTTP 403` {
		t.Fatalf("unexpected error format: %s", msg)
	}
	if strings.Contains(msg, "TESTSECRET67890") || strings.Contains(msg, "TESTAKID12345") {
		t.Fatalf("error leaked credentials: %s", msg)
	}

	// GET-path errors carry the OSS Code/Message detail, still redacted.
	_, err = c.List(context.Background(), ListOptions{})
	if err == nil {
		t.Fatalf("expected list error")
	}
	msg = err.Error()
	if !strings.HasPrefix(msg, "oss list HTTP 403: AccessDenied: denied for [REDACTED]") {
		t.Fatalf("unexpected list error format: %s", msg)
	}
}

func TestPrefixSegmentConfinementAndListFiltering(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/xml")
		_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult>
  <IsTruncated>false</IsTruncated>
  <CommonPrefixes><Prefix>xiaoer/data/</Prefix></CommonPrefixes>
  <CommonPrefixes><Prefix>xiaoer/data-secret/</Prefix></CommonPrefixes>
  <Contents>
    <Key>xiaoer/data/ok.json</Key>
    <Size>12</Size>
    <ETag>"E1"</ETag>
  </Contents>
  <Contents>
    <Key>xiaoer/data-secret/leak.json</Key>
    <Size>12</Size>
    <ETag>"E2"</ETag>
  </Contents>
  <Contents>
    <Key>xiaoer/data/../escape.json</Key>
    <Size>12</Size>
    <ETag>"E3"</ETag>
  </Contents>
</ListBucketResult>`))
	}))
	defer srv.Close()

	c, err := New(Options{
		Endpoint:        srv.URL,
		Bucket:          "example-diary-bucket",
		Prefix:          "xiaoer/data",
		AccessKeyID:     "TESTAK",
		AccessKeySecret: "TESTSK",
	})
	if err != nil {
		t.Fatalf("new client: %v", err)
	}
	if c.Prefix() != "xiaoer/data/" {
		t.Fatalf("prefix not normalized with trailing slash: %q", c.Prefix())
	}

	ctx := context.Background()
	if _, err := c.Head(ctx, "xiaoer/data-secret/leak.json"); !errors.Is(err, ErrOutOfPrefix) {
		t.Fatalf("sibling prefix head allowed: %v", err)
	}
	if _, err := c.GetRange(ctx, "xiaoer/data-secret/leak.json", 0, 10); !errors.Is(err, ErrOutOfPrefix) {
		t.Fatalf("sibling prefix range allowed: %v", err)
	}
	if _, err := c.OpenStream(ctx, "xiaoer/data-secret/leak.json", 10); !errors.Is(err, ErrOutOfPrefix) {
		t.Fatalf("sibling prefix stream allowed: %v", err)
	}
	if _, err := c.List(ctx, ListOptions{Prefix: "xiaoer/data-secret"}); !errors.Is(err, ErrOutOfPrefix) {
		t.Fatalf("sibling prefix list allowed: %v", err)
	}

	listed, err := c.List(ctx, ListOptions{Prefix: "xiaoer/data"})
	if err != nil {
		t.Fatalf("exact base prefix list failed: %v", err)
	}
	if len(listed.Dirs) != 1 || listed.Dirs[0] != "xiaoer/data/" {
		t.Fatalf("unexpected filtered dirs: %+v", listed.Dirs)
	}
	if len(listed.Objects) != 1 || listed.Objects[0].Key != "xiaoer/data/ok.json" {
		t.Fatalf("unexpected filtered objects: %+v", listed.Objects)
	}

	sub, err := c.WithScope("xiaoer/data/reports")
	if err != nil {
		t.Fatalf("WithScope valid failed: %v", err)
	}
	if sub.Prefix() != "xiaoer/data/reports/" {
		t.Fatalf("unexpected scoped prefix: %q", sub.Prefix())
	}
	if _, err := c.WithScope("xiaoer/data-other"); !errors.Is(err, ErrOutOfPrefix) {
		t.Fatalf("WithScope sibling escape allowed: %v", err)
	}
	if _, err := c.WithScope("xiaoer/data/../escape"); err == nil {
		t.Fatalf("WithScope traversal allowed")
	}

	// 18-case segment boundary matrix covering listKeyAllowed across exact, child, sibling, traversal, and root prefixes.
	cases := []struct {
		key  string
		req  string
		want bool
	}{
		{"xiaoer/data/a.json", "xiaoer/data/", true},
		{"xiaoer/data/sub/a.json", "xiaoer/data/sub", true},
		{"xiaoer/data/sub/a.json", "xiaoer/data/sub/", true},
		{"xiaoer/data/sub-secret/a.json", "xiaoer/data/sub", false},
		{"xiaoer/data/sub2/a.json", "xiaoer/data/sub/", false},
		{"xiaoer/data-secret/a.json", "xiaoer/data", false},
		{"xiaoer/data-secret/a.json", "xiaoer/data/", false},
		{"xiaoer/data/../b.json", "xiaoer/data/", false},
		{"xiaoer/data/./b.json", "xiaoer/data/", false},
		{"xiaoer/data/a\\b.json", "xiaoer/data/", false},
		{"xiaoer/data/\x00a.json", "xiaoer/data/", false},
		{"other/a.json", "xiaoer/data/", false},
		{"", "xiaoer/data/", false},
		{"xiaoer/data/", "xiaoer/data/", true},
		{"xiaoer/data/sub/", "xiaoer/data/sub/", true},
		{"xiaoer/data/sub-x/", "xiaoer/data/sub", false},
		{"xiaoer/data/deep/nested/file.json", "xiaoer/data/deep", true},
		{"xiaoer/data/deepest/file.json", "xiaoer/data/deep", false},
	}
	for _, tc := range cases {
		if got := c.listKeyAllowed(tc.key, tc.req); got != tc.want {
			t.Fatalf("listKeyAllowed(%q, %q) = %v, want %v", tc.key, tc.req, got, tc.want)
		}
	}
}
