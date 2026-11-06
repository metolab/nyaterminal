import os

/// What the endpoint's viewers decide, for `log stream --predicate 'category == "endpoint"' --level debug`.
enum EndpointLog {
    static let log = Logger(subsystem: "moe.lyn.nyaterminal", category: "endpoint")
}
