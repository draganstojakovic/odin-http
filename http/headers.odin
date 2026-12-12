package http

import "core:strings"

Header :: struct {
	name, value: string,
}

// Ordered, case-insensitive, multi-value header list.
// Ownership: `headers_add`/`headers_set` clone name and value into the list's allocator (context.allocator when
// the Headers was never initialised); `headers_delete`/`headers_destroy` free those clones. Headers produced by the
// parser (Request.headers/trailers) borrow from the request arena instead and must not be destroyed one by one.
Headers :: struct {
	list:     [dynamic]Header,
	borrowed: bool, // strings belong to an arena (set by the parser), so delete/destroy free only the list
}

headers_init :: proc(h: ^Headers, allocator := context.allocator) {
	h.list = make([dynamic]Header, allocator)
}

headers_destroy :: proc(h: ^Headers) {
	if !h.borrowed {
		for e in h.list {_free_header(h, e)}
	}
	delete(h.list)
	h.list = nil
}

_free_header :: proc(h: ^Headers, e: Header) {
	delete(e.name, h.list.allocator)
	delete(e.value, h.list.allocator)
}

// First value for `name`.
headers_get :: proc(h: Headers, name: string) -> (value: string, ok: bool) {
	for e in h.list {
		if strings.equal_fold(e.name, name) {
			return e.value, true
		}
	}
	return "", false
}

headers_has :: proc(h: Headers, name: string) -> bool {
	_, ok := headers_get(h, name)
	return ok
}

// Every value for `name`, in order.
// The result lives in `allocator`, by default the Headers' own allocator (the request arena for request headers).
headers_get_all :: proc(h: Headers, name: string, allocator := Allocator{}) -> []string {
	a := allocator
	if a.procedure == nil {a = h.list.allocator}
	if a.procedure == nil {a = context.temp_allocator}
	out := make([dynamic]string, a)
	for e in h.list {
		if strings.equal_fold(e.name, name) {
			append(&out, e.value)
		}
	}
	return out[:]
}

// Append a value, keeping existing ones (e.g. Set-Cookie).
headers_add :: proc(h: ^Headers, name, value: string) {
	a := h.list.allocator
	if a.procedure == nil {a = context.allocator} // zero-value Headers: never hand out empty strings
	append(&h.list, Header{strings.clone(name, a), strings.clone(value, a)})
}

// Replace all values for `name` with one.
headers_set :: proc(h: ^Headers, name, value: string) {
	headers_delete(h, name)
	headers_add(h, name, value)
}

// Remove all values for `name`; returns how many were removed.
headers_delete :: proc(h: ^Headers, name: string) -> (removed: int) {
	for i := len(h.list) - 1; i >= 0; i -= 1 {
		if strings.equal_fold(h.list[i].name, name) {
			if !h.borrowed {_free_header(h, h.list[i])}
			ordered_remove(&h.list, i)
			removed += 1
		}
	}
	return
}

// Append without copying; strings must outlive the headers (parser use).
_headers_push :: proc(h: ^Headers, name, value: string) {
	h.borrowed = true
	append(&h.list, Header{name, value})
}

// RFC 9110 §5.6.2 tchar.
is_tchar :: proc(c: byte) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9',
	     '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	}
	return false
}

is_token :: proc(s: string) -> bool {
	if len(s) == 0 {return false}
	for i in 0 ..< len(s) {
		if !is_tchar(s[i]) {return false}
	}
	return true
}

// Field value: VCHAR / SP / HTAB / obs-text only (no CR, LF, NUL or other controls).
is_valid_field_value :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if (c < 0x20 && c != '\t') || c == 0x7f {return false}
	}
	return true
}

// Does a comma-separated header list (all headers named `name`) contain `token`?
headers_has_token :: proc(h: Headers, name, token: string) -> bool {
	for e in h.list {
		if !strings.equal_fold(e.name, name) {continue}
		rest := e.value
		for part in strings.split_iterator(&rest, ",") {
			if strings.equal_fold(strings.trim(part, " \t"), token) {return true}
		}
	}
	return false
}
