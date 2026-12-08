package jobs_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/arjunshastry16/jobtrack/internal/jobs"
	"github.com/arjunshastry16/jobtrack/internal/store"
)

// fastConfig makes the worker react in milliseconds so tests run quickly.
var fastConfig = jobs.Config{
	Concurrency:  2,
	PollInterval: 10 * time.Millisecond,
	Lease:        5 * time.Second,
	ReapInterval: 50 * time.Millisecond,
	BackoffBase:  10 * time.Millisecond,
	BackoffMax:   40 * time.Millisecond,
}

var quietLogger = slog.New(slog.NewTextHandler(io.Discard, nil))

// startWorker runs w until the test ends (or until the returned stop is called) and
// returns a channel closed when Run has returned.
func startWorker(t *testing.T, w *jobs.Worker) (stop func(), stopped <-chan struct{}) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		w.Run(ctx)
		close(done)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return cancel, done
}

// waitFor polls cond until it is true or the timeout passes.
func waitFor(t *testing.T, timeout time.Duration, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out after %s waiting for %s", timeout, what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func stateIs(t *testing.T, pool *pgxpool.Pool, id int64, want string) func() bool {
	return func() bool { return jobState(t, pool, id).State == want }
}

func TestWorkerRunsHandler(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var got atomic.Value
	w := jobs.NewWorker(q, quietLogger, fastConfig)
	w.Handle("greet", func(_ context.Context, j jobs.Job) error {
		var p struct{ Name string }
		if err := json.Unmarshal(j.Payload, &p); err != nil {
			return jobs.Permanent(err)
		}
		got.Store(p.Name)
		return nil
	})
	id, _, _ := q.Enqueue(t.Context(), "greet", map[string]string{"name": "Ada"})
	startWorker(t, w)

	waitFor(t, 5*time.Second, "job done", stateIs(t, pool, id, "done"))
	// Compare decoded values: JSONB normalises formatting, so the raw bytes differ.
	if got.Load() != "Ada" {
		t.Errorf("handler saw name %v, want Ada", got.Load())
	}
}

func TestWorkerRetriesThenSucceeds(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var calls atomic.Int32
	w := jobs.NewWorker(q, quietLogger, fastConfig)
	w.Handle("flaky", func(_ context.Context, j jobs.Job) error {
		calls.Add(1)
		if j.Attempt < 3 {
			return errors.New("upstream timeout")
		}
		return nil
	})
	id, _, _ := q.Enqueue(t.Context(), "flaky", nil)
	startWorker(t, w)

	waitFor(t, 5*time.Second, "job done", stateIs(t, pool, id, "done"))
	j := jobState(t, pool, id)
	if calls.Load() != 3 || j.Attempts != 3 {
		t.Errorf("handler calls %d, attempts %d; want 3 and 3", calls.Load(), j.Attempts)
	}
	if j.LastError == nil || *j.LastError != "upstream timeout" {
		t.Errorf("last_error = %v, want the last failure kept for debugging", j.LastError)
	}
}

func TestWorkerWaitsAsLongAsRetryAfterAsks(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var calls atomic.Int32
	w := jobs.NewWorker(q, quietLogger, fastConfig) // backoff: tens of milliseconds
	w.Handle("limited", func(context.Context, jobs.Job) error {
		calls.Add(1)
		return jobs.RetryAfter(errors.New("rate limited"), time.Hour)
	})
	id, _, _ := q.Enqueue(t.Context(), "limited", nil)
	start := time.Now()
	startWorker(t, w)

	waitFor(t, 5*time.Second, "first attempt to fail", func() bool {
		j := jobState(t, pool, id)
		return j.State == "pending" && j.Attempts == 1
	})
	time.Sleep(200 * time.Millisecond) // the usual backoff would have run it again by now
	j := jobState(t, pool, id)
	if calls.Load() != 1 || j.Attempts != 1 || j.State != "pending" {
		t.Fatalf("calls %d, attempts %d, state %s; want one attempt, then waiting", calls.Load(), j.Attempts, j.State)
	}
	if wait := j.RunAt.Sub(start); wait < 59*time.Minute || wait > 61*time.Minute {
		t.Errorf("next attempt in %s, want an hour", wait)
	}
	if j.LastError == nil || *j.LastError != "rate limited" {
		t.Errorf("last_error = %v, want the handler's message unchanged", j.LastError)
	}
}

// logCounter is a slog.Handler that counts records by message, and keeps the longest
// retry_in it was told.
type logCounter struct {
	mu         sync.Mutex
	msgs       map[string]int
	maxRetryIn time.Duration
}

func (l *logCounter) Enabled(context.Context, slog.Level) bool { return true }
func (l *logCounter) WithAttrs([]slog.Attr) slog.Handler       { return l }
func (l *logCounter) WithGroup(string) slog.Handler            { return l }
func (l *logCounter) Handle(_ context.Context, r slog.Record) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.msgs[r.Message]++
	r.Attrs(func(a slog.Attr) bool {
		if d, err := time.ParseDuration(a.Value.String()); a.Key == "retry_in" && err == nil {
			l.maxRetryIn = max(l.maxRetryIn, d)
		}
		return true
	})
	return nil
}

func (l *logCounter) count(msg string) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.msgs[msg]
}

func TestWorkerBacksOffWhileTheDatabaseIsDown(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	id, _, _ := q.Enqueue(t.Context(), "greet", nil)

	// The worker's own pool can't open connections while down is set.
	var down atomic.Bool
	down.Store(true)
	cfg := pool.Config()
	cfg.BeforeConnect = func(context.Context, *pgx.ConnConfig) error {
		if down.Load() {
			return errors.New("database down")
		}
		return nil
	}
	flaky, err := pgxpool.NewWithConfig(t.Context(), cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(flaky.Close)

	logs := &logCounter{msgs: map[string]int{}}
	c := fastConfig // 2 slots polling every 10ms
	c.ClaimRetryMax = 100 * time.Millisecond
	w := jobs.NewWorker(jobs.New(store.New(flaky)), slog.New(logs), c)
	w.Handle("greet", func(context.Context, jobs.Job) error { return nil })
	startWorker(t, w)

	time.Sleep(500 * time.Millisecond)
	// Without backoff each slot would try 50 times; doubling from 10ms to 100ms is ~8.
	tries := logs.count("claiming jobs failed; backing off until it works again") + logs.count("claiming jobs still failing")
	if n := logs.count("claiming jobs failed; backing off until it works again"); n != c.Concurrency {
		t.Errorf("%d warnings, want one per slot (%d)", n, c.Concurrency)
	}
	if tries < 2*c.Concurrency || tries > 12*c.Concurrency {
		t.Errorf("%d claims in 500ms, want a few per slot, backing off", tries)
	}
	logs.mu.Lock()
	longest := logs.maxRetryIn
	logs.mu.Unlock()
	if longest <= c.PollInterval || longest > c.ClaimRetryMax {
		t.Errorf("longest wait between claims %s, want it to grow from %s up to %s", longest, c.PollInterval, c.ClaimRetryMax)
	}

	// Back up: the job runs within the longest backoff, and each slot says it recovered.
	down.Store(false)
	waitFor(t, 2*time.Second, "job done", stateIs(t, pool, id, "done"))
	waitFor(t, time.Second, "recovery logged", func() bool { return logs.count("claiming jobs works again") == c.Concurrency })
}

func TestWorkerDeadLettersAfterMaxAttempts(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var calls atomic.Int32
	w := jobs.NewWorker(q, quietLogger, fastConfig)
	w.Handle("broken", func(context.Context, jobs.Job) error {
		calls.Add(1)
		return errors.New("always fails")
	})
	id, _, _ := q.Enqueue(t.Context(), "broken", nil, jobs.MaxAttempts(3))
	startWorker(t, w)

	waitFor(t, 5*time.Second, "job dead", stateIs(t, pool, id, "dead"))
	time.Sleep(100 * time.Millisecond) // a dead job must never run again
	j := jobState(t, pool, id)
	if calls.Load() != 3 || j.Attempts != 3 || j.FinishedAt == nil || *j.LastError != "always fails" {
		t.Errorf("calls %d attempts %d finished %v last_error %v", calls.Load(), j.Attempts, j.FinishedAt, j.LastError)
	}
}

func TestWorkerPermanentErrorAndUnknownKind(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var calls atomic.Int32
	w := jobs.NewWorker(q, quietLogger, fastConfig)
	w.Handle("strict", func(context.Context, jobs.Job) error {
		calls.Add(1)
		return jobs.Permanent(errors.New("application 7 no longer exists"))
	})
	strict, _, _ := q.Enqueue(t.Context(), "strict", nil)
	unknown, _, _ := q.Enqueue(t.Context(), "nobody.handles.this", nil)
	startWorker(t, w)

	waitFor(t, 5*time.Second, "both jobs dead", func() bool {
		return stateIs(t, pool, strict, "dead")() && stateIs(t, pool, unknown, "dead")()
	})
	if calls.Load() != 1 || jobState(t, pool, strict).Attempts != 1 {
		t.Errorf("permanent error retried: %d calls", calls.Load())
	}
	if msg := *jobState(t, pool, unknown).LastError; !strings.Contains(msg, "no handler registered") {
		t.Errorf("unknown kind last_error = %q", msg)
	}
}

func TestWorkerSurvivesPanics(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var calls atomic.Int32
	w := jobs.NewWorker(q, quietLogger, fastConfig)
	w.Handle("panicky", func(context.Context, jobs.Job) error {
		if calls.Add(1) == 1 {
			panic("nil map write")
		}
		return nil
	})
	id, _, _ := q.Enqueue(t.Context(), "panicky", nil)
	startWorker(t, w)

	waitFor(t, 5*time.Second, "job done after a panic", stateIs(t, pool, id, "done"))
	if msg := *jobState(t, pool, id).LastError; !strings.Contains(msg, "panic: nil map write") {
		t.Errorf("last_error = %q, want the panic recorded", msg)
	}
}

// A worker that claims a job and then dies leaves it "running" with a lease. Once the
// lease expires, the reaper requeues it and a healthy worker finishes it.
func TestCrashedWorkersJobIsRecovered(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	id, _, _ := q.Enqueue(t.Context(), "work", nil)

	// The "crashed" worker: claims with a short lease and never reports back.
	if claimed, err := q.Claim(t.Context(), 1, 200*time.Millisecond); err != nil || len(claimed) != 1 {
		t.Fatalf("claim: %v %v", claimed, err)
	}

	var attemptSeen atomic.Int32
	w := jobs.NewWorker(q, quietLogger, fastConfig)
	w.Handle("work", func(_ context.Context, j jobs.Job) error {
		attemptSeen.Store(j.Attempt)
		return nil
	})
	startWorker(t, w)

	waitFor(t, 5*time.Second, "recovered job done", stateIs(t, pool, id, "done"))
	if attemptSeen.Load() != 2 {
		t.Errorf("recovered job ran as attempt %d, want 2", attemptSeen.Load())
	}
}

func TestExpiredLeaseOnLastAttemptGoesDead(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	id, _, _ := q.Enqueue(t.Context(), "work", nil, jobs.MaxAttempts(1))
	if _, err := q.Claim(t.Context(), 1, 100*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond)

	requeued, err := q.RequeueExpired(t.Context())
	if err != nil || len(requeued) != 1 || !requeued[0].Dead {
		t.Fatalf("RequeueExpired = %+v, %v; want one job, dead", requeued, err)
	}
	if j := jobState(t, pool, id); j.State != "dead" || !strings.Contains(*j.LastError, "lease expired") {
		t.Errorf("state %q, last_error %v", j.State, j.LastError)
	}
}

// On shutdown the worker stops claiming but lets the job in progress finish.
func TestWorkerDrainsOnShutdown(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	cfg := fastConfig
	cfg.Concurrency = 1

	started := make(chan struct{})
	release := make(chan struct{})
	var handlerCtxErr atomic.Value
	w := jobs.NewWorker(q, quietLogger, cfg)
	w.Handle("slow", func(ctx context.Context, _ jobs.Job) error {
		close(started)
		<-release
		handlerCtxErr.Store(errOrNil(ctx.Err()))
		return nil
	})
	inFlight, _, _ := q.Enqueue(t.Context(), "slow", nil)
	stop, stopped := startWorker(t, w)

	<-started
	stop() // SIGTERM arrives while the job is running
	later, _, _ := q.Enqueue(t.Context(), "slow", nil)

	select {
	case <-stopped:
		t.Fatal("Run returned while a job was still in progress")
	case <-time.After(200 * time.Millisecond):
	}

	close(release)
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("Run did not return after the in-flight job finished")
	}

	if s := jobState(t, pool, inFlight).State; s != "done" {
		t.Errorf("in-flight job state = %q, want done (drained)", s)
	}
	if s := jobState(t, pool, later).State; s != "pending" {
		t.Errorf("job enqueued after shutdown = %q, want pending (not claimed)", s)
	}
	if e := handlerCtxErr.Load(); e != "" {
		t.Errorf("handler context was cancelled by shutdown: %v", e)
	}
}

func errOrNil(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}

func TestWorkerConcurrencyLimit(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	cfg := fastConfig
	cfg.Concurrency = 3

	var (
		mu             sync.Mutex
		inFlight, peak int
	)
	w := jobs.NewWorker(q, quietLogger, cfg)
	w.Handle("slow", func(context.Context, jobs.Job) error {
		mu.Lock()
		inFlight++
		peak = max(peak, inFlight)
		mu.Unlock()
		time.Sleep(100 * time.Millisecond)
		mu.Lock()
		inFlight--
		mu.Unlock()
		return nil
	})
	var ids []int64
	for range 9 {
		id, _, _ := q.Enqueue(t.Context(), "slow", nil)
		ids = append(ids, id)
	}
	startWorker(t, w)

	waitFor(t, 10*time.Second, "all jobs done", func() bool {
		for _, id := range ids {
			if jobState(t, pool, id).State != "done" {
				return false
			}
		}
		return true
	})
	mu.Lock()
	defer mu.Unlock()
	if peak != 3 {
		t.Errorf("peak jobs in flight = %d, want exactly the concurrency limit 3", peak)
	}
}

// The handler's deadline follows the job's own lease, not just the worker's default.
func TestWorkerUsesJobLease(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	var mu sync.Mutex
	left := map[string]time.Duration{}              // job kind -> time left until the handler's deadline
	w := jobs.NewWorker(q, quietLogger, fastConfig) // default lease 5s
	for _, kind := range []string{"default", "long"} {
		w.Handle(kind, func(ctx context.Context, _ jobs.Job) error {
			deadline, _ := ctx.Deadline()
			mu.Lock()
			left[kind] = time.Until(deadline)
			mu.Unlock()
			return nil
		})
	}
	a, _, _ := q.Enqueue(t.Context(), "default", nil)
	b, _, _ := q.Enqueue(t.Context(), "long", nil, jobs.Lease(100*time.Second))
	startWorker(t, w)
	waitFor(t, 5*time.Second, "both jobs done", func() bool {
		return stateIs(t, pool, a, "done")() && stateIs(t, pool, b, "done")()
	})

	mu.Lock()
	defer mu.Unlock()
	if d := left["default"]; d <= 0 || d > 4500*time.Millisecond { // 90% of 5s
		t.Errorf("default job: deadline in %s, want at most 4.5s", d)
	}
	if d := left["long"]; d < 80*time.Second || d > 90*time.Second { // 90% of 100s
		t.Errorf("long job: deadline in %s, want about 90s", d)
	}
}

// A job still running DrainTimeout after shutdown is cancelled and retried later, so it
// can't hold up a restart.
func TestWorkerCancelsJobsThatOutlastTheDrain(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	cfg := fastConfig
	cfg.Concurrency = 1
	cfg.DrainTimeout = 100 * time.Millisecond

	started := make(chan struct{})
	w := jobs.NewWorker(q, quietLogger, cfg)
	w.Handle("endless", func(ctx context.Context, _ jobs.Job) error {
		close(started)
		<-ctx.Done() // runs until cancelled
		return ctx.Err()
	})
	id, _, _ := q.Enqueue(t.Context(), "endless", nil)
	stop, stopped := startWorker(t, w)

	<-started
	stop()
	begin := time.Now()
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("Run did not return: the drain timeout didn't cancel the job")
	}
	if took := time.Since(begin); took < cfg.DrainTimeout {
		t.Errorf("Run returned after %s, before the %s drain timeout", took, cfg.DrainTimeout)
	}
	j := jobState(t, pool, id)
	if j.State != "pending" || j.LastError == nil || !strings.Contains(*j.LastError, "context canceled") {
		t.Errorf("job after cancelled drain: state %q, last error %v; want pending with context canceled", j.State, j.LastError)
	}
}

// fakeObserver records what the worker reports, as metrics.Metrics would.
type fakeObserver struct {
	mu       sync.Mutex
	finished []string // "kind:outcome"
	expired  []string // kinds
}

func (f *fakeObserver) JobFinished(kind, outcome string, took time.Duration) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if took < 0 {
		outcome += "(negative duration)"
	}
	f.finished = append(f.finished, kind+":"+outcome)
}

func (f *fakeObserver) LeaseExpired(kind string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.expired = append(f.expired, kind)
}

func (f *fakeObserver) snapshot() (finished, expired []string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	finished = append([]string{}, f.finished...)
	slices.Sort(finished)
	return finished, append([]string{}, f.expired...)
}

func TestWorkerReportsOutcomes(t *testing.T) {
	t.Parallel()
	q, pool := newQueue(t)
	obs := &fakeObserver{}
	cfg := fastConfig
	cfg.Observer = obs
	w := jobs.NewWorker(q, quietLogger, cfg)
	w.Handle("ok", func(context.Context, jobs.Job) error { return nil })
	w.Handle("flaky", func(_ context.Context, j jobs.Job) error {
		if j.Attempt < 2 {
			return errors.New("upstream timeout")
		}
		return nil
	})
	w.Handle("bad", func(context.Context, jobs.Job) error { return jobs.Permanent(errors.New("bad input")) })
	w.Handle("crashed", func(context.Context, jobs.Job) error { return nil })

	ok, _, _ := q.Enqueue(t.Context(), "ok", nil)
	flaky, _, _ := q.Enqueue(t.Context(), "flaky", nil)
	bad, _, _ := q.Enqueue(t.Context(), "bad", nil)
	// A job whose worker "crashed": claimed with a short lease and never reported back.
	crashed, _, _ := q.Enqueue(t.Context(), "crashed", nil, jobs.RunAt(time.Now().Add(-time.Hour)))
	if claimed, err := q.Claim(t.Context(), 1, 200*time.Millisecond); err != nil || len(claimed) != 1 || claimed[0].ID != crashed {
		t.Fatalf("claim: %v %v", claimed, err)
	}
	startWorker(t, w)

	for _, id := range []int64{ok, flaky, crashed} {
		waitFor(t, 5*time.Second, "job done", stateIs(t, pool, id, "done"))
	}
	waitFor(t, 5*time.Second, "job dead", stateIs(t, pool, bad, "dead"))
	waitFor(t, 5*time.Second, "all outcomes reported", func() bool {
		finished, _ := obs.snapshot()
		return len(finished) >= 5
	})

	finished, expired := obs.snapshot()
	want := []string{"bad:dead", "crashed:done", "flaky:done", "flaky:retry", "ok:done"}
	if !slices.Equal(finished, want) {
		t.Errorf("finished = %v, want %v", finished, want)
	}
	if !slices.Equal(expired, []string{"crashed"}) {
		t.Errorf("expired leases = %v, want [crashed]", expired)
	}
}
