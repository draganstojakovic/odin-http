package http

// Failure while reading or parsing a request. Every value except `None` ends the connection.
Parse_Error :: enum {
	None,
	Closed, // peer closed (or server is stopping)
	Idle_Timeout, // keep-alive socket sat idle; close silently
	Timeout, // request started but stalled -> 408
	Bad_Request,
	URI_Too_Long,
	Header_Too_Large,
	Body_Too_Large,
	Version_Not_Supported,
	Not_Implemented,
	Expectation_Failed,
	Io,
}

// Status to answer with, or ok=false when the connection should just be dropped.
parse_error_status :: proc(e: Parse_Error) -> (s: Status, ok: bool) {
	switch e {
	case .None, .Closed, .Idle_Timeout, .Io: return {}, false
	case .Timeout:               return .Request_Timeout, true
	case .Bad_Request:           return .Bad_Request, true
	case .URI_Too_Long:          return .URI_Too_Long, true
	case .Header_Too_Large:      return .Request_Header_Fields_Too_Large, true
	case .Body_Too_Large:        return .Content_Too_Large, true
	case .Version_Not_Supported: return .HTTP_Version_Not_Supported, true
	case .Not_Implemented:       return .Not_Implemented, true
	case .Expectation_Failed:    return .Expectation_Failed, true
	}
	return {}, false
}

// Transport-level result of a raw read/write.
Io_Error :: enum {
	None,
	Closed,
	Timeout,
	Other,
}

Write_Error :: enum {
	None,
	Closed,
	Timeout,
	Other,
}
