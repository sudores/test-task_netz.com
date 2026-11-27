// Zenith checkout service -- the demo workload the platform exists to carry.
//
// Three deliberate properties, all of which exist to serve the pipeline rather
// than the product:
//
//  1. The dependency graph is empty. Standard library only, so there is no
//     go.sum, nothing to resolve at build time, and no third-party code in an
//     artifact this platform signs and promises to have verified. The cost is
//     the metrics endpoint below, which is written by hand in Prometheus'
//     text exposition format instead of using client_golang.
//
//  2. It reports the digest it was built from. /version echoes the image
//     digest baked in at build time, which is what lets CI gate a promotion
//     on "the revision I just pushed is the one answering requests" without
//     holding any cluster credentials -- it asks the question from outside,
//     the same way a user would.
//
//  3. There are two listeners. The probes, /version and the one business
//     endpoint are on the port the Ingress exposes; /metrics is on a second
//     port it never points at. A scrape target that names the running image
//     digest and the whole route table is reconnaissance for anyone outside
//     and of no use to a merchant, and the in-cluster scraper can reach a pod
//     port directly without the Ingress being involved at all.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"math/rand/v2"
	"net"
	"net/http"
	"os"
	"os/signal"
	"runtime/debug"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// The source revision is baked in with -ldflags at build time. Empty in a
// local build, which is itself informative: an image that does not know which
// commit produced it did not come from the pipeline.
var buildRevision = ""

// The image digest is *injected by the manifest*, not baked in, because an
// image cannot contain its own digest -- adding it would change it. The GitOps
// overlay sets this environment variable to the same digest it pins the image
// to, which is what makes /version a real end-to-end check: it answers "the
// manifest I committed is the manifest running", not "the binary thinks it is
// the binary".
var buildDigest = os.Getenv("IMAGE_DIGEST")

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	app := &server{
		log:     log,
		metrics: newMetrics(buildDigest),
		tenants: newTenancy(log),
	}
	app.ready.Store(true)

	if !app.tenants.configured() {
		// With no host-to-merchant mapping there is nothing to bind a checkout
		// to, so every merchant_id is accepted -- the right default for a local
		// run and the wrong one in a cluster. One warn line at startup is the
		// cheapest way for "the overlay forgot TENANT_HOSTS" to be visible in
		// the pod's first log line rather than during an incident.
		log.Warn("tenant binding disabled: neither TENANT_HOSTS nor SHARED_HOSTS is set, so POST /api/checkout accepts any merchant_id")
	}

	public := &http.Server{
		Addr:    ":" + envOr("PORT", "8080"),
		Handler: app.instrument(app.publicRoutes()),

		// Unbounded header and body reads are how a single slow client holds a
		// goroutine open; these are the cheapest backstop there is.
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	// Same timeouts on the operational listener. It is only reachable from
	// inside the cluster, but "only reachable from inside the cluster" is a
	// property of a NetworkPolicy nobody has written yet, not of this process.
	admin := &http.Server{
		Addr:    ":" + envOr("METRICS_PORT", "9090"),
		Handler: app.instrument(app.adminRoutes()),

		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	// Drain on SIGTERM, which is what Kubernetes sends first.
	//
	// The sleep between "stop being ready" and "stop listening" is the part
	// people leave out, and it is the reason for the 502s during an otherwise
	// perfect rollout: endpoint removal is eventually consistent, so the load
	// balancer keeps sending requests for a short while after the pod is
	// terminating. Fail readiness, keep serving, then close.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	go func() {
		<-ctx.Done()
		log.Info("shutdown signal received, failing readiness")
		app.ready.Store(false)

		time.Sleep(durationOr("DRAIN_DELAY", 5*time.Second))

		shutdownCtx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		defer cancel()
		if err := public.Shutdown(shutdownCtx); err != nil {
			log.Error("graceful shutdown failed", "error", err)
		}

		// The scrape listener closes last, so the final scrape of a pod that is
		// draining still reports the requests it served while draining. Closing
		// it first would hide exactly the window a rollout is judged on.
		if err := admin.Shutdown(shutdownCtx); err != nil {
			log.Error("graceful shutdown of the metrics listener failed", "error", err)
		}
	}()

	go func() {
		log.Info("listening for scrapes", "addr", admin.Addr)
		if err := admin.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			// Fatal on purpose. A pod that serves traffic but cannot be scraped
			// is invisible to the canary analysis, and an analysis that measures
			// nothing approves everything -- so the safe failure is no pod
			// rather than an unmeasured one. Exiting here fails the startup
			// probe and stops the rollout.
			log.Error("metrics listener stopped", "error", err)
			os.Exit(1)
		}
	}()

	log.Info("listening", "addr", public.Addr, "revision", buildRevision, "digest", buildDigest)
	if err := public.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Error("server stopped", "error", err)
		os.Exit(1)
	}
	log.Info("stopped")
}

type server struct {
	log     *slog.Logger
	metrics *metrics
	tenants *tenancy
	ready   atomic.Bool
}

// publicRoutes is the surface the Ingress exposes. The tests build their
// handler with this function rather than with their own copy of the route
// table: a copied route table is how a routing test keeps passing after the
// routing it was meant to cover has moved.
func (s *server) publicRoutes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.healthz)
	mux.HandleFunc("GET /readyz", s.readyz)
	mux.HandleFunc("GET /version", s.version)
	mux.HandleFunc("POST /api/checkout", s.checkout)
	return mux
}

// adminRoutes is the surface only the cluster sees: the scrape target, on a
// port no Ingress rule names. The probes are deliberately not duplicated here
// -- the kubelet and the ALB look for them on the service port, and two places
// to answer "am I ready" is one place to answer it differently.
func (s *server) adminRoutes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /metrics", s.metrics.serve)
	return mux
}

// Liveness. Deliberately the cheapest possible answer: it must not touch a
// database, a cache or anything else that can be slow, because a liveness
// probe that depends on a dependency turns that dependency's latency into a
// restart loop across every pod at once.
func (s *server) healthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// Readiness. Separate from liveness because they answer different questions:
// "should I be killed" and "should I be sent traffic". This one flips to 503
// the moment a shutdown starts, so the load balancer drains the pod before the
// listener closes.
func (s *server) readyz(w http.ResponseWriter, _ *http.Request) {
	if !s.ready.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

// What the promotion gate reads.
//
// This one stays on the public listener, with the exposure that implies: it
// names the commit and the image digest, which is enough to map a running pod
// to public source. It is here because scripts/healthgate.sh asks for it from a
// GitHub runner over the real hostname, which is what lets the pipeline decide
// whether a digest is serving without holding any cluster credentials. Moving
// it to the admin listener would mean giving CI a path into the cluster, and a
// commit id is a much smaller thing to publish than that. Neither field is a
// credential; if either ever becomes one, this decision changes.
func (s *server) version(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{
		"revision": buildRevision,
		"digest":   buildDigest,
	})
}

type checkoutRequest struct {
	MerchantID  string `json:"merchant_id"`
	AmountCents int64  `json:"amount_cents"`
	Currency    string `json:"currency"`
}

const (
	// Why an upper bound exists at all: an int64 of cents reaches 92
	// quadrillion, and a value anywhere near that is never an order. It is a
	// probe, an overflow in a caller, or a currency confusion -- yen has no
	// minor unit, so a yen amount sent as cents is a hundred times too big. An
	// explicit ceiling turns all three into a 422 here instead of a number some
	// downstream ledger has to survive.
	//
	// 100,000,000 cents is 1,000,000.00 in a two-decimal currency: far above
	// any plausible single checkout and far below anything that can overflow a
	// sum of them. A real service would read this from the merchant's
	// configured limits; there is no merchant directory here, so it is one
	// constant, and the number is stated rather than implied.
	amountCentsMin int64 = 1
	amountCentsMax int64 = 100_000_000

	// A merchant id is compared, logged and echoed back. Bounding it bounds all
	// three; an unbounded free-text field in a money path is a 64 KiB log line
	// waiting to be written.
	merchantIDMaxLen = 64
)

// The one business endpoint, enough to carry the SLOs in dashboards.md: it
// validates, it can fail, and it has latency.
func (s *server) checkout(w http.ResponseWriter, r *http.Request) {
	// Tenant binding, and the trust assumption it rests on, stated plainly
	// because the check is worth exactly what the assumption is worth.
	//
	// r.Host is whatever reached this process. Cloudflare and the ALB pass it
	// through, and the ALB is internet-facing and reachable directly -- recorded
	// in gitops/apps/checkout/base/ingress.yaml as the largest gap in this
	// design -- so an attacker who finds the ALB's hostname chooses this value.
	// What the binding therefore does is stop one merchant, or a bug in one
	// merchant's integration, from acting for another through the edge. What it
	// is not is authentication, and calling it that would be the dangerous
	// part: until the origin only accepts traffic from the edge and the edge
	// normalises Host, this is defence in depth and nothing more.
	//
	// The extension point, named so it is not mistaken for something that
	// exists: real authentication belongs immediately below this block, as a
	// check of a per-merchant credential presented by the caller -- an mTLS
	// client certificate, or a signed token whose subject is the merchant --
	// resolved to a merchant id that then takes precedence over the host. It is
	// not implemented because there is nowhere in this repository to keep or
	// rotate such a credential, and inventing one would imply infrastructure
	// the assessment does not build.
	host := normaliseHost(r.Host)
	boundMerchant, served := s.tenants.resolve(host)
	if !served {
		// A host this service was never configured to serve. 403 rather than
		// 404: the request reached the right service and was refused, and a 404
		// would read as "the route is gone" to whoever is debugging the edge.
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "this host is not served by this service"})
		return
	}

	var req checkoutRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "malformed request body"})
		return
	}

	switch {
	case !validMerchantID(req.MerchantID):
		writeJSON(w, http.StatusUnprocessableEntity, map[string]string{"error": fmt.Sprintf("merchant_id must be 1 to %d characters of [A-Za-z0-9._-]", merchantIDMaxLen)})
		return
	case req.AmountCents < amountCentsMin || req.AmountCents > amountCentsMax:
		writeJSON(w, http.StatusUnprocessableEntity, map[string]string{"error": fmt.Sprintf("amount_cents must be an integer between %d and %d", amountCentsMin, amountCentsMax)})
		return
	case !validCurrency(req.Currency):
		writeJSON(w, http.StatusUnprocessableEntity, map[string]string{"error": "currency must be three uppercase letters, as in EUR"})
		return
	}

	// An empty boundMerchant means the host serves every merchant -- the public
	// API name and the Cloudflare for SaaS fallback origin both do -- so it
	// carries no tenant identity and there is nothing to compare against. That
	// is the gap the extension point above describes, not an oversight.
	if boundMerchant != "" && req.MerchantID != boundMerchant {
		// Both values are shape-checked above and the handler writes JSON, so
		// neither can forge a log line. Logged at warn because a request
		// carrying another merchant's id is either a broken integration or an
		// attempt, and both are worth seeing without turning on debug logging.
		s.log.Warn("checkout rejected: merchant_id does not match the host",
			"host", host,
			"host_merchant", boundMerchant,
			"claimed_merchant", req.MerchantID,
		)
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "merchant_id does not match the host this request arrived on"})
		return
	}

	// Stands in for the work a real checkout does. Where the Postgres stub
	// would be consumed: this is the call that would take a connection, write
	// an intent row and commit.
	time.Sleep(time.Duration(10+rand.IntN(40)) * time.Millisecond)

	writeJSON(w, http.StatusCreated, map[string]any{
		"status":      "accepted",
		"merchant_id": req.MerchantID,
		"revision":    buildRevision,
	})
}

// A shape check, not a lookup: this service has no merchant directory, and
// pretending otherwise in a function name is how a reviewer ends up believing
// the id was verified.
func validMerchantID(id string) bool {
	if id == "" || len(id) > merchantIDMaxLen {
		return false
	}
	for _, c := range []byte(id) {
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
		case c == '-', c == '_', c == '.':
		default:
			return false
		}
	}
	return true
}

// Three uppercase ASCII letters, which is the shape of an ISO 4217 code and
// deliberately not described as a check that the code exists -- that needs a
// table, and the merchant's configured currencies, neither of which is here.
//
// The check this replaces was len(currency) != 3, which counts bytes: a single
// three-byte rune such as the euro sign passed it, and so did "e1!".
func validCurrency(currency string) bool {
	if len(currency) != 3 {
		return false
	}
	for _, c := range []byte(currency) {
		if c < 'A' || c > 'Z' {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------------------
// Tenancy
//
// Which merchant a request host is allowed to act for. Two environment
// variables rather than one, because the two cases are genuinely different and
// collapsing them would hide the second:
//
//	TENANT_HOSTS   comma-separated host=merchant_id pairs. A merchant's own
//	               custom hostname -- tf/modules/edge issues a certificate per
//	               merchant domain -- identifies exactly one merchant, so a
//	               checkout arriving on it can be bound to that merchant.
//
//	SHARED_HOSTS   comma-separated hosts that serve every merchant: the public
//	               API name and the Cloudflare for SaaS fallback origin. These
//	               carry no tenant identity, so no binding can be derived from
//	               them. They are listed anyway, because listing them is what
//	               makes every *other* host a refusal.
//
// With neither set the binding is disabled entirely. That is the state the unit
// tests and the DAST job run in -- neither has an edge in front of it -- and
// main() warns about it at startup so the configured case is the only quiet one.
// ---------------------------------------------------------------------------

type tenancy struct {
	byHost map[string]string
	shared map[string]struct{}
}

func newTenancy(log *slog.Logger) *tenancy {
	t := &tenancy{byHost: map[string]string{}, shared: map[string]struct{}{}}

	for _, entry := range splitList(os.Getenv("TENANT_HOSTS")) {
		rawHost, rawMerchant, ok := strings.Cut(entry, "=")
		host, merchant := normaliseHost(rawHost), strings.TrimSpace(rawMerchant)
		if !ok || host == "" || !validMerchantID(merchant) {
			// Dropped, not fatal, and not silent. Dropping one entry makes one
			// merchant's host unserved, which is a 403 for that merchant;
			// refusing to start would take checkout down for every merchant
			// because of a typo in one row. The warn line is what turns the
			// first into something somebody notices.
			log.Warn("ignoring malformed TENANT_HOSTS entry", "entry", entry)
			continue
		}
		t.byHost[host] = merchant
	}

	for _, entry := range splitList(os.Getenv("SHARED_HOSTS")) {
		if host := normaliseHost(entry); host != "" {
			t.shared[host] = struct{}{}
		}
	}

	return t
}

func (t *tenancy) configured() bool {
	return len(t.byHost) > 0 || len(t.shared) > 0
}

// resolve answers two questions about a host: which merchant it binds a request
// to ("" for a host that serves all of them), and whether this service was
// configured to serve the host at all.
func (t *tenancy) resolve(host string) (merchant string, served bool) {
	if !t.configured() {
		return "", true
	}
	if merchant, ok := t.byHost[host]; ok {
		return merchant, true
	}
	if _, ok := t.shared[host]; ok {
		return "", true
	}
	return "", false
}

// The Host header as a comparable name: lower case, no port, no trailing dot.
//
// Each of the three is a bypass if it is left out. "API.Zenith-AI.example",
// "api.zenith-ai.example:443" and "api.zenith-ai.example." are one name to DNS
// and to a browser, and all three would miss an exact-match lookup while
// reaching exactly the same Ingress rule.
func normaliseHost(host string) string {
	h := strings.ToLower(strings.TrimSpace(host))
	if hostOnly, _, err := net.SplitHostPort(h); err == nil {
		h = hostOnly
	}
	return strings.TrimSuffix(h, ".")
}

func splitList(value string) []string {
	var out []string
	for _, field := range strings.Split(value, ",") {
		if field = strings.TrimSpace(field); field != "" {
			out = append(out, field)
		}
	}
	return out
}

// ---------------------------------------------------------------------------
// Metrics
//
// Hand-rolled, because of the no-dependencies rule above. Two series, which are
// exactly the two the SLOs need: a counter by route and status class for
// availability, and a histogram by route for the P95. Nothing else, so the
// cardinality is bounded by the route table rather than by traffic.
// ---------------------------------------------------------------------------

type metrics struct {
	// Both are written once, in newMetrics, and never again, so the render path
	// reads them without taking the lock. The digest is passed in rather than
	// read from the package variable so that a test can run with a digest set:
	// buildDigest is resolved at process start, which is why no unit test could
	// ever see this label, and why a broken label could sit behind a green test
	// suite.
	digest  string
	buckets []float64

	mu     sync.Mutex
	counts map[labels]uint64
	hist   map[string][]uint64
	sum    map[string]float64
}

type labels struct {
	route  string
	status string
}

// A copy of every series as of one instant, so the render can happen with no
// lock held.
type snapshot struct {
	counts map[labels]uint64
	hist   map[string][]uint64
	sum    map[string]float64
}

func newMetrics(digest string) *metrics {
	return &metrics{
		digest: digest,

		// Chosen around the 300 ms P95 objective, so the bucket boundary the
		// SLO is measured at actually exists. A histogram whose buckets
		// straddle the objective cannot answer the question it was added for.
		buckets: []float64{0.01, 0.025, 0.05, 0.1, 0.2, 0.3, 0.5, 1, 2.5, 5},
		counts:  map[labels]uint64{},
		hist:    map[string][]uint64{},
		sum:     map[string]float64{},
	}
}

func (m *metrics) observe(route, status string, seconds float64) {
	m.mu.Lock()
	defer m.mu.Unlock()

	m.counts[labels{route: route, status: status}]++

	if _, ok := m.hist[route]; !ok {
		m.hist[route] = make([]uint64, len(m.buckets)+1)
	}
	i := 0
	for i < len(m.buckets) && seconds > m.buckets[i] {
		i++
	}
	m.hist[route][i]++
	m.sum[route] += seconds
}

// snapshot copies the series under the lock. serve then renders without it.
//
// That split is the whole point: the render writes to a socket the client
// controls, and a client that reads one byte at a time would otherwise hold the
// mutex that every request handler takes in observe() -- turning a slow reader
// of /metrics into added latency on checkout. At six routes the body fits in
// the socket buffer and the write never blocks, so today this is insurance; the
// cliff arrives with route growth, not traffic growth, and it arrives silently.
func (m *metrics) snapshot() snapshot {
	m.mu.Lock()
	defer m.mu.Unlock()

	s := snapshot{
		counts: make(map[labels]uint64, len(m.counts)),
		hist:   make(map[string][]uint64, len(m.hist)),
		sum:    make(map[string]float64, len(m.sum)),
	}

	maps.Copy(s.counts, m.counts)
	maps.Copy(s.sum, m.sum)
	for route, counts := range m.hist {
		// Cloned, not aliased: the originals start being incremented again the
		// moment this function returns.
		s.hist[route] = slices.Clone(counts)
	}

	return s
}

func (m *metrics) serve(w http.ResponseWriter, _ *http.Request) {
	snap := m.snapshot()
	digest := digestLabel(m.digest)

	// Rendered into a buffer and written once, rather than streamed to the
	// ResponseWriter a line at a time. Two reasons, and the second is why the
	// linter was right to object to the unchecked writes this replaces: a
	// scrape response is a few kilobytes, so there is nothing to stream; and a
	// write that fails half way through leaves a truncated exposition, which a
	// parser reads as a metric that has stopped existing rather than as an
	// error. One write means the response is either complete or absent.
	var b bytes.Buffer

	b.WriteString("# HELP http_requests_total Requests by route and status class.\n# TYPE http_requests_total counter\n")
	for _, l := range sortedLabels(snap.counts) {
		// The digest fragment goes *inside* the braces, which is what the
		// %s between %q and the closing brace is doing. It used to be emitted
		// after the brace: the line read
		// http_requests_total{route="...",status="2xx"},digest="sha256:..." 1
		// which no Prometheus parser accepts, so in every environment where
		// IMAGE_DIGEST is set -- that is, every cluster -- this counter did not
		// exist. Nothing noticed, because the digest is unset in the unit tests
		// and the DAST job only greps for the metric name.
		fmt.Fprintf(&b, "http_requests_total{route=%q,status=%q%s} %d\n", l.route, l.status, digest, snap.counts[l])
	}

	// No digest label on the histogram, deliberately.
	//
	// The canary analysis is revision-scoped by rollouts_pod_template_hash,
	// which the VMServiceScrape copies off the pod
	// (gitops/apps/checkout/base/scrape.yaml) -- not by this label. The latency
	// query aggregates `sum by (le)`, which would sum a digest label away
	// again. The counter carries it only because one recording rule,
	// checkout:error_ratio5m_by_digest, and the alert built on it group by
	// digest to name the image to roll back to. Adding it here would multiply
	// eleven series per route by a label that changes on every deploy, for no
	// query that reads it.
	b.WriteString("# HELP http_request_duration_seconds Request duration by route.\n# TYPE http_request_duration_seconds histogram\n")
	for _, route := range slices.Sorted(maps.Keys(snap.hist)) {
		counts := snap.hist[route]
		var cumulative uint64
		for i, bound := range m.buckets {
			cumulative += counts[i]
			fmt.Fprintf(&b, "http_request_duration_seconds_bucket{route=%q,le=%q} %d\n", route, strconv.FormatFloat(bound, 'g', -1, 64), cumulative)
		}
		cumulative += counts[len(counts)-1]
		fmt.Fprintf(&b, "http_request_duration_seconds_bucket{route=%q,le=\"+Inf\"} %d\n", route, cumulative)
		fmt.Fprintf(&b, "http_request_duration_seconds_sum{route=%q} %g\n", route, snap.sum[route])
		fmt.Fprintf(&b, "http_request_duration_seconds_count{route=%q} %d\n", route, cumulative)
	}

	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")

	// Discarded deliberately, and the explicit assignment is the point: the
	// response has already begun so there is nothing to tell the client, and
	// the metrics type holds no logger on purpose -- it is a value the server
	// owns rather than a component with its own dependencies. A scrape that
	// keeps failing surfaces as CheckoutMetricsMissing, which is the alert
	// built for exactly this and a better signal than a line in a log nothing
	// aggregates.
	_, _ = w.Write(b.Bytes())
}

// Sorted, so two consecutive scrapes differ only where the numbers differ and a
// failing test prints the same order every run. Map order would make both
// unreadable, and it costs nothing at a cardinality bounded by the route table.
func sortedLabels(counts map[labels]uint64) []labels {
	out := make([]labels, 0, len(counts))
	for l := range counts {
		out = append(out, l)
	}
	slices.SortFunc(out, func(a, b labels) int {
		if c := strings.Compare(a.route, b.route); c != 0 {
			return c
		}
		return strings.Compare(a.status, b.status)
	})
	return out
}

// The build digest travels on the request counter as a label so an error rate
// can be attributed to a specific image during a canary -- which is what makes
// an automated rollback decision defensible rather than a guess.
//
// What this returns is a label *fragment*: a leading comma, no braces, to be
// substituted inside a label set that already has at least one label. That
// leading comma is the contract, and misplacing the fragment is not a
// formatting slip -- outside the closing brace it produces a line every parser
// rejects, and a rejected line is a series that silently does not exist.
//
// The empty string for an empty digest is the local-build case: no label at
// all, rather than digest="", which would be a distinct and meaningless series.
func digestLabel(digest string) string {
	if digest == "" {
		return ""
	}
	return fmt.Sprintf(",digest=%q", digest)
}

func (s *server) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &recorder{ResponseWriter: w, status: http.StatusOK}

		// Response headers set here rather than at the edge.
		//
		// Cloudflare could add them, and for a browser-facing app it also
		// should -- but an API whose security posture depends on a proxy is an
		// API that loses it the moment someone reaches the origin directly, or
		// port-forwards to the pod, or runs it in staging where there is no
		// WAF. These are four lines; they belong with the thing they protect.
		//
		// The DAST job in .github/workflows/validate.yml checks for exactly
		// these, which is why they are worth stating as code: the scanner
		// enforces them on every pull request.
		h := rec.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		// This service renders no HTML and loads nothing, so the honest policy
		// is "nothing is allowed", not a list of allowed sources.
		h.Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
		// A checkout response is per-request by definition; a cached one is a
		// wrong one.
		h.Set("Cache-Control", "no-store")

		// Observation runs in a defer, and that is load-bearing rather than
		// stylistic. With a straight call after ServeHTTP, a panicking handler
		// unwinds past the measurement entirely: net/http recovers at the
		// connection level and closes it, so the request produced no counter,
		// no latency sample and no 5xx. It was invisible to every SLO rule,
		// to the canary analysis and to the error-budget alerts -- the only
		// trace being a stack in a container log nothing aggregates and an
		// ALB-generated 502 nothing scrapes. The one failure mode an
		// availability SLI must never miss is the one where the process broke.
		defer func() {
			if v := recover(); v != nil {
				// Write the status only if the handler had not already
				// started the response; after a flush the header is gone and
				// WriteHeader would be a no-op with a warning.
				if !rec.wrote {
					rec.WriteHeader(http.StatusInternalServerError)
				}
				// Recovered rather than re-panicked, deliberately. Letting
				// it reach net/http drops the connection, so a client posting
				// a payment sees a transport error rather than a 500 it can
				// reason about, and the ALB turns it into a 502 that carries
				// no route label. This is also the natural first Sentry
				// capture point -- dashboards.md has where that boundary sits.
				s.log.Error("handler panic",
					"route", r.Pattern,
					"panic", fmt.Sprint(v),
					"stack", string(debug.Stack()),
				)
			}

			elapsed := time.Since(start)

			// r.Pattern, not r.URL.Path: the matched route is a bounded set,
			// the path is not. Using the path here is the standard way to blow
			// up a metrics backend with an unbounded label.
			route := r.Pattern
			if route == "" {
				route = "unmatched"
			}

			status := fmt.Sprintf("%dxx", rec.status/100)
			s.metrics.observe(route, status, elapsed.Seconds())

			// Logged in here with the observation rather than after
			// ServeHTTP, for the same reason: a panicking request is the one
			// most worth having a line for, and after the unwind there is no
			// code left to write it.
			//
			// The probes are quiet; everything else is logged once, structured.
			if route != "GET /healthz" && route != "GET /readyz" && route != "GET /metrics" {
				s.log.Info("request",
					"method", r.Method,
					"route", route,
					"status", rec.status,
					"duration_ms", elapsed.Milliseconds(),
				)
			}
		}()

		next.ServeHTTP(rec, r)
	})
}

type recorder struct {
	http.ResponseWriter
	status int
	// Whether the response has been committed. Needed because the panic
	// handler in instrument must not call WriteHeader after the handler has
	// already started writing -- net/http would ignore it and log a warning,
	// and the status recorded here would stop matching what the client got.
	wrote bool
}

func (r *recorder) WriteHeader(code int) {
	if r.wrote {
		return
	}
	r.status = code
	r.wrote = true
	r.ResponseWriter.WriteHeader(code)
}

// Write marks the response committed too: a handler that writes a body without
// calling WriteHeader gets an implicit 200, and the recorder has to agree with
// net/http about that rather than reporting whatever it was initialised to.
func (r *recorder) Write(b []byte) (int, error) {
	r.wrote = true
	return r.ResponseWriter.Write(b)
}

func writeJSON(w http.ResponseWriter, code int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(body)
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func durationOr(key string, fallback time.Duration) time.Duration {
	if v := os.Getenv(key); v != "" {
		if d, err := time.ParseDuration(v); err == nil {
			return d
		}
	}
	return fallback
}
