#+test
package http

import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ---- helpers ---------------------------------------------------------------------------------

Mem_IO :: struct {
	input: []byte,
	pos:   int,
	step:  int, // max bytes per read (to exercise fragmentation)
	out:   [dynamic]byte,
}

mem_read :: proc(io: rawptr, buf: []byte, phase: Phase) -> (int, Io_Error) {
	m := cast(^Mem_IO)io
	if m.pos >= len(m.input) {return 0, .Closed}
	n := min(len(buf), len(m.input) - m.pos, m.step if m.step > 0 else max(int))
	copy(buf, m.input[m.pos:][:n])
	m.pos += n
	return n, .None
}

// Parse a head from `raw` byte-by-byte (worst-case fragmentation).
parse_str :: proc(raw: string, lim := DEFAULT_LIMITS) -> (req: Request, err: Parse_Error) {
	lim := lim
	io := new(Mem_IO, context.temp_allocator)
	io.input = transmute([]byte)raw
	io.step = 1
	rd := new(Reader, context.temp_allocator)
	reader_init(rd, mem_read, io, context.temp_allocator)
	err = read_request(rd, &lim, &req, context.temp_allocator)
	return
}

expect_err :: proc(t: ^testing.T, raw: string, want: Parse_Error, loc := #caller_location) {
	_, err := parse_str(raw)
	testing.expect_value(t, err, want, loc)
}

// ---- status / headers --------------------------------------------------------------------------

@(test)
test_status_reasons :: proc(t: ^testing.T) {
	testing.expect_value(t, status_reason(.OK), "OK")
	testing.expect_value(t, status_reason(.Content_Too_Large), "Content Too Large")
	testing.expect_value(t, status_reason(Status(511)), "Network Authentication Required")
	testing.expect_value(t, status_reason(Status(100)), "Continue")
	testing.expect_value(t, status_reason(Status(999)), "")
	testing.expect_value(t, status_reason(Status(0)), "")
	testing.expect(t, status_forbids_body(.No_Content) && status_forbids_body(.Not_Modified) && status_forbids_body(.Continue))
	testing.expect(t, !status_forbids_body(.OK))
}

@(test)
test_headers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h: Headers
	headers_init(&h, context.temp_allocator)
	headers_add(&h, "Set-Cookie", "a=1")
	headers_add(&h, "set-cookie", "b=2")
	headers_add(&h, "Content-Type", "text/plain")

	v, ok := headers_get(h, "SET-COOKIE")
	testing.expect(t, ok && v == "a=1")
	testing.expect_value(t, len(headers_get_all(h, "Set-Cookie")), 2)
	testing.expect(t, headers_has(h, "content-type"))

	headers_set(&h, "SET-cookie", "c=3")
	all := headers_get_all(h, "set-cookie")
	testing.expect(t, len(all) == 1 && all[0] == "c=3")

	testing.expect_value(t, headers_delete(&h, "CONTENT-TYPE"), 1)
	testing.expect(t, !headers_has(h, "content-type"))
	testing.expect_value(t, headers_delete(&h, "nope"), 0)
}

// ---- request line ------------------------------------------------------------------------------

@(test)
test_basic_get :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("GET /a%20b/c?x=1&y=%41 HTTP/1.1\r\nHost: example.com:8080\r\nUser-Agent: t\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.method, Method.GET)
	testing.expect_value(t, req.version, Version.HTTP_1_1)
	testing.expect_value(t, req.raw_path, "/a%20b/c")
	testing.expect_value(t, req.path, "/a b/c")
	testing.expect_value(t, req.raw_query, "x=1&y=%41")
	testing.expect_value(t, req.host, "example.com:8080")
	testing.expect(t, req.keep_alive)
	ua, _ := headers_get(req.headers, "user-agent")
	testing.expect_value(t, ua, "t")
}

@(test)
test_methods :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for m in ([]string{"GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "TRACE", "PATCH"}) {
		req, err := parse_str(tprintf_req(m, "/"))
		testing.expect_value(t, err, Parse_Error.None)
		testing.expect_value(t, req.method_raw, m)
		testing.expect(t, req.method != .Custom)
	}
	req, err := parse_str("M-SEARCH.v2 / HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.method, Method.Custom)
	testing.expect_value(t, req.method_raw, "M-SEARCH.v2")
	expect_err(t, "G(T / HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
}

tprintf_req :: proc(method, target: string) -> string {
	return concat3(method, " ", target, " HTTP/1.1\r\nHost: a\r\n\r\n")
}

concat3 :: proc(a, b, c, d: string) -> string {
	buf := make([]byte, len(a) + len(b) + len(c) + len(d), context.temp_allocator)
	n := copy(buf, a)
	n += copy(buf[n:], b)
	n += copy(buf[n:], c)
	copy(buf[n:], d)
	return string(buf)
}

@(test)
test_target_forms :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.target_form, Target_Form.Asterisk)

	expect_err(t, "GET * HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)

	req, err = parse_str("GET http://Example.com:81/p/q?z=1 HTTP/1.1\r\nHost: other\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.target_form, Target_Form.Absolute)
	testing.expect_value(t, req.host, "Example.com:81")
	testing.expect_value(t, req.path, "/p/q")
	testing.expect_value(t, req.raw_query, "z=1")

	req, err = parse_str("GET http://example.com HTTP/1.1\r\nHost: example.com\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.path, "/")

	req, err = parse_str("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.target_form, Target_Form.Authority)

	expect_err(t, "CONNECT example.com HTTP/1.1\r\nHost: example.com\r\n\r\n", .Bad_Request)
	expect_err(t, "GET ftp://x/ HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET nonsense HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a#frag HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a%zz HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a%00 HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a%4 HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a\x01b HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
}

@(test)
test_request_line_syntax :: proc(t: ^testing.T) {
	expect_err(t, "GET  / HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request) // double SP
	expect_err(t, "GET /\r\nHost: a\r\n\r\n", .Bad_Request) // HTTP/0.9 style
	expect_err(t, "GET / HTTP/1.1 x\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / http/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/2.0\r\nHost: a\r\n\r\n", .Version_Not_Supported)
	expect_err(t, "GET / HTTP/0.9\r\nHost: a\r\n\r\n", .Version_Not_Supported)
}

@(test)
test_versions_and_keepalive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("GET / HTTP/1.0\r\n\r\n") // no Host needed on 1.0
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.version, Version.HTTP_1_0)
	testing.expect(t, !req.keep_alive)

	req, _ = parse_str("GET / HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n")
	testing.expect(t, req.keep_alive)
	req, _ = parse_str("GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
	testing.expect(t, !req.keep_alive)
	req, _ = parse_str("GET / HTTP/1.1\r\nHost: a\r\nConnection: te, Close\r\n\r\n")
	testing.expect(t, !req.keep_alive)
	req, err = parse_str("GET / HTTP/1.9\r\nHost: a\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.version, Version.HTTP_1_1)
	req, _ = parse_str("\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n") // leading blank lines tolerated
	testing.expect_value(t, req.method, Method.GET)
}

// ---- headers / smuggling syntax ----------------------------------------------------------------

@(test)
test_header_syntax_rejections :: proc(t: ^testing.T) {
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX : v\r\n\r\n", .Bad_Request) // space before colon
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX\t: v\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\r\n folded\r\n\r\n", .Bad_Request) // obs-fold
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\r\n\tfolded\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\rY: w\r\n\r\n", .Bad_Request) // bare CR
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\nY: w\r\n\r\n", .Bad_Request) // bare LF
	expect_err(t, "GET / HTTP/1.1\nHost: a\n\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\x00w\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\n: v\r\n\r\n", .Bad_Request) // empty name
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nNoColon\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: \x01\r\n\r\n", .Bad_Request)
}

@(test)
test_header_whitespace_trim :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("GET / HTTP/1.1\r\nHost:   a  \r\nX-Empty:\r\nX-Tab:\tv\t\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.host, "a")
	v, ok := headers_get(req.headers, "x-empty")
	testing.expect(t, ok && v == "")
	v, _ = headers_get(req.headers, "x-tab")
	testing.expect_value(t, v, "v")
}

@(test)
test_host_validation :: proc(t: ^testing.T) {
	expect_err(t, "GET / HTTP/1.1\r\n\r\n", .Bad_Request) // missing
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .Bad_Request) // duplicate
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nhost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost:\r\n\r\n", .Bad_Request) // empty
	expect_err(t, "GET / HTTP/1.1\r\nHost: a b\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: u@a\r\n\r\n", .Bad_Request) // userinfo
	expect_err(t, "GET / HTTP/1.1\r\nHost: a/b\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a:80x\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: [::1\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n", .Bad_Request)
	for ok in ([]string{"a", "a.b-c.d", "a:1", "127.0.0.1:8080", "[::1]", "[::1]:80", "a:"}) {
		_, err := parse_str(concat3("GET / HTTP/1.1\r\nHost: ", ok, "\r\n\r\n", ""))
		testing.expect_value(t, err, Parse_Error.None)
	}
	free_all(context.temp_allocator)
}

// ---- limits ------------------------------------------------------------------------------------

@(test)
test_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lim := DEFAULT_LIMITS
	lim.max_request_line_bytes = 32
	lim.max_header_bytes = 120

	long_path := make([]byte, 100, context.temp_allocator)
	for &b in long_path {b = 'a'}
	// terminated long request line
	_, err := parse_str(concat3("GET /", string(long_path), " HTTP/1.1\r\nHost: a\r\n\r\n", ""), lim)
	testing.expect_value(t, err, Parse_Error.URI_Too_Long)
	// unterminated long request line is rejected without waiting for CRLF
	_, err = parse_str(concat3("GET /", string(long_path), "", ""), lim)
	testing.expect_value(t, err, Parse_Error.URI_Too_Long)
	// too many header bytes
	_, err = parse_str(concat3("GET / HTTP/1.1\r\nHost: a\r\nX: ", string(long_path), "\r\n\r\n", ""), lim)
	testing.expect_value(t, err, Parse_Error.Header_Too_Large)
	// unterminated oversized header block
	_, err = parse_str(concat3("GET / HTTP/1.1\r\nHost: a\r\nX: ", string(long_path), "", ""), lim)
	testing.expect_value(t, err, Parse_Error.Header_Too_Large)
	// exactly at the request-line limit passes
	_, err = parse_str("GET /aaaaaaaaaaaaaaaaaa HTTP/1.1\r\nHost: a\r\n\r\n", lim) // 32 chars
	testing.expect_value(t, err, Parse_Error.None)
}

@(test)
test_eof_and_garbage_never_panic :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// truncated at every possible point
	full := "POST /x?y=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\n"
	for i in 0 ..< len(full) {
		_, err := parse_str(full[:i])
		testing.expect(t, err != .None)
	}
	// byte soup
	for i in 0 ..< 256 {
		b := [3]byte{byte(i), '\r', '\n'}
		parse_str(string(b[:]))
	}
	parse_str("\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n")
}

@(test)
test_percent_decode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s, ok := percent_decode("/a%2Fb%7e%C3%A9")
	testing.expect(t, ok)
	testing.expect_value(t, s, "/a/b~é")
	_, ok = percent_decode("%")
	testing.expect(t, !ok)
	_, ok = percent_decode("%0")
	testing.expect(t, !ok)
	_, ok = percent_decode("%g0")
	testing.expect(t, !ok)
	s, ok = percent_decode("%41")
	testing.expect(t, ok && s == "A")
}

// ---- connection-level helpers ------------------------------------------------------------------

mem_write :: proc(io: rawptr, data: []byte) -> Write_Error {
	m := cast(^Mem_IO)io
	append(&m.out, ..data)
	return .None
}

// Echo handler: POST/PUT bodies come back; path /stream streams 3 chunks; /nocontent is 204; /304 is 304.
test_handler :: proc(ctx: rawptr, req: ^Request, res: ^Response) {
	switch req.path {
	case "/stream":
		response_write_chunk(res, transmute([]byte)string("one"))
		response_write_chunk(res, transmute([]byte)string("two"))
		response_write_chunk(res, transmute([]byte)string("three"))
	case "/nocontent":
		res.status = .No_Content
		response_write_string(res, "ignored")
	case "/304":
		res.status = .Not_Modified
		headers_set(&res.headers, "ETag", "\"x\"")
	case "/ignore": // does not read the body
		response_write_string(res, "ok")
	case "/read-after-head": // streams first, then reads the body (Expect: 100-continue must not be sent mid-stream)
		response_write_chunk(res, transmute([]byte)string("a"))
		tmp: [8]byte
		request_read(req, tmp[:])
		response_write_chunk(res, transmute([]byte)string("b"))
	case "/reset":
		res.status = .Reset_Content
		response_write_string(res, "ignored")
	case "/connect-ok":
		response_write_string(res, "")
	case "/inject":
		headers_set(&res.headers, "X-Bad", "a\r\nInjected: 1")
		response_write_string(res, "ok")
	case:
		body, err := request_read_body(req)
		if err != .None {
			res.status = .Bad_Request
			return
		}
		headers_set(&res.headers, "X-Trailers", "1" if len(req.trailers.list) > 0 else "0")
		response_write(res, body)
	}
}

// Feed `input` through the server loop; returns everything written.
run_conn :: proc(input: string, step := 0, lim := DEFAULT_LIMITS) -> string {
	io := new(Mem_IO, context.temp_allocator)
	io.input = transmute([]byte)input
	io.step = step
	io.out = make([dynamic]byte, context.temp_allocator)
	c := new(Conn, context.temp_allocator)
	reader_init(&c.rd, mem_read, io, context.temp_allocator)
	c.write_proc = mem_write
	c.io = io
	c.limits = lim
	for serve_one(c, Handler{test_handler, nil}, context.temp_allocator) {}
	return string(io.out[:])
}

expect_contains :: proc(t: ^testing.T, hay, needle: string, loc := #caller_location) {
	testing.expectf(t, strings.contains(hay, needle), "missing %q in %q", needle, hay, loc = loc)
}

expect_status :: proc(t: ^testing.T, out: string, line: string, loc := #caller_location) {
	testing.expectf(t, strings.has_prefix(out, line), "want prefix %q, got %q", line, out, loc = loc)
}

// ---- body framing ------------------------------------------------------------------------------

@(test)
test_content_length_body :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for step in ([]int{0, 1, 3}) {
		out := run_conn("POST /e HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello", step)
		expect_status(t, out, "HTTP/1.1 200 OK\r\n")
		expect_contains(t, out, "Content-Length: 5\r\n")
		expect_contains(t, out, "\r\n\r\nhello")
	}
}

@(test)
test_chunked_body :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := "POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n" +
	       "5;ext=1\r\nhello\r\n6 ; x\r\n world\r\nA\r\n0123456789\r\n0\r\nTrail: v\r\n\r\n"
	for step in ([]int{0, 1, 7}) {
		out := run_conn(raw, step)
		expect_status(t, out, "HTTP/1.1 200 OK\r\n")
		expect_contains(t, out, "X-Trailers: 1\r\n")
		expect_contains(t, out, "\r\n\r\nhello world0123456789")
	}
	// uppercase TE value, empty body
	out := run_conn("POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n0\r\n\r\n")
	expect_contains(t, out, "Content-Length: 0\r\n")
}

@(test)
test_chunked_malformed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pre := "POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"
	bad := []string{
		"zz\r\nhello\r\n0\r\n\r\n", // non-hex
		"5\r\nhelloXX0\r\n\r\n", // bad CRLF after data
		"5\nhello\r\n0\r\n\r\n", // bare LF
		"\r\n0\r\n\r\n", // empty size
		"fffffffffffffffff\r\n", // overflow-length size
		"-1\r\n", // sign
		"5\r\nhel", // truncated
	}
	for b in bad {
		out := run_conn(concat3(pre, b, "", ""))
		expect_status(t, out, "HTTP/1.1 400 Bad Request\r\n") // handler maps body errors to 400
	}
}

@(test)
test_smuggling_rejected :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := []string{
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\nabcde",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4, 5\r\n\r\nabcde",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +4\r\n\r\nabcd",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4a\r\n\r\nabcd",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length:\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: identity\r\n\r\n",
		"POST / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: a\r\nX : y\r\n\r\n",
	}
	for c, i in cases {
		out := run_conn(c)
		if i != 8 {expect_status(t, out, "HTTP/1.1 400 Bad Request\r\n")}
		expect_contains(t, out, "Connection: close\r\n")
		testing.expectf(t, !strings.contains(out, "200 OK"), "processed %q", c)
	}
	// unsupported codings are 501, not smuggled through
	expect_status(t, run_conn(cases[8]), "HTTP/1.1 501 Not Implemented\r\n")
	// a second request hidden after a rejected one is never processed
	out := run_conn("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\nGET /e HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, strings.count(out, "HTTP/1.1"), 1)
}

@(test)
test_limit_statuses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lim := DEFAULT_LIMITS
	lim.max_request_line_bytes = 40
	lim.max_header_bytes = 100
	lim.max_body_bytes = 10
	expect_status(t, run_conn("GET /aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HTTP/1.1\r\nHost: a\r\n\r\n", 0, lim), "HTTP/1.1 414 URI Too Long\r\n")
	expect_status(t, run_conn("GET / HTTP/1.1\r\nHost: a\r\nX: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n\r\n", 0, lim), "HTTP/1.1 431 Request Header Fields Too Large\r\n")
	expect_status(t, run_conn("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 11\r\n\r\n01234567890", 0, lim), "HTTP/1.1 413 Content Too Large\r\n")
	expect_status(t, run_conn("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n012345\r\n6\r\n012345\r\n0\r\n\r\n", 0, lim), "HTTP/1.1 400 Bad Request\r\n") // handler sees Body_Too_Large -> 400
	expect_status(t, run_conn("GET / HTTP/2.0\r\nHost: a\r\n\r\n"), "HTTP/1.1 505 HTTP Version Not Supported\r\n")
}

@(test)
test_expect_continue :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("POST /e HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi")
	expect_status(t, out, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "\r\n\r\nhi")
	// handler that never reads the body: no 100, connection closed
	out = run_conn("POST /ignore HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "Connection: close\r\n")
	// unknown expectation
	expect_status(t, run_conn("POST /e HTTP/1.1\r\nHost: a\r\nExpect: magic\r\nContent-Length: 2\r\n\r\nhi"), "HTTP/1.1 417 Expectation Failed\r\n")
}

@(test)
test_upgrade_connect_premature_bytes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect_status(t, run_conn("CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n"), "HTTP/1.1 400 Bad Request\r\n")
	expect_status(t, run_conn("GET / HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: foo\r\n\r\nrawbytes"), "HTTP/1.1 400 Bad Request\r\n")
	// without premature bytes it is an ordinary request, but the connection is not kept
	out := run_conn("GET /ignore HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: foo\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "Connection: close\r\n")
}

@(test)
test_protocol_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// 100 Continue must never be injected after the response head went out
	out := run_conn("POST /read-after-head HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
	testing.expect(t, !strings.contains(out, "100 Continue"))

	// 2xx to CONNECT carries no Content-Length / Transfer-Encoding (RFC 9110 §9.3.6)
	out = run_conn("CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	testing.expect(t, !strings.contains(out, "Content-Length") && !strings.contains(out, "Transfer-Encoding"))

	// 205 never carries content
	out = run_conn("GET /reset HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 205 Reset Content\r\n")
	expect_contains(t, out, "Content-Length: 0\r\n")
	testing.expect(t, !strings.contains(out, "ignored"))

	// absolute-form: the target authority wins and Host is rewritten to match
	req, err := parse_str("GET http://a.com/ HTTP/1.1\r\nHost: evil.com\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	h, _ := headers_get(req.headers, "host")
	testing.expect_value(t, h, "a.com")

	// Upgrade without Connection: upgrade is ignored, so pipelining continues
	out = run_conn("GET /ignore HTTP/1.1\r\nHost: a\r\nUpgrade: foo\r\n\r\nGET /ignore HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, strings.count(out, "HTTP/1.1 200 OK"), 2)

	// chunk-size line grammar
	pre := "POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"
	for b in ([]string{"5 \r\nhello\r\n0\r\n\r\n", "5;\x01x\r\nhello\r\n0\r\n\r\n", "5 x\r\nhello\r\n0\r\n\r\n"}) {
		expect_status(t, run_conn(concat3(pre, b, "", "")), "HTTP/1.1 400 Bad Request\r\n")
	}
	for b in ([]string{"5;name=v\r\nhello\r\n0\r\n\r\n", "5 ; a\r\nhello\r\n0\r\n\r\n"}) {
		expect_status(t, run_conn(concat3(pre, b, "", "")), "HTTP/1.1 200 OK\r\n")
	}
	// oversized size line already sitting in the buffer is still rejected
	big := strings.repeat("a", 2000, context.temp_allocator)
	expect_status(t, run_conn(concat3(pre, "5;", big, "\r\nhello\r\n0\r\n\r\n")), "HTTP/1.1 400 Bad Request\r\n")

	// Host: port range, pct-encoding, IPv6 shape
	for bad in ([]string{"a:99999", "a%zz", "[:::]", "[1.2]", "a:123456"}) {
		expect_err(t, concat3("GET / HTTP/1.1\r\nHost: ", bad, "\r\n\r\n", ""), .Bad_Request)
	}
	for ok in ([]string{"a:65535", "a%41", "[::ffff:1.2.3.4]:80"}) {
		_, e := parse_str(concat3("GET / HTTP/1.1\r\nHost: ", ok, "\r\n\r\n", ""))
		testing.expect_value(t, e, Parse_Error.None)
	}
}

// ---- responses ---------------------------------------------------------------------------------

@(test)
test_keepalive_pipelining_and_drain :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn(
		"POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc" + // unread body is drained
		"GET /ignore HTTP/1.1\r\nHost: a\r\n\r\n" +
		"GET /ignore HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n" +
		"GET /ignore HTTP/1.1\r\nHost: a\r\n\r\n", // never served
	)
	testing.expect_value(t, strings.count(out, "HTTP/1.1 200 OK"), 3)
	testing.expect_value(t, strings.count(out, "Connection: close"), 1)

	// body larger than the drain limit -> close
	lim := DEFAULT_LIMITS
	lim.max_drain_bytes = 2
	out = run_conn("POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nabcdeGET /ignore HTTP/1.1\r\nHost: a\r\n\r\n", 0, lim)
	testing.expect_value(t, strings.count(out, "HTTP/1.1 200 OK"), 1)
	expect_contains(t, out, "Connection: close\r\n")
}

@(test)
test_http10_semantics :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("GET /ignore HTTP/1.0\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "Connection: close\r\n")
	out = run_conn("GET /ignore HTTP/1.0\r\nConnection: keep-alive\r\n\r\nGET /ignore HTTP/1.0\r\n\r\n")
	testing.expect_value(t, strings.count(out, "200 OK"), 2)
	expect_contains(t, out, "Connection: keep-alive\r\n")
	// streaming on 1.0 cannot be chunked: close-delimited raw body
	out = run_conn("GET /stream HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
	expect_contains(t, out, "\r\n\r\nonetwothree")
	testing.expect(t, !strings.contains(out, "Transfer-Encoding"))
}

@(test)
test_body_suppression :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("HEAD /ignore HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_contains(t, out, "Content-Length: 2\r\n")
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n"))
	testing.expect(t, !strings.contains(out, "\r\n\r\nok"))

	out = run_conn("GET /nocontent HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 204 No Content\r\n")
	testing.expect(t, !strings.contains(out, "Content-Length") && !strings.contains(out, "ignored"))

	out = run_conn("GET /304 HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 304 Not Modified\r\n")
	expect_contains(t, out, "ETag: \"x\"\r\n")
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n"))

	// HEAD of a streaming handler: length of what would have been sent, no body
	out = run_conn("HEAD /stream HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_contains(t, out, "Content-Length: 11\r\n")
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n"))
}

@(test)
test_chunked_response :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("GET /stream HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_contains(t, out, "Transfer-Encoding: chunked\r\n")
	testing.expect(t, !strings.contains(out, "Content-Length"))
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n3\r\none\r\n3\r\ntwo\r\n5\r\nthree\r\n0\r\n\r\n"))
}

@(test)
test_response_header_injection_dropped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("GET /inject HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect(t, !strings.contains(out, "Injected"))
	expect_contains(t, out, "Date: ")
}

@(test)
test_chunked_append :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := make([dynamic]byte, context.temp_allocator)
	data := make([]byte, 26, context.temp_allocator)
	chunked_append(&out, data)
	testing.expect(t, strings.has_prefix(string(out[:]), "1a\r\n"))
	n := len(out)
	chunked_append(&out, nil)
	testing.expect_value(t, len(out), n)
}

@(test)
test_http_date :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := http_date(time.unix(784111777, 0), context.temp_allocator)
	testing.expect_value(t, s, "Sun, 06 Nov 1994 08:49:37 GMT")
}

@(test)
test_http_date_cache :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := http_date(time.unix(784111777, 0), context.temp_allocator)
	b := http_date(time.unix(784111777, 500), context.temp_allocator) // same second: cached
	c := http_date(time.unix(784111778, 0), context.temp_allocator) // next second: refreshed
	testing.expect_value(t, a, b)
	testing.expect_value(t, c, "Sun, 06 Nov 1994 08:49:38 GMT")
}

@(test)
test_reader_shrinks_after_big_body :: proc(t: ^testing.T) {
	rd: Reader
	reader_init(&rd, proc(io: rawptr, buf: []byte, p: Phase) -> (int, Io_Error) {return len(buf), .None}, nil)
	defer reader_destroy(&rd)
	for len(rd.buf) < 256 * 1024 {reader_fill(&rd, .Body)}
	rd.pos = len(rd.buf)
	reader_fill(&rd, .Body)
	testing.expect(t, cap(rd.buf) <= 64 * 1024, "buffer capacity should shrink once drained")
}

// ---- TCP integration ---------------------------------------------------------------------------

net_handler :: proc(ctx: rawptr, req: ^Request, res: ^Response) {
	if ctr := cast(^int)ctx; ctr != nil {sync.atomic_add(ctr, 1)}
	switch req.path {
	case "/slow":
		time.sleep(400 * time.Millisecond)
		response_write_string(res, "slow-done")
	case "/stream":
		for _ in 0 ..< 3 {
			response_write_chunk(res, transmute([]byte)string("x"))
			time.sleep(10 * time.Millisecond)
		}
	case "/freetemp": // the standard per-iteration idiom must not touch the request's memory
		free_all(context.temp_allocator)
		junk := make([]byte, 256, context.temp_allocator)
		for &b in junk {b = 'Z'}
		response_write_string(res, req.path)
	case "/echo":
		body, err := request_read_body(req)
		if err != .None {
			res.status = .Bad_Request
			return
		}
		response_write(res, body)
	case:
		response_write_string(res, "hello")
	}
}

Test_Server :: struct {
	srv:     Server,
	hits:    int,
	address: net.Endpoint,
}

start_test_server :: proc(ts: ^Test_Server, configure: proc(s: ^Server) = nil) {
	server_init(&ts.srv, Handler{net_handler, &ts.hits})
	ts.srv.worker_count = 3
	ts.srv.idle_timeout = 600 * time.Millisecond
	if configure != nil {configure(&ts.srv)}
	err := server_start(&ts.srv, net.Endpoint{net.IP4_Loopback, 0})
	assert(err == nil)
	ts.address = server_endpoint(&ts.srv)
}

dial :: proc(ts: ^Test_Server) -> net.TCP_Socket {
	sock, err := net.dial_tcp(ts.address)
	assert(err == nil)
	net.set_option(sock, .Receive_Timeout, 2 * time.Second)
	return sock
}

send_str :: proc(sock: net.TCP_Socket, s: string) {
	net.send_tcp(sock, transmute([]byte)s)
}

// Read one complete response (Content-Length or chunked framing) or until EOF/timeout.
recv_response :: proc(sock: net.TCP_Socket, allocator := context.temp_allocator) -> string {
	acc := make([dynamic]byte, allocator)
	buf: [1024]byte
	for {
		s := string(acc[:])
		if i := strings.index(s, "\r\n\r\n"); i >= 0 {
			body := s[i + 4:]
			if strings.contains(s[:i], "Transfer-Encoding: chunked") {
				if strings.has_suffix(body, "0\r\n\r\n") {break}
			} else if j := strings.index(s[:i], "Content-Length: "); j >= 0 {
				rest := s[j + 16:]
				n, _ := _parse_digits(rest[:strings.index_byte(rest, '\r')])
				if len(body) >= n {break}
			} else if strings.has_prefix(s, "HTTP/1.1 204") {
				break
			}
		}
		n, err := net.recv_tcp(sock, buf[:])
		if n <= 0 || err != nil {break}
		append(&acc, ..buf[:n])
	}
	return string(acc[:])
}

// Run `body` with a leak/bad-free-checked allocator wrapped around the server.
with_tracking :: proc(t: ^testing.T, body: proc(t: ^testing.T), loc := #caller_location) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		body(t)
	}
	testing.expectf(t, len(track.allocation_map) == 0, "%d leaked allocations", len(track.allocation_map), loc = loc)
	testing.expectf(t, len(track.bad_free_array) == 0, "%d bad frees", len(track.bad_free_array), loc = loc)
}

@(test)
test_tcp_keepalive_and_shutdown_no_leaks :: proc(t: ^testing.T) {
	with_tracking(t, proc(t: ^testing.T) {
		ts: Test_Server
		start_test_server(&ts)
		sock := dial(&ts)
		for _ in 0 ..< 3 {
			send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
			out := recv_response(sock)
			expect_status(t, out, "HTTP/1.1 200 OK\r\n")
			expect_contains(t, out, "\r\n\r\nhello")
		}
		testing.expect_value(t, ts.hits, 3) // same connection served all three
		send_str(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n")
		expect_contains(t, recv_response(sock), "\r\n\r\nabc")
		net.close(sock)
		testing.expect(t, shutdown(&ts.srv, 2 * time.Second))
		free_all(context.temp_allocator)
	})
}

@(test)
test_tcp_pipelined_requests :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts)
	sock := dial(&ts)
	send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
	out := recv_response(sock) // may or may not include the second response yet
	if strings.count(out, "hello") < 2 {out = concat3(out, recv_response(sock), "", "")}
	testing.expect_value(t, strings.count(out, "hello"), 2)
	expect_contains(t, out, "Connection: close\r\n")
	net.close(sock)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

@(test)
test_tcp_protocol_errors :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts)
	for c in ([]string{
		"GET / HTTP/1.1\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\nx",
		"GET / HTTP/3.0\r\nHost: x\r\n\r\n",
	}) {
		sock := dial(&ts)
		send_str(sock, c)
		out := recv_response(sock)
		testing.expect(t, strings.has_prefix(out, "HTTP/1.1 400") || strings.has_prefix(out, "HTTP/1.1 505"))
		// server closes: next read is EOF
		buf: [16]byte
		n, _ := net.recv_tcp(sock, buf[:])
		testing.expect_value(t, n, 0)
		net.close(sock)
	}
	testing.expect_value(t, ts.hits, 0)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

@(test)
test_tcp_timeouts :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts, proc(s: ^Server) {
		s.read_header_timeout = 300 * time.Millisecond
		s.idle_timeout = 300 * time.Millisecond
	})
	// slowloris: partial head -> 408
	sock := dial(&ts)
	send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\n")
	expect_status(t, recv_response(sock), "HTTP/1.1 408 Request Timeout\r\n")
	net.close(sock)

	// idle keep-alive connection is closed silently after idle_timeout
	sock = dial(&ts)
	send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	expect_status(t, recv_response(sock), "HTTP/1.1 200 OK")
	buf: [16]byte
	start := time.tick_now()
	n, _ := net.recv_tcp(sock, buf[:])
	testing.expect_value(t, n, 0)
	testing.expect(t, time.tick_diff(start, time.tick_now()) < 1500 * time.Millisecond)
	net.close(sock)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

// Slow-POST: a client trickling 1 byte per interval must not hold a worker for the whole body.
@(test)
test_tcp_slow_post_cut_off :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts, proc(s: ^Server) {s.read_timeout = 300 * time.Millisecond})
	sock := dial(&ts)
	send_str(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n")
	start := time.tick_now()
	cut := false
	for _ in 0 ..< 40 { // each gap is under read_timeout, the total is far over it
		send_str(sock, "a")
		time.sleep(100 * time.Millisecond)
		if time.tick_diff(start, time.tick_now()) > 900 * time.Millisecond {
			buf: [256]byte
			net.set_option(sock, .Receive_Timeout, 20 * time.Millisecond)
			n, _ := net.recv_tcp(sock, buf[:])
			cut = n > 0 // server already answered instead of waiting for the full body
			break
		}
	}
	testing.expect(t, cut)
	net.close(sock)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

@(test)
test_tcp_graceful_shutdown_drains_inflight :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts)
	idle := dial(&ts)
	send_str(idle, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	recv_response(idle) // now an idle keep-alive connection

	busy := dial(&ts)
	send_str(busy, "GET /slow HTTP/1.1\r\nHost: x\r\n\r\n")
	time.sleep(100 * time.Millisecond) // handler running

	start := time.tick_now()
	clean := shutdown(&ts.srv, 3 * time.Second)
	elapsed := time.tick_diff(start, time.tick_now())
	testing.expect(t, clean)
	testing.expect(t, elapsed < 2 * time.Second)

	out := recv_response(busy)
	expect_contains(t, out, "slow-done")
	expect_contains(t, out, "Connection: close\r\n") // told the client it is going away
	buf: [8]byte
	n, _ := net.recv_tcp(idle, buf[:])
	testing.expect_value(t, n, 0)
	net.close(idle)
	net.close(busy)
	// listener is gone
	_, err := net.dial_tcp(ts.address)
	testing.expect(t, err != nil)
	free_all(context.temp_allocator)
}

@(test)
test_tcp_shutdown_timeout_forces_close :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts, proc(s: ^Server) {s.read_timeout = 10 * time.Second})
	sock := dial(&ts)
	send_str(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nab") // body never completes
	time.sleep(100 * time.Millisecond)
	clean := shutdown(&ts.srv, 200 * time.Millisecond)
	testing.expect(t, !clean)
	net.close(sock)
}

@(test)
test_tcp_streaming_response :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts)
	sock := dial(&ts)
	send_str(sock, "GET /stream HTTP/1.1\r\nHost: x\r\n\r\n")
	out := recv_response(sock)
	expect_contains(t, out, "Transfer-Encoding: chunked\r\n")
	testing.expect(t, strings.has_suffix(out, "1\r\nx\r\n1\r\nx\r\n1\r\nx\r\n0\r\n\r\n"))
	net.close(sock)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

// Memory must stay flat across many keep-alive requests (per-request arena reset).
@(test)
test_tcp_memory_flat_over_many_requests :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	ts: Test_Server
	start_test_server(&ts)
	sock := dial(&ts)
	req := "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
	payload := strings.repeat("p", 1000)
	full := strings.concatenate({req, payload})
	mark: i64
	for i in 0 ..< 1500 {
		send_str(sock, full)
		out := recv_response(sock)
		if !strings.has_prefix(out, "HTTP/1.1 200") {
			testing.fail_now(t, "request failed")
		}
		if i == 100 {
			{sync.guard(&track.mutex); mark = track.current_memory_allocated}
		}
		if i % 100 == 0 {free_all(context.temp_allocator)}
	}
	now: i64
	{sync.guard(&track.mutex); now = track.current_memory_allocated}
	testing.expectf(t, now - mark < 4096, "memory grew from %d to %d", mark, now)
	net.close(sock)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
	delete(payload)
	delete(full)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_tcp_concurrent_clients_bounded_pool :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts, proc(s: ^Server) {s.worker_count = 2})
	Ctx :: struct {ts: ^Test_Server, ok: int}
	ctxs: [6]Ctx
	threads: [6]^thread.Thread
	for &c, i in ctxs {
		c.ts = &ts
		threads[i] = thread.create(proc(th: ^thread.Thread) {
			c := cast(^Ctx)th.data
			sock := dial(c.ts)
			defer net.close(sock)
			send_str(sock, "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
			if strings.contains(recv_response(sock), "slow-done") {sync.atomic_add(&c.ok, 1)}
		})
		threads[i].data = &c
		thread.start(threads[i])
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for c in ctxs {testing.expect_value(t, c.ok, 1)}
	testing.expect_value(t, ts.hits, 6)
	shutdown(&ts.srv, 2 * time.Second)
}

// ---- concurrency / I/O -------------------------------------------------------------------------

// One worker, one idle keep-alive client: a newly accepted connection must not wait out idle_timeout.
@(test)
test_tcp_idle_keepalive_evicted_under_pressure :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts, proc(s: ^Server) {
		s.worker_count = 1
		s.idle_timeout = 5 * time.Second
	})
	a := dial(&ts)
	send_str(a, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	expect_status(t, recv_response(a), "HTTP/1.1 200 OK")
	// `a` now idles on the only worker
	b := dial(&ts)
	start := time.tick_now()
	send_str(b, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
	expect_status(t, recv_response(b), "HTTP/1.1 200 OK")
	testing.expect(t, time.tick_diff(start, time.tick_now()) < 2 * time.Second)
	net.close(a)
	net.close(b)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

// A client trickling bytes after the response must not pin the only worker in the lingering close.
@(test)
test_tcp_post_close_drain_is_bounded :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts, proc(s: ^Server) {s.worker_count = 1})
	a := dial(&ts)
	send_str(a, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
	expect_status(t, recv_response(a), "HTTP/1.1 200 OK")
	Ctx :: struct {sock: net.TCP_Socket, stop: bool}
	ctx := Ctx{sock = a}
	th := thread.create_and_start_with_data(&ctx, proc(p: rawptr) {
		c := cast(^Ctx)p
		for !sync.atomic_load(&c.stop) {
			send_str(c.sock, "x")
			time.sleep(50 * time.Millisecond)
		}
	})
	b := dial(&ts)
	start := time.tick_now()
	send_str(b, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
	expect_status(t, recv_response(b), "HTTP/1.1 200 OK")
	testing.expect(t, time.tick_diff(start, time.tick_now()) < 1500 * time.Millisecond)
	sync.atomic_store(&ctx.stop, true)
	thread.join(th)
	thread.destroy(th)
	net.close(a)
	net.close(b)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

Blast_Ctx :: struct {
	err: Write_Error, // result of the first failing chunk write
	done: bool,
}

blast_handler :: proc(ctx: rawptr, req: ^Request, res: ^Response) {
	b := cast(^Blast_Ctx)ctx
	chunk := make([]byte, 64 * 1024, context.temp_allocator)
	for _ in 0 ..< 4000 { // 250 MiB: far beyond any socket buffer
		if e := response_write_chunk(res, chunk); e != .None {
			sync.atomic_store(&b.err, e)
			break
		}
	}
	sync.atomic_store(&b.done, true)
}

// Slow-read: a client draining ~10 B/s must be cut off by the total write deadline, not pin the worker.
@(test)
test_tcp_slow_reader_cut_off :: proc(t: ^testing.T) {
	bc: Blast_Ctx
	srv: Server
	server_init(&srv, Handler{blast_handler, &bc})
	srv.worker_count = 1
	srv.write_timeout = 300 * time.Millisecond
	testing.expect(t, server_start(&srv, net.Endpoint{net.IP4_Loopback, 0}) == nil)
	sock, derr := net.dial_tcp(server_endpoint(&srv))
	testing.expect(t, derr == nil)
	send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	buf: [1]byte
	start := time.tick_now()
	for !sync.atomic_load(&bc.done) && time.tick_diff(start, time.tick_now()) < 8 * time.Second {
		net.recv_tcp(sock, buf[:])
		time.sleep(100 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&bc.done))
	testing.expect_value(t, sync.atomic_load(&bc.err), Write_Error.Timeout)
	net.close(sock)
	shutdown(&srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

@(test)
test_tcp_server_restartable :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts)
	for i in 0 ..< 2 {
		if i > 0 { // same Server value, no server_init
			testing.expect(t, server_start(&ts.srv, net.Endpoint{net.IP4_Loopback, 0}) == nil)
			ts.address = server_endpoint(&ts.srv)
		}
		sock := dial(&ts)
		send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
		expect_status(t, recv_response(sock), "HTTP/1.1 200 OK")
		net.close(sock)
		testing.expect(t, shutdown(&ts.srv, 2 * time.Second))
	}
	free_all(context.temp_allocator)
}

// ---- memory safety -----------------------------------------------------------------------------

@(test)
test_headers_ownership :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		h: Headers
		headers_init(&h)
		headers_add(&h, "A", "1")
		headers_add(&h, "B", "2")
		headers_set(&h, "A", "3")
		headers_delete(&h, "B")
		headers_destroy(&h)

		z: Headers // never initialised: must still store real copies, not empty strings
		headers_add(&z, "X", "y")
		testing.expect_value(t, z.list[0].name, "X")
		testing.expect_value(t, z.list[0].value, "y")
		headers_destroy(&z)
	}
	testing.expectf(t, len(track.allocation_map) == 0, "%d leaked allocations", len(track.allocation_map))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_percent_decode_uses_given_allocator :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	lim := DEFAULT_LIMITS
	io := new(Mem_IO, context.temp_allocator)
	io.input = transmute([]byte)string("GET /a%20b HTTP/1.1\r\nHost: a\r\n\r\n")
	rd: Reader
	reader_init(&rd, mem_read, io, context.temp_allocator)
	req: Request
	// context.temp_allocator is poisoned: any use of it would crash the test or leak into it
	saved := context.temp_allocator
	context.temp_allocator = mem.panic_allocator()
	err := read_request(&rd, &lim, &req, mem.dynamic_arena_allocator(&arena))
	context.temp_allocator = saved
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.path, "/a b")
	free_all(context.temp_allocator)
}

@(test)
test_tcp_handler_may_free_temp_allocator :: proc(t: ^testing.T) {
	ts: Test_Server
	start_test_server(&ts)
	sock := dial(&ts)
	send_str(sock, "GET /freetemp HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
	out := recv_response(sock)
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n/freetemp"))
	net.close(sock)
	shutdown(&ts.srv, 2 * time.Second)
	free_all(context.temp_allocator)
}

// ---- API surface / defaults --------------------------------------------------------------------

@(test)
test_request_exposes_router_fields :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("POST /p%20q?a=1 HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.raw_target, "/p%20q?a=1")
	testing.expect_value(t, req.proto_major, 1)
	testing.expect_value(t, req.proto_minor, 1)
	testing.expect_value(t, req.content_length, i64(3))
	req, err = parse_str("GET / HTTP/1.0\r\n\r\n")
	testing.expect_value(t, req.proto_minor, 0)
	testing.expect_value(t, req.content_length, i64(0))
	req, err = parse_str("POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n")
	testing.expect_value(t, req.content_length, i64(-1)) // unknown (chunked)
}

Inspect_Ctx :: struct {
	pre_sent:     bool,
	pre_written:  int,
	post_sent:    bool,
	post_written: int,
	body_same:    bool,
	body_field:   string,
}

inspect_handler :: proc(ctx: rawptr, req: ^Request, res: ^Response) {
	ic := cast(^Inspect_Ctx)ctx
	switch req.path {
	case "/body":
		b, _ := request_read_body(req)
		b2, _ := request_read_body(req) // a second call must be harmless and identical
		ic.body_same = string(b) == string(b2)
		ic.body_field = string(req.body)
		response_write_string(res, ic.body_field)
	case:
		ic.pre_sent, ic.pre_written = res.headers_sent, res.bytes_written
		response_write_chunk(res, transmute([]byte)string("abc"))
		ic.post_sent, ic.post_written = res.headers_sent, res.bytes_written
	}
}

@(test)
test_response_inspection_and_body_field :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ic: Inspect_Ctx
	io := new(Mem_IO, context.temp_allocator)
	io.input = transmute([]byte)string("POST /body HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\nhiGET /x HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
	io.out = make([dynamic]byte, context.temp_allocator)
	c := new(Conn, context.temp_allocator)
	reader_init(&c.rd, mem_read, io, context.temp_allocator)
	c.write_proc, c.io, c.limits = mem_write, io, DEFAULT_LIMITS
	for serve_one(c, Handler{inspect_handler, &ic}, context.temp_allocator) {}
	out := string(io.out[:])
	expect_contains(t, out, "\r\n\r\nhi")
	testing.expect_value(t, strings.count(out, "HTTP/1.1 200 OK"), 2)
	testing.expect(t, ic.body_same)
	testing.expect_value(t, ic.body_field, "hi")
	testing.expect(t, !ic.pre_sent && ic.pre_written == 0)
	testing.expect(t, ic.post_sent && ic.post_written > 3)
	testing.expect_value(t, response_status_code(&Response{status = .Created}), 201)
}

@(test)
test_zero_value_server_gets_safe_defaults :: proc(t: ^testing.T) {
	srv := Server{address = "127.0.0.1:0", handler = Handler{net_handler, nil}}
	testing.expect(t, server_listen(&srv) == nil)
	sock, derr := net.dial_tcp(server_endpoint(&srv))
	testing.expect(t, derr == nil)
	net.set_option(sock, .Receive_Timeout, 2 * time.Second)
	send_str(sock, "POST /echo HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: 2\r\n\r\nhi")
	out := recv_response(sock)
	expect_status(t, out, "HTTP/1.1 200 OK")
	expect_contains(t, out, "\r\n\r\nhi")
	net.close(sock)
	testing.expect(t, srv.worker_count > 0 && srv.max_pending > 0)
	testing.expect(t, srv.read_header_timeout > 0 && srv.read_timeout > 0 && srv.write_timeout > 0 && srv.idle_timeout > 0)
	testing.expect(t, srv.max_header_bytes > 0 && srv.max_request_line_bytes > 0 && srv.max_body_bytes > 0 && srv.max_drain_bytes > 0)
	shutdown(&srv, 2 * time.Second)

	bad := Server{address = "not an address", handler = Handler{net_handler, nil}}
	testing.expect(t, server_listen(&bad) != nil)
	any := Server{address = ":0", handler = Handler{net_handler, nil}}
	testing.expect(t, server_listen(&any) == nil)
	shutdown(&any, 2 * time.Second)
	free_all(context.temp_allocator)
}

// ---- deterministic fuzz / mutation ---------------------------------------------------------------

@(private = "file")
_fz_next :: proc(s: ^u64) -> u64 { // xorshift64*, fixed seeds keep failures reproducible
	s^ ~= s^ >> 12
	s^ ~= s^ << 25
	s^ ~= s^ >> 27
	return s^ * 0x2545F4914F6CDD1D
}

@(private = "file")
FUZZ_CORPUS := [?]string{
	"GET / HTTP/1.1\r\nHost: x\r\n\r\n",
	"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello",
	"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3;e=1\r\nabc\r\n0\r\nT: v\r\n\r\n",
	"POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi",
	"GET http://h/a%20b?q=1 HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
	"CONNECT h:443 HTTP/1.1\r\nHost: h:443\r\n\r\n",
	"GET / HTTP/1.0\r\n\r\n",
}

@(private = "file")
_fz_mutate :: proc(src: string, rng: ^u64) -> string {
	b := make([dynamic]byte, 0, len(src) + 16, context.temp_allocator)
	append(&b, src)
	for _ in 0 ..< 1 + int(_fz_next(rng) % 4) {
		if len(b) == 0 {break}
		i := int(_fz_next(rng) % u64(len(b)))
		switch _fz_next(rng) % 6 {
		case 0: b[i] ~= 1 << (_fz_next(rng) % 8)
		case 1: b[i] = byte(_fz_next(rng))
		case 2: ordered_remove(&b, i)
		case 3: inject_at(&b, i, byte(_fz_next(rng)))
		case 4: resize(&b, i) // truncate
		case 5: inject_at(&b, i, ..transmute([]byte)string("\r\n")) // header/chunk-structure shuffling
		}
	}
	return string(b[:])
}

// Thousands of mutated requests through the full in-memory pipeline (parser, framing, chunked decoder,
// handler, response writer), whole and one byte at a time: no panic, no hang, and both read patterns agree.
@(test)
test_fuzz_mutated_requests :: proc(t: ^testing.T) {
	rng: u64 = 0x9E3779B97F4A7C15
	lim := DEFAULT_LIMITS
	lim.max_body_bytes = 64
	for n in 0 ..< 4000 {
		in_ := _fz_mutate(FUZZ_CORPUS[n % len(FUZZ_CORPUS)], &rng)
		whole := run_conn(in_, 0, lim)
		bytewise := run_conn(in_, 1, lim)
		// a request the reader accepted whole must not be accepted differently when it trickles in
		if strings.has_prefix(whole, "HTTP/1.1 2") != strings.has_prefix(bytewise, "HTTP/1.1 2") {
			testing.expectf(t, false, "read-pattern divergence for %q:\n%q\nvs\n%q", in_, whole, bytewise)
		}
		if n % 256 == 0 {free_all(context.temp_allocator)}
	}
	free_all(context.temp_allocator)
}

// Pure random bytes, and random chunk-size / extension / trailer soup after a valid chunked head.
@(test)
test_fuzz_random_and_chunked_soup :: proc(t: ^testing.T) {
	rng: u64 = 0xD1B54A32D192ED03
	lim := DEFAULT_LIMITS
	lim.max_body_bytes = 64
	alphabet := "0123456789abcdefABCDEFxX;=\r\n :-,\x00\xff"
	for n in 0 ..< 3000 {
		sb := strings.builder_make(context.temp_allocator)
		if n % 2 == 0 {
			strings.write_string(&sb, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n")
			for _ in 0 ..< int(_fz_next(&rng) % 40) {strings.write_byte(&sb, alphabet[_fz_next(&rng) % u64(len(alphabet))])}
		} else {
			for _ in 0 ..< int(_fz_next(&rng) % 200) {strings.write_byte(&sb, byte(_fz_next(&rng)))}
		}
		out := run_conn(strings.to_string(sb), int(n % 3), lim)
		_ = out
		if n % 256 == 0 {free_all(context.temp_allocator)}
	}
	free_all(context.temp_allocator)
}

// Mutated bytes at a live server (no leaks, no crash); afterwards it must still serve a clean request.
@(test)
test_fuzz_live_server_survives :: proc(t: ^testing.T) {
	with_tracking(t, proc(t: ^testing.T) {
		ts: Test_Server
		start_test_server(&ts)
		rng: u64 = 0xA0761D6478BD642F
		for n in 0 ..< 150 {
			sock := dial(&ts)
			in_ := _fz_mutate(FUZZ_CORPUS[n % len(FUZZ_CORPUS)], &rng)
			send_str(sock, in_)
			net.shutdown(sock, .Send)
			buf: [512]byte
			net.set_option(sock, .Receive_Timeout, 300 * time.Millisecond)
			for {
				got, err := net.recv_tcp(sock, buf[:])
				if got <= 0 || err != nil {break}
			}
			net.close(sock)
		}
		sock := dial(&ts)
		send_str(sock, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
		expect_status(t, recv_response(sock), "HTTP/1.1 200 OK\r\n")
		net.close(sock)
		testing.expect(t, shutdown(&ts.srv, 5 * time.Second))
		free_all(context.temp_allocator)
	})
}

// A busy keep-alive connection yields its worker to a queued connection after FAIR_YIELD_REQUESTS.
@(test)
test_tcp_busy_connection_yields_to_queued :: proc(t: ^testing.T) {
	srv: Server
	server_init(&srv, Handler{net_handler, nil})
	srv.worker_count = 1
	testing.expect(t, server_start(&srv, net.Endpoint{net.IP4_Loopback, 0}) == nil)
	a, _ := net.dial_tcp(server_endpoint(&srv))
	b, _ := net.dial_tcp(server_endpoint(&srv)) // queued behind `a`
	send_str(b, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
	time.sleep(100 * time.Millisecond) // let the acceptor queue `b`
	closed := false
	for _ in 0 ..< FAIR_YIELD_REQUESTS + 5 {
		send_str(a, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
		if strings.contains(recv_response(a), "Connection: close") {closed = true;break}
	}
	testing.expect(t, closed, "busy connection never yielded")
	expect_status(t, recv_response(b), "HTTP/1.1 200 OK\r\n")
	net.close(a)
	net.close(b)
	shutdown(&srv, 2 * time.Second)
	free_all(context.temp_allocator)
}
