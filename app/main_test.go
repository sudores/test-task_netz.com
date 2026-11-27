package main

import (
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// The tests cover the three behaviours the pipeline and the cluster depend on,
// rather than the business logic: the probes, the drain, and the metric labels.
// If one of these breaks, a rollout breaks in a way that is hard to see from
// the outside -- which is exactly what a test is worth paying for.

func newTestServer(t *testing.T) (*server, http.Handler) {
	t.Helper()

	app := &server{log: discardLogger(), metrics: newMetrics()}
	app.ready.Store(true)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		if !app.ready.Load() {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
	})
	mux.HandleFunc("GET /metrics", app.metrics.serve)
	mux.HandleFunc("POST /api/checkout", app.checkout)

	return app, app.instrument(mux)
}

func TestHealthzIs200(t *testing.T) {
	_, h := newTestServer(t)

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))

	if rec.Code != http.StatusOK {
		t.Fatalf("GET /healthz = %d, want 200", rec.Code)
	}
}

// Liveness must stay 200 while draining. If it did not, the kubelet would kill
// a pod that is deliberately shedding traffic, and an ordinary rollout would
// produce restart events that look like a crash loop.
func TestDrainFailsReadinessButNotLiveness(t *testing.T) {
	app, h := newTestServer(t)
	app.ready.Store(false)

	ready := httptest.NewRecorder()
	h.ServeHTTP(ready, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if ready.Code != http.StatusServiceUnavailable {
		t.Fatalf("draining GET /readyz = %d, want 503", ready.Code)
	}

	live := httptest.NewRecorder()
	h.ServeHTTP(live, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if live.Code != http.StatusOK {
		t.Fatalf("draining GET /healthz = %d, want 200", live.Code)
	}
}

func TestCheckoutValidates(t *testing.T) {
	_, h := newTestServer(t)

	for _, tc := range []struct {
		name string
		body string
		want int
	}{
		{"accepted", `{"merchant_id":"m-1","amount_cents":1250,"currency":"EUR"}`, http.StatusCreated},
		{"malformed", `{`, http.StatusBadRequest},
		{"no merchant", `{"amount_cents":1250,"currency":"EUR"}`, http.StatusUnprocessableEntity},
		{"zero amount", `{"merchant_id":"m-1","amount_cents":0,"currency":"EUR"}`, http.StatusUnprocessableEntity},
		{"bad currency", `{"merchant_id":"m-1","amount_cents":1250,"currency":"EURO"}`, http.StatusUnprocessableEntity},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/checkout", strings.NewReader(tc.body)))

			if rec.Code != tc.want {
				t.Fatalf("POST /api/checkout = %d, want %d", rec.Code, tc.want)
			}

			if tc.want == http.StatusCreated {
				var body map[string]any
				if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
					t.Fatalf("response is not JSON: %v", err)
				}
				if body["status"] != "accepted" {
					t.Fatalf("status = %v, want accepted", body["status"])
				}
			}
		})
	}
}

// The metric label must be the matched route, never the request path. This test
// exists because the failure it guards against -- unbounded label cardinality --
// does not show up in staging and does show up as a metrics backend falling
// over in production.
func TestMetricsLabelsUseRoutePatternNotPath(t *testing.T) {
	_, h := newTestServer(t)

	for _, path := range []string{"/nope/one", "/nope/two", "/nope/three"} {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
	}

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))

	body := rec.Body.String()
	for _, path := range []string{"/nope/one", "/nope/two", "/nope/three"} {
		if strings.Contains(body, path) {
			t.Fatalf("metrics output contains the request path %q", path)
		}
	}
	if !strings.Contains(body, `route="unmatched"`) {
		t.Fatalf("unmatched requests are not collapsed into one series:\n%s", body)
	}
}

// The P95 objective is 300 ms, so a bucket boundary must exist at exactly
// 0.3 -- otherwise the SLO is measured against an interpolation between
// neighbouring buckets and the number on the dashboard is not the number in the
// objective.
func TestHistogramHasABucketAtTheObjective(t *testing.T) {
	m := newMetrics()

	found := false
	for _, b := range m.buckets {
		if b == 0.3 {
			found = true
		}
	}
	if !found {
		t.Fatalf("no 0.3s bucket in %v; the P95 <= 300ms SLO cannot be measured exactly", m.buckets)
	}
}

// The tests have no interest in log output, and a test that prints JSON logs
// hides the one line that matters when it fails.
func discardLogger() *slog.Logger {
	return slog.New(slog.NewJSONHandler(io.Discard, nil))
}

// The DAST job checks these from outside; this checks them from inside, which
// is cheaper and names the expectation in one place. Both exist on purpose: the
// unit test says what the service intends, the scanner says what the network
// actually sees.
func TestSecurityHeadersOnEveryResponse(t *testing.T) {
	_, h := newTestServer(t)

	want := map[string]string{
		"X-Content-Type-Options":  "nosniff",
		"X-Frame-Options":         "DENY",
		"Referrer-Policy":         "no-referrer",
		"Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
		"Cache-Control":           "no-store",
	}

	for _, path := range []string{"/healthz", "/readyz", "/metrics", "/nope"} {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))

		for header, value := range want {
			if got := rec.Header().Get(header); got != value {
				t.Errorf("GET %s: %s = %q, want %q", path, header, got, value)
			}
		}
	}
}
