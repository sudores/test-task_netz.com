package main

import (
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"testing"
)

// The tests cover the behaviours the pipeline and the cluster depend on, rather
// than the business logic: the probes, the drain, the metric labels, the shape
// of the exposition the canary analysis parses, and the tenant binding on the
// one endpoint that moves money. If one of these breaks, a rollout breaks in a
// way that is hard to see from the outside -- which is exactly what a test is
// worth paying for.

// Every environment that runs this service in a cluster has IMAGE_DIGEST set by
// the GitOps overlay, so the tests run with a digest set too. They did not
// before, and that is the whole reason a counter line that no Prometheus parser
// accepts could pass CI: the one label that made it invalid was absent in the
// only place the output was ever checked.
const testDigest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"

// Both handlers are built by the functions main() uses, not by a copy of the
// route table here. A copied route table is how a routing test keeps passing
// after the routing it was meant to cover has moved -- and /metrics moving to
// its own listener is exactly that kind of move.
func newTestServer(t *testing.T) (*server, http.Handler, http.Handler) {
	t.Helper()

	app := &server{
		log:     discardLogger(),
		metrics: newMetrics(testDigest),
		tenants: newTenancy(discardLogger()),
	}
	app.ready.Store(true)

	return app, app.instrument(app.publicRoutes()), app.instrument(app.adminRoutes())
}

func TestHealthzIs200(t *testing.T) {
	_, public, _ := newTestServer(t)

	rec := httptest.NewRecorder()
	public.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))

	if rec.Code != http.StatusOK {
		t.Fatalf("GET /healthz = %d, want 200", rec.Code)
	}
}

// Liveness must stay 200 while draining. If it did not, the kubelet would kill
// a pod that is deliberately shedding traffic, and an ordinary rollout would
// produce restart events that look like a crash loop.
func TestDrainFailsReadinessButNotLiveness(t *testing.T) {
	app, public, _ := newTestServer(t)
	app.ready.Store(false)

	ready := httptest.NewRecorder()
	public.ServeHTTP(ready, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if ready.Code != http.StatusServiceUnavailable {
		t.Fatalf("draining GET /readyz = %d, want 503", ready.Code)
	}

	live := httptest.NewRecorder()
	public.ServeHTTP(live, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if live.Code != http.StatusOK {
		t.Fatalf("draining GET /healthz = %d, want 200", live.Code)
	}
}

func TestCheckoutValidates(t *testing.T) {
	_, public, _ := newTestServer(t)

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

		// len(currency) != 3 counted bytes, so both of these used to be
		// accepted: a lower-case code, and a single three-byte rune.
		{"lower case currency", `{"merchant_id":"m-1","amount_cents":1250,"currency":"eur"}`, http.StatusUnprocessableEntity},
		{"three-byte currency", `{"merchant_id":"m-1","amount_cents":1250,"currency":"€"}`, http.StatusUnprocessableEntity},

		// A merchant id is echoed back and logged, so its length is bounded.
		{"merchant id too long", fmt.Sprintf(`{"merchant_id":%q,"amount_cents":1250,"currency":"EUR"}`, strings.Repeat("m", merchantIDMaxLen+1)), http.StatusUnprocessableEntity},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			public.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/checkout", strings.NewReader(tc.body)))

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

// An amount is an int64 of cents, which reaches 92 quadrillion. Every value
// below is one a caller has actually sent to a payments API at some point: the
// sentinel maximum, the off-by-one above the ceiling, the overflow, and the
// fraction from a float that was rounded on the way out.
func TestCheckoutBoundsTheAmount(t *testing.T) {
	_, public, _ := newTestServer(t)

	for _, tc := range []struct {
		name string
		body string
		want int
	}{
		{"one cent", `{"merchant_id":"m-1","amount_cents":1,"currency":"EUR"}`, http.StatusCreated},
		{"at the ceiling", fmt.Sprintf(`{"merchant_id":"m-1","amount_cents":%d,"currency":"EUR"}`, amountCentsMax), http.StatusCreated},
		{"over the ceiling", fmt.Sprintf(`{"merchant_id":"m-1","amount_cents":%d,"currency":"EUR"}`, amountCentsMax+1), http.StatusUnprocessableEntity},
		{"int64 max", `{"merchant_id":"m-1","amount_cents":9223372036854775807,"currency":"EUR"}`, http.StatusUnprocessableEntity},
		{"negative", `{"merchant_id":"m-1","amount_cents":-1,"currency":"EUR"}`, http.StatusUnprocessableEntity},
		{"zero", `{"merchant_id":"m-1","amount_cents":0,"currency":"EUR"}`, http.StatusUnprocessableEntity},

		// Both of these fail to decode into an int64 at all, which is a 400
		// rather than a 422: the body is malformed for this schema, not merely
		// unacceptable.
		{"overflows int64", `{"merchant_id":"m-1","amount_cents":9223372036854775808,"currency":"EUR"}`, http.StatusBadRequest},
		{"fractional cents", `{"merchant_id":"m-1","amount_cents":12.5,"currency":"EUR"}`, http.StatusBadRequest},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			public.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/checkout", strings.NewReader(tc.body)))

			if rec.Code != tc.want {
				t.Fatalf("POST /api/checkout with %s = %d, want %d", tc.name, rec.Code, tc.want)
			}
		})
	}
}

// The binding between the host a request arrived on and the merchant it claims
// to be. What it protects against is one merchant -- or one merchant's broken
// integration -- acting for another through the edge. What it is not is
// authentication: r.Host is chosen by whoever can reach the origin, which is
// why main.go states the trust assumption next to the check rather than in a
// commit message.
func TestCheckoutBindsMerchantIDToTheHost(t *testing.T) {
	// Deliberately messy configuration: mixed case, a port, and whitespace
	// around the separator. All three arrive in the wild and all three are
	// bypasses if the host is not normalised before it is compared.
	t.Setenv("TENANT_HOSTS", "checkout.merchant-one.example=merchant-one, CHECKOUT.Merchant-Two.example:443 = merchant-two")
	t.Setenv("SHARED_HOSTS", "api.zenith-ai.example,origin-api.zenith-ai.example")

	_, public, _ := newTestServer(t)

	for _, tc := range []struct {
		name     string
		host     string
		merchant string
		want     int
	}{
		{"own hostname, own id", "checkout.merchant-one.example", "merchant-one", http.StatusCreated},
		{"own hostname, someone else's id", "checkout.merchant-one.example", "merchant-two", http.StatusForbidden},
		{"second tenant, own id", "checkout.merchant-two.example", "merchant-two", http.StatusCreated},
		{"host is normalised before comparing", "CHECKOUT.Merchant-One.EXAMPLE.:443", "merchant-one", http.StatusCreated},
		{"unknown host", "attacker.example", "merchant-one", http.StatusForbidden},

		// The shared hostnames serve every merchant, so they carry no tenant
		// identity and nothing can be bound to them. This case asserts the
		// documented gap rather than hiding it: it is where request
		// authentication belongs, and there is none.
		{"shared hostname is not bound", "api.zenith-ai.example", "merchant-two", http.StatusCreated},
		{"saas fallback origin is not bound", "origin-api.zenith-ai.example", "merchant-one", http.StatusCreated},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := fmt.Sprintf(`{"merchant_id":%q,"amount_cents":1250,"currency":"EUR"}`, tc.merchant)
			req := httptest.NewRequest(http.MethodPost, "/api/checkout", strings.NewReader(body))
			// Set directly rather than through the URL: the Host header is the
			// input under test, and url.Parse is allowed to tidy a URL's host.
			req.Host = tc.host

			rec := httptest.NewRecorder()
			public.ServeHTTP(rec, req)

			if rec.Code != tc.want {
				t.Fatalf("POST /api/checkout as %q on host %q = %d, want %d", tc.merchant, tc.host, rec.Code, tc.want)
			}
		})
	}
}

// Unconfigured means unenforced, and that is a decision rather than an
// accident: a local run and the DAST job have no edge in front of them and no
// merchant hostnames to map. The cost is that an overlay which forgets
// TENANT_HOSTS silently accepts any merchant_id, which is why main() warns
// about it at startup. This test pins the behaviour so the warning and the
// behaviour cannot drift apart.
func TestCheckoutWithoutTenantConfigAcceptsAnyMerchant(t *testing.T) {
	_, public, _ := newTestServer(t)

	req := httptest.NewRequest(http.MethodPost, "/api/checkout", strings.NewReader(`{"merchant_id":"anyone","amount_cents":1,"currency":"EUR"}`))
	req.Host = "whatever.example"

	rec := httptest.NewRecorder()
	public.ServeHTTP(rec, req)

	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /api/checkout with no tenant config = %d, want 201", rec.Code)
	}
}

// The metric label must be the matched route, never the request path. This test
// exists because the failure it guards against -- unbounded label cardinality --
// does not show up in staging and does show up as a metrics backend falling
// over in production.
func TestMetricsLabelsUseRoutePatternNotPath(t *testing.T) {
	_, public, admin := newTestServer(t)

	for _, path := range []string{"/nope/one", "/nope/two", "/nope/three"} {
		rec := httptest.NewRecorder()
		public.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
	}

	rec := httptest.NewRecorder()
	admin.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))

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

// Prometheus' text exposition format, as a parser sees it rather than as a grep
// sees it:
//
//	metric_name [ "{" label_name "=" quoted_value { "," ... } "}" ] value
//
// Grepping for the metric name is what let the broken counter through: the
// digest label was emitted after the closing brace, the name still matched, and
// every environment with IMAGE_DIGEST set therefore exported a line the backend
// dropped. The series the canary analysis and both burn-rate alerts query did
// not exist.
var expositionLine = regexp.MustCompile(`^[a-zA-Z_:][a-zA-Z0-9_:]*` +
	`(?:\{[a-zA-Z_][a-zA-Z0-9_]*="(?:[^"\\]|\\.)*"` +
	`(?:,[a-zA-Z_][a-zA-Z0-9_]*="(?:[^"\\]|\\.)*")*\})?` +
	`[ \t]+[+-]?(?:[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|Inf|NaN)$`)

func TestMetricsExpositionIsParseable(t *testing.T) {
	_, public, admin := newTestServer(t)

	// One request of each shape the route table can produce: a probe, the
	// business endpoint, and something unmatched. Those are the three label
	// combinations the render has to get right, and the histogram needs at
	// least one observation to emit a single bucket line.
	public.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/healthz", nil))
	public.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/api/checkout", strings.NewReader(`{"merchant_id":"m-1","amount_cents":1250,"currency":"EUR"}`)))
	public.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/nope", nil))

	rec := httptest.NewRecorder()
	admin.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /metrics = %d, want 200", rec.Code)
	}

	// The check above has to be strict enough to reject the bug it was written
	// for. Asserted here, against the exact line the service used to emit, so
	// that loosening the pattern fails the test that depends on it.
	const brokenLine = `http_requests_total{route="GET /metrics",status="2xx"},digest="sha256:deadbeef" 1`
	if expositionLine.MatchString(brokenLine) {
		t.Fatalf("the exposition pattern accepts the label-outside-the-braces bug, so it would not have caught it")
	}

	body := rec.Body.String()
	samples, counterWithDigest := 0, 0

	for _, line := range strings.Split(strings.TrimRight(body, "\n"), "\n") {
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		samples++

		if !expositionLine.MatchString(line) {
			t.Errorf("not valid Prometheus exposition:\n%s", line)
			continue
		}
		if strings.HasPrefix(line, "http_requests_total{") && strings.Contains(line, `,digest="`+testDigest+`"}`) {
			counterWithDigest++
		}
	}

	if samples == 0 {
		t.Fatalf("no series at all in:\n%s", body)
	}
	if counterWithDigest == 0 {
		t.Errorf("no http_requests_total series carries the digest label inside its braces:\n%s", body)
	}
	if strings.Contains(body, `},digest=`) {
		t.Errorf("the digest label is outside the braces again:\n%s", body)
	}
}

// The contract of the fragment, on its own, because the comma is the part that
// is easy to lose in a refactor and expensive to lose in production.
func TestDigestLabelIsAFragmentForInsideTheBraces(t *testing.T) {
	if got := digestLabel(""); got != "" {
		t.Errorf("digestLabel(\"\") = %q, want the empty string so a local build emits no label", got)
	}

	got := digestLabel(testDigest)
	if want := `,digest="` + testDigest + `"`; got != want {
		t.Fatalf("digestLabel(%q) = %q, want %q", testDigest, got, want)
	}
	if !strings.HasPrefix(got, ",") || strings.ContainsAny(got, "{}") {
		t.Fatalf("digestLabel must return a leading-comma fragment with no braces, got %q", got)
	}
}

// /metrics is not on the listener the Ingress exposes. It names the running
// image digest and the whole route table, which is reconnaissance for anyone
// outside and of no use to a merchant.
func TestMetricsIsNotOnThePublicListener(t *testing.T) {
	_, public, _ := newTestServer(t)

	rec := httptest.NewRecorder()
	public.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))

	if rec.Code != http.StatusNotFound {
		t.Fatalf("GET /metrics on the public listener = %d, want 404", rec.Code)
	}
	if strings.Contains(rec.Body.String(), "http_requests_total") {
		t.Fatalf("the public listener served the metrics body:\n%s", rec.Body.String())
	}
}

// /version stays public on purpose -- the promotion gate reads it from a GitHub
// runner over the real hostname, which is what keeps cluster credentials out of
// CI. This test is the reminder that the decision was made, and the place to
// change when it is revisited.
func TestVersionStaysOnThePublicListener(t *testing.T) {
	_, public, _ := newTestServer(t)

	rec := httptest.NewRecorder()
	public.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/version", nil))

	if rec.Code != http.StatusOK {
		t.Fatalf("GET /version = %d, want 200", rec.Code)
	}

	var body map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("/version is not JSON: %v", err)
	}
	if _, ok := body["digest"]; !ok {
		t.Fatalf("/version has no digest field; scripts/healthgate.sh would never match: %v", body)
	}
	if _, ok := body["revision"]; !ok {
		t.Fatalf("/version has no revision field: %v", body)
	}
}

// The P95 objective is 300 ms, so a bucket boundary must exist at exactly
// 0.3 -- otherwise the SLO is measured against an interpolation between
// neighbouring buckets and the number on the dashboard is not the number in the
// objective.
func TestHistogramHasABucketAtTheObjective(t *testing.T) {
	m := newMetrics("")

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
// A panicking handler must still produce a 5xx observation.
//
// Before the observation moved into a defer, a panic unwound past it: net/http
// recovers at the connection level, so the request produced no counter, no
// latency sample and no 5xx. Every SLO rule, the canary analysis and the
// error-budget alerts were blind to the one failure an availability SLI must
// never miss -- the one where the process broke.
func TestPanicIsObservedAsA5xx(t *testing.T) {
	app := &server{
		log:     discardLogger(),
		metrics: newMetrics(testDigest),
		tenants: newTenancy(discardLogger()),
	}
	app.ready.Store(true)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /boom", func(http.ResponseWriter, *http.Request) {
		panic("deliberate")
	})

	handler := app.instrument(mux)

	// instrument recovers rather than re-panicking, so this call returns
	// normally. That is the deliberate choice: letting the panic reach
	// net/http drops the connection, and a client posting a payment then sees
	// a transport error instead of a 500 it can decide what to do about -- and
	// the ALB turns it into a 502 that carries no route label. The guard in
	// the recorder is what stops a 500 being written over a response the
	// handler had already begun.
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/boom", nil))

	if rec.Code != http.StatusInternalServerError {
		t.Errorf("panicking handler wrote status %d, want %d", rec.Code, http.StatusInternalServerError)
	}

	metrics := httptest.NewRecorder()
	admin := app.instrument(app.adminRoutes())
	admin.ServeHTTP(metrics, httptest.NewRequest(http.MethodGet, "/metrics", nil))

	body := metrics.Body.String()
	want := `route="GET /boom",status="5xx"`
	if !strings.Contains(body, want) {
		t.Fatalf("panic produced no 5xx observation; wanted a series containing %s\ngot:\n%s", want, body)
	}
}

func TestSecurityHeadersOnEveryResponse(t *testing.T) {
	_, public, admin := newTestServer(t)

	want := map[string]string{
		"X-Content-Type-Options":  "nosniff",
		"X-Frame-Options":         "DENY",
		"Referrer-Policy":         "no-referrer",
		"Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
		"Cache-Control":           "no-store",
	}

	// Both listeners, including the 404 on each: a missing header on an error
	// response is the usual way this regresses, and the scrape listener is
	// wrapped by the same middleware precisely so it cannot drift.
	for _, tc := range []struct {
		handler http.Handler
		path    string
	}{
		{public, "/healthz"},
		{public, "/readyz"},
		{public, "/version"},
		{public, "/nope"},
		{admin, "/metrics"},
		{admin, "/nope"},
	} {
		rec := httptest.NewRecorder()
		tc.handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, tc.path, nil))

		for header, value := range want {
			if got := rec.Header().Get(header); got != value {
				t.Errorf("GET %s: %s = %q, want %q", tc.path, header, got, value)
			}
		}
	}
}
