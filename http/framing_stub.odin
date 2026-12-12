package http

Body_State :: struct {}
Conn :: struct {}

_resolve_framing :: proc(req: ^Request, lim: ^Limits, trailing_bytes: int) -> Parse_Error {
	return .None
}
