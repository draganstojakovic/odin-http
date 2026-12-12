package http

import "core:strings"

Header :: struct {
	name, value: string,
}

// Ordered, case-insensitive, multi-value header list.
// shortcut: set/add clone into the list's allocator and destroy only frees the list; use a
// per-request arena (the server does) or free the strings yourself. Upgrade when headers must outlive a request.
Headers :: struct {
	list: [dynamic]Header,
}

headers_init :: proc(h: ^Headers, allocator := context.allocator) {
	h.list = make([dynamic]Header, allocator)
}

headers_destroy :: proc(h: ^Headers) {
	delete(h.list)
	h.list = nil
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
headers_get_all :: proc(h: Headers, name: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, allocator)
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
			ordered_remove(&h.list, i)
			removed += 1
		}
	}
	return
}

// Append without copying; strings must outlive the headers (parser use).
_headers_push :: proc(h: ^Headers, name, value: string) {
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
