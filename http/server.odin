package http

import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Handler_Proc :: #type proc(ctx: rawptr, req: ^Request, res: ^Response)

// A handler plus the state it needs (Odin procs cannot capture). A router/engine passes itself as `ctx`.
Handler :: struct {
	handle: Handler_Proc,
	ctx:    rawptr,
}

Write_Proc :: #type proc(io: rawptr, data: []byte) -> Write_Error

// One client connection: buffered reader, writer, limits.
Conn :: struct {
	rd:          Reader,
	write_proc:  Write_Proc,
	io:          rawptr,
	limits:      Limits,
	stopping:    ^bool, // atomic flag owned by the server; nil when unused (tests)
	waiting:     ^int, // atomic count of accepted connections waiting for a worker; nil when unused (tests)
	served:      int, // requests served on this connection
	remote:      net.Endpoint,
}

// Serve exactly one request. Everything transient is allocated from `alloc` (reset it afterwards).
// Returns whether the connection may be reused.
serve_one :: proc(c: ^Conn, h: Handler, alloc: Allocator) -> (keep_alive: bool) {
	req: Request
	if perr := read_request(&c.rd, &c.limits, &req, alloc); perr != .None {
		if status, ok := parse_error_status(perr); ok {
			write_error_response(c, status, alloc)
		}
		return false
	}
	req._conn = c
	req.remote_addr = c.remote

	res: Response
	response_init(&res, c, &req, alloc)
	req._res = &res
	if h.handle != nil {
		h.handle(h.ctx, &req, &res)
	} else {
		res.status = .Not_Found
	}
	c.served += 1
	if response_end(&res) != .None {return false}
	if res._close || res._close_delimited {return false}
	return request_drain(&req, c.limits.max_drain_bytes)
}

// ---- server ------------------------------------------------------------------------------------

// A zero value is usable: set `address` and `handler`, call `server_listen`. Every field left at 0 gets the
// default shown in README ("Server options"); a negative timeout means "no timeout" (byte limits must be positive).
Server :: struct {
	address:             string, // "host:port", ":port" (all IPv4 interfaces) or "[::1]:port"; used by `server_listen`
	using limits:        Limits,
	read_header_timeout: time.Duration, // whole request head, from its first byte
	read_timeout:        time.Duration, // each wait for body bytes; also the grace before the min body rate (1 KiB/s) applies
	write_timeout:       time.Duration, // grace before the min write rate (1 KiB/s) applies, per 16 KiB piece
	idle_timeout:        time.Duration, // keep-alive socket waiting for the next request
	worker_count:        int, // fixed number of handler threads (one connection each at a time)
	max_pending:         int, // accepted-but-unserved connections before accept() backs off

	handler:             Handler,
	allocator:           Allocator,

	_listener:           net.TCP_Socket,
	_endpoint:           net.Endpoint,
	_stopping:           bool,
	_idle_free:          int, // workers blocked in _next_conn (guarded by _mu)
	_queued:             int, // atomic mirror of len(_queue)
	_evict:              int, // atomic: idle keep-alive connections that should be dropped for queued ones
	_live_workers:       int,
	_started:            bool,
	_mu:                 sync.Mutex,
	_not_empty:          sync.Cond,
	_not_full:           sync.Cond,
	_queue:              [dynamic]net.TCP_Socket,
	_active:             [dynamic]net.TCP_Socket,
	_workers:            [dynamic]^thread.Thread,
	_acceptor:           ^thread.Thread,
}

server_init :: proc(s: ^Server, handler: Handler, allocator := context.allocator) {
	s^ = {}
	s.handler = handler
	s.allocator = allocator
	_apply_defaults(s)
}

// Replace every unset (0) field by its default. Idempotent; called by server_init and server_start.
_apply_defaults :: proc(s: ^Server) {
	if s.allocator.procedure == nil {s.allocator = context.allocator}
	d :: proc(v: ^$T, def: T) {if v^ == 0 {v^ = def}}
	d(&s.max_request_line_bytes, DEFAULT_LIMITS.max_request_line_bytes)
	d(&s.max_header_bytes, DEFAULT_LIMITS.max_header_bytes)
	d(&s.max_body_bytes, DEFAULT_LIMITS.max_body_bytes)
	d(&s.max_drain_bytes, DEFAULT_LIMITS.max_drain_bytes)
	d(&s.read_header_timeout, 10 * time.Second)
	d(&s.read_timeout, 30 * time.Second)
	d(&s.write_timeout, 30 * time.Second)
	d(&s.idle_timeout, 5 * time.Second)
	d(&s.worker_count, 8)
	d(&s.max_pending, 128)
}

// Resolve `s.address` and start serving (see `server_start`). Fails with .Invalid_Argument on a bad address.
server_listen :: proc(s: ^Server) -> net.Network_Error {
	ep: net.Endpoint
	if strings.has_prefix(s.address, ":") {
		port, ok := strconv.parse_int(s.address[1:])
		if !ok || port < 0 || port > 65535 {return net.Listen_Error.Invalid_Argument}
		ep = {net.IP4_Any, port}
	} else {
		ok: bool
		ep, ok = net.parse_endpoint(s.address)
		if !ok {return net.Listen_Error.Invalid_Argument}
	}
	return server_start(s, ep)
}

// Address actually bound (useful when started on port 0).
server_endpoint :: proc(s: ^Server) -> net.Endpoint {
	return s._endpoint
}

// Bind `endpoint`, then start the acceptor and the fixed worker pool. Returns immediately.
server_start :: proc(s: ^Server, endpoint: net.Endpoint) -> net.Network_Error {
	_apply_defaults(s)
	context.allocator = s.allocator
	assert(!s._started)

	listener, err := net.listen_tcp(endpoint)
	if err != nil {return err}
	net.set_option(listener, .Receive_Timeout, 200 * time.Millisecond) // lets accept() notice shutdown
	s._listener = listener
	s._endpoint, _ = net.bound_endpoint(listener)
	s._started = true
	sync.atomic_store(&s._stopping, false) // allows start after shutdown
	sync.atomic_store(&s._evict, 0)
	sync.atomic_store(&s._queued, 0)
	s._idle_free = 0
	s._queue = make([dynamic]net.TCP_Socket, 0, s.max_pending)
	s._active = make([dynamic]net.TCP_Socket, 0, s.worker_count)
	s._workers = make([dynamic]^thread.Thread, 0, s.worker_count)
	s._live_workers = s.worker_count

	for _ in 0 ..< s.worker_count {
		t := thread.create(_worker_main)
		t.data = s
		append(&s._workers, t)
		thread.start(t)
	}
	s._acceptor = thread.create(_acceptor_main)
	s._acceptor.data = s
	thread.start(s._acceptor)
	return nil
}

// Stop accepting, let in-flight requests finish (idle keep-alive connections close at once), and join all
// threads. After `timeout`, remaining sockets are shut down to unblock stuck I/O.
// Returns true if everything finished on its own within `timeout`.
shutdown :: proc(s: ^Server, timeout: time.Duration) -> (clean: bool) {
	if !s._started {return true}
	context.allocator = s.allocator
	sync.atomic_store(&s._stopping, true)

	thread.join(s._acceptor)
	thread.destroy(s._acceptor)
	net.close(s._listener)

	sync.cond_broadcast(&s._not_empty)
	deadline := time.tick_add(time.tick_now(), timeout)
	clean = true
	for sync.atomic_load(&s._live_workers) > 0 {
		if time.tick_diff(time.tick_now(), deadline) <= 0 {
			clean = false
			sync.mutex_lock(&s._mu)
			for sock in s._active {net.shutdown(sock, .Both)}
			for sock in s._queue {net.shutdown(sock, .Both)}
			sync.mutex_unlock(&s._mu)
			break
		}
		sync.cond_broadcast(&s._not_empty)
		time.sleep(2 * time.Millisecond)
	}
	for t in s._workers {
		thread.join(t)
		thread.destroy(t)
	}
	delete(s._workers)
	delete(s._queue)
	delete(s._active)
	s._started = false
	return
}

_accept_error_transient :: proc(e: net.Accept_Error) -> bool {
	#partial switch e {
	case .Timeout, .Would_Block, .Interrupted, .Aborted: return true
	}
	return false
}

_acceptor_main :: proc(t: ^thread.Thread) {
	s := cast(^Server)t.data
	context.allocator = s.allocator
	for !sync.atomic_load(&s._stopping) {
		client, src, err := net.accept_tcp(s._listener)
		if err != nil {
			if !_accept_error_transient(err) {time.sleep(10 * time.Millisecond)}
			continue
		}
		_ = src
		sync.mutex_lock(&s._mu)
		for len(s._queue) >= s.max_pending && !sync.atomic_load(&s._stopping) {
			sync.cond_wait_with_timeout(&s._not_full, &s._mu, 100 * time.Millisecond)
		}
		if sync.atomic_load(&s._stopping) && len(s._queue) >= s.max_pending {
			sync.mutex_unlock(&s._mu)
			net.close(client)
			break
		}
		append(&s._queue, client)
			sync.atomic_store(&s._queued, len(s._queue))
		// nobody is free to take it: ask one idle keep-alive connection to give up its worker
		if s._idle_free == 0 {sync.atomic_add(&s._evict, 1)}
		sync.mutex_unlock(&s._mu)
		sync.cond_signal(&s._not_empty)
	}
}

_next_conn :: proc(s: ^Server) -> (sock: net.TCP_Socket, ok: bool) {
	sync.mutex_lock(&s._mu)
	defer sync.mutex_unlock(&s._mu)
	s._idle_free += 1
	for len(s._queue) == 0 {
		if sync.atomic_load(&s._stopping) {
			s._idle_free -= 1
			return {}, false
		}
		sync.cond_wait_with_timeout(&s._not_empty, &s._mu, 100 * time.Millisecond)
	}
	s._idle_free -= 1
	sock = s._queue[0]
	ordered_remove(&s._queue, 0)
	sync.atomic_store(&s._queued, len(s._queue))
	if sync.atomic_load(&s._evict) > len(s._queue) {sync.atomic_store(&s._evict, len(s._queue))} // drop stale tokens
	append(&s._active, sock)
	sync.cond_signal(&s._not_full)
	return sock, true
}

_worker_main :: proc(t: ^thread.Thread) {
	s := cast(^Server)t.data
	context.allocator = s.allocator
	defer sync.atomic_sub(&s._live_workers, 1)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, s.allocator, s.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	for {
		sock, ok := _next_conn(s)
		if !ok {break}
		_serve_socket(s, sock, alloc)
		// unregister before closing so a forced shutdown can never touch a reused fd number
		sync.mutex_lock(&s._mu)
		for a, i in s._active {
			if a == sock {unordered_remove(&s._active, i);break}
		}
		sync.mutex_unlock(&s._mu)
		net.close(sock)
	}
}

Sock_IO :: struct {
	s:       ^Server,
	sock:    net.TCP_Socket,
	phase:   Phase,
	valid:   bool,
	started: time.Tick,
	cur:     time.Duration,
	evicted:    bool, // connection ended by eviction/idle timeout/shutdown: nothing left to drain
	in_body:    bool, // per request: first body read seen
	win_start:  time.Tick, // sliding window for the minimum body rate
	win_bytes:  int,
}

// A body slower than this (after a read_timeout grace period) is cut off: stops 1-byte-per-interval slow-POST.
MIN_BODY_RATE :: 1024 // bytes per second

// An idle keep-alive connection is never evicted before this age, so quick follow-up requests still reuse it.
IDLE_EVICT_FLOOR :: 100 * time.Millisecond

_set_recv_timeout :: proc(io: ^Sock_IO, d: time.Duration) {
	if d != io.cur {
		net.set_option(io.sock, .Receive_Timeout, d)
		io.cur = d
	}
}

_sock_read :: proc(rawio: rawptr, buf: []byte, phase: Phase) -> (int, Io_Error) {
	io := cast(^Sock_IO)rawio
	s := io.s
	if !io.valid || io.phase != phase {
		io.phase, io.valid, io.started = phase, true, time.tick_now()
	}
	limit: time.Duration
	switch phase {
	case .Idle: limit = s.idle_timeout
	case .Head: limit = s.read_header_timeout
	case .Body: limit = s.read_timeout
	}
	if phase == .Body && !io.in_body {
		io.in_body, io.win_start, io.win_bytes = true, time.tick_now(), 0
	}
	for {
		stopping := sync.atomic_load(&s._stopping)
		slice := 250 * time.Millisecond
		if limit > 0 {
			remaining := limit - time.tick_diff(io.started, time.tick_now())
			if remaining <= 0 {io.evicted = phase == .Idle;return 0, .Timeout}
			slice = min(slice, remaining)
		}
		if phase == .Idle && stopping {slice = 5 * time.Millisecond} // one last look for a request already sent
		if phase == .Idle {slice = min(slice, 10 * time.Millisecond)} // poll for eviction tokens
		slice = max(slice, time.Millisecond)
		_set_recv_timeout(io, slice)

		n, err := net.recv_tcp(io.sock, buf)
		switch err {
		case .None:
			if phase == .Body {
				io.started = time.tick_now()
				io.win_bytes += n
				// sliding window: bytes sent early cannot buy a later trickle
				if elapsed := time.tick_diff(io.win_start, io.started); limit > 0 && elapsed >= limit {
					if i64(io.win_bytes) * i64(time.Second) < i64(elapsed) * MIN_BODY_RATE {return 0, .Timeout}
					io.win_start, io.win_bytes = io.started, 0
				}
			}
			return n, .None
		case .Timeout, .Would_Block, .Interrupted:
			if phase == .Idle {
				if stopping {io.evicted = true;return 0, .Closed}
				if time.tick_diff(io.started, time.tick_now()) >= IDLE_EVICT_FLOOR {
					if tok := sync.atomic_load(&s._evict); tok > 0 {
						if _, won := sync.atomic_compare_exchange_strong(&s._evict, tok, tok - 1); won {io.evicted = true;return 0, .Closed}
					}
				}
			}
		case .Connection_Closed, .Not_Connected:
			return 0, .Closed
		case .Network_Unreachable, .Insufficient_Resources, .Invalid_Argument, .Unknown:
			return 0, .Other
		}
	}
}

// Sends in 16 KiB pieces; each piece must sustain MIN_BODY_RATE once it has been pending longer than
// write_timeout, so a reader draining a few bytes per interval cannot pin the worker (SO_SNDTIMEO is per syscall).
_sock_write :: proc(rawio: rawptr, data: []byte) -> Write_Error {
	io := cast(^Sock_IO)rawio
	limit := io.s.write_timeout
	win_start, win_bytes := time.tick_now(), 0 // sliding window over the whole write, not per piece
	for rest := data; len(rest) > 0; {
		piece := rest[:min(len(rest), 16 * 1024)]
		for off := 0; off < len(piece); {
			n, err := net.send_tcp(io.sock, piece[off:])
			off += n
			win_bytes += n
			#partial switch err {
			case .None:
				if n == 0 {return .Other}
			case .Timeout, .Would_Block, .Interrupted:
			case .Connection_Closed, .Not_Connected: return .Closed
			case: return .Other
			}
			if elapsed := time.tick_diff(win_start, time.tick_now()); limit > 0 && elapsed >= limit {
				if i64(win_bytes) * i64(time.Second) < i64(elapsed) * MIN_BODY_RATE {return .Timeout}
				win_start, win_bytes = time.tick_now(), 0
			}
		}
		rest = rest[len(piece):]
	}
	return .None
}

_serve_socket :: proc(s: ^Server, sock: net.TCP_Socket, alloc: Allocator) {
	io := Sock_IO{s = s, sock = sock, cur = -1}
	net.set_option(sock, .Send_Timeout, 250 * time.Millisecond) // slice; the total deadline lives in _sock_write
	net.set_option(sock, .TCP_Nodelay, true) // streamed chunks must not wait on Nagle + delayed ACK

	c: Conn
	reader_init(&c.rd, _sock_read, &io, s.allocator)
	defer reader_destroy(&c.rd)
	c.write_proc = _sock_write
	c.io = &io
	c.limits = s.limits
	c.stopping = &s._stopping
	c.waiting = &s._queued
	c.remote, _ = net.peer_endpoint(sock)

	keep := true
	for keep {
		io.valid, io.in_body = false, false
		keep = serve_one(&c, s.handler, alloc)
		mem.free_all(alloc)
		free_all(context.temp_allocator) // handlers may use temp memory freely; it never carries over
		if sync.atomic_load(&s._stopping) {break}
	}

	if io.evicted {return} // a quiet keep-alive connection: no error response can be lost, skip the 100 ms linger

	// Half-close and swallow a little leftover input (<= 100 ms, 64 KiB in total) so an early error response
	// is not lost to a TCP reset, without letting a trickling client pin the worker.
	net.shutdown(sock, .Send)
	net.set_option(sock, .Receive_Timeout, 25 * time.Millisecond)
	junk: [1024]byte
	start := time.tick_now()
	for drained := 0; drained < 64 * 1024 && time.tick_diff(start, time.tick_now()) < 100 * time.Millisecond; {
		n, err := net.recv_tcp(sock, junk[:])
		if n <= 0 || err != nil {break}
		drained += n
	}
}
