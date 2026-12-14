// Command ledgerd serves the ledger over HTTP (DESIGN §5.3.4). Time is whole
// seconds (ledger.UnixClock, monotonic); a sweeper goroutine periodically
// expires holds whose deadline has passed (Expire is not exposed over HTTP).
//
// Note: HOLD_TTL is 3 logical time units, i.e. 3 seconds with the production clock.
//
// Initial balances are bounded: their total must not exceed MaxTotalSupply
// (= ledger.MaxTotalSupply, checked by parseAccounts and ledger.NewChecked).
// Since every operation conserves the total (DESIGN §4.3), no balance or the
// fee pool can then exceed it, so int64 arithmetic cannot overflow.
package main

import (
	"cmp"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"example.com/ledger/httpapi"
	"example.com/ledger/ledger"
)

// MaxTotalSupply bounds the sum of the initial balances (1e15); it is the
// ledger's own bound, which ledger.NewChecked enforces again.
const MaxTotalSupply = ledger.MaxTotalSupply

// ShutdownTimeout bounds how long a graceful shutdown waits for in-flight
// requests; connections still open after it are closed forcibly.
const ShutdownTimeout = 10 * time.Second

// Server timeouts: ReadHeaderTimeout bounds reading the request line and
// headers, ReadTimeout the whole request including its body (a client that
// trickles the body is cut off), IdleTimeout a keep-alive connection
// waiting for the next request.
const (
	ReadHeaderTimeout = 5 * time.Second
	ReadTimeout       = 10 * time.Second
	IdleTimeout       = 60 * time.Second
)

func parseAccounts(s string) (map[string]int64, error) {
	out := map[string]int64{}
	var total int64
	for _, part := range strings.Split(s, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		name, bal, ok := strings.Cut(part, "=")
		if !ok || !httpapi.ValidAccountID(name) {
			return nil, fmt.Errorf("bad account %q (want name=balance, name matching [a-z0-9_-]{1,32})", part)
		}
		n, err := strconv.ParseInt(bal, 10, 64)
		if err != nil || n < 0 || n > MaxTotalSupply {
			return nil, fmt.Errorf("bad balance in %q (want an integer in [0, %d])", part, MaxTotalSupply)
		}
		if _, dup := out[name]; dup {
			return nil, fmt.Errorf("duplicate account %q", name)
		}
		if total += n; total > MaxTotalSupply { // no overflow: both terms <= 1e15
			return nil, fmt.Errorf("total initial balance exceeds %d", MaxTotalSupply)
		}
		out[name] = n
	}
	return out, nil
}

// sweep runs svc.SweepExpired every interval until ctx is done.
func sweep(ctx context.Context, svc *ledger.Service, interval time.Duration, logf func(string, ...any)) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			for _, r := range svc.SweepExpired() {
				if r.Hold != nil {
					logf("sweeper: %s %s key=%s", r.Outcome, r.Reason, r.Hold.Key)
				}
			}
		}
	}
}

// config is everything run needs; tests substitute the clock, the listener
// and the handler wrapper.
type config struct {
	Listener net.Listener     // where to serve (run closes it)
	Accounts map[string]int64 // initial balances
	Sweep    time.Duration    // sweeper interval (> 0)
	Clock    ledger.Clock     // production: ledger.NewUnixClock()
	Logf     func(string, ...any)
	// Wrap, if set, wraps the HTTP handler (tests use it to hold requests in flight).
	Wrap func(http.Handler) http.Handler
	// ShutdownTimeout and ReadTimeout override the defaults of the same
	// name when > 0 (tests shorten them).
	ShutdownTimeout time.Duration
	ReadTimeout     time.Duration
}

// run serves the ledger and runs the sweeper until ctx is done, then shuts
// down gracefully: it stops accepting connections, waits (at most
// ShutdownTimeout) for in-flight requests to finish, closes whatever is still
// open after that, stops the sweeper and returns. If serving fails on its
// own, every open connection is closed and the serve error is returned. A
// shutdown that had to close connections forcibly returns an error too.
func run(ctx context.Context, cfg config) error {
	if cfg.Listener == nil || cfg.Clock == nil {
		if cfg.Listener != nil {
			cfg.Listener.Close()
		}
		return errors.New("ledgerd: listener and clock are required")
	}
	if cfg.Sweep <= 0 {
		cfg.Listener.Close()
		return fmt.Errorf("ledgerd: sweep interval must be > 0, got %v", cfg.Sweep)
	}
	svc, err := ledger.NewChecked(cfg.Accounts, cfg.Clock)
	if err != nil {
		cfg.Listener.Close()
		return fmt.Errorf("ledgerd: %w", err)
	}
	logf := cfg.Logf
	if logf == nil {
		logf = func(string, ...any) {}
	}
	shutdownTimeout := cmp.Or(cfg.ShutdownTimeout, ShutdownTimeout)
	var h http.Handler = httpapi.New(svc)
	if cfg.Wrap != nil {
		h = cfg.Wrap(h)
	}
	srv := &http.Server{
		Handler:           h,
		ReadHeaderTimeout: ReadHeaderTimeout,
		ReadTimeout:       cmp.Or(cfg.ReadTimeout, ReadTimeout),
		IdleTimeout:       IdleTimeout,
	}

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		sweep(ctx, svc, cfg.Sweep, logf)
	}()

	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.Serve(cfg.Listener) }() // Serve closes the listener
	logf("ledgerd listening on %s (accounts %v, sweep %v)", cfg.Listener.Addr(), cfg.Accounts, cfg.Sweep)

	select {
	case err = <-serveErr: // serving failed: drop the connections still open
		srv.Close()
	case <-ctx.Done():
		shutdown, cancelShutdown := context.WithTimeout(context.Background(), shutdownTimeout)
		err = srv.Shutdown(shutdown) // waits for in-flight requests
		cancelShutdown()
		if err != nil {
			srv.Close() // timed out: close the connections still in flight
			err = fmt.Errorf("ledgerd: graceful shutdown did not finish within %v; closed remaining connections: %w", shutdownTimeout, err)
		}
		if serr := <-serveErr; !errors.Is(serr, http.ErrServerClosed) && err == nil {
			err = serr
		}
	}
	cancel()
	wg.Wait()
	if errors.Is(err, http.ErrServerClosed) {
		err = nil
	}
	return err
}

// parseFlags parses the command line into a config without a listener.
func parseFlags(args []string, stderr io.Writer) (addr string, cfg config, err error) {
	fs := flag.NewFlagSet("ledgerd", flag.ContinueOnError)
	fs.SetOutput(stderr)
	fs.StringVar(&addr, "addr", ":8080", "listen address")
	accounts := fs.String("accounts", "alice=100,bob=50,carol=0", "initial accounts name=balance,... (total <= 1e15)")
	fs.DurationVar(&cfg.Sweep, "sweep", time.Second, "sweeper interval (> 0)")
	if err = fs.Parse(args); err != nil {
		return "", config{}, err
	}
	if fs.NArg() > 0 {
		return "", config{}, fmt.Errorf("unexpected arguments %q", fs.Args())
	}
	if cfg.Sweep <= 0 {
		return "", config{}, fmt.Errorf("-sweep must be > 0, got %v", cfg.Sweep)
	}
	if cfg.Accounts, err = parseAccounts(*accounts); err != nil {
		return "", config{}, err
	}
	return addr, cfg, nil
}

func main() {
	addr, cfg, err := parseFlags(os.Args[1:], os.Stderr)
	if err != nil {
		if errors.Is(err, flag.ErrHelp) {
			os.Exit(0)
		}
		log.Print(err)
		os.Exit(2)
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatal(err)
	}
	cfg.Listener, cfg.Clock, cfg.Logf = ln, ledger.NewUnixClock(), log.Printf
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, cfg); err != nil {
		log.Fatal(err)
	}
}
