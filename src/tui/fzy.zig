const c = @import("fzy_c");

pub const max_len: usize = @intCast(c.MATCH_MAX_LEN);

pub const MatchError = error{
    EmptyQuery,
    QueryTooLong,
    CandidateTooLong,
    PositionBufferTooSmall,
};

pub const ScoreResult = union(enum) {
    matched: f64,
    no_match,
};

fn hasMatch(query: [:0]const u8, candidate: [:0]const u8) MatchError!bool {
    try validate(query, candidate);
    return c.has_match(query.ptr, candidate.ptr) != 0;
}

pub fn score(query: [:0]const u8, candidate: [:0]const u8) MatchError!ScoreResult {
    if (!try hasMatch(query, candidate)) return .no_match;
    return .{ .matched = c.match(query.ptr, candidate.ptr) };
}

pub fn scorePositions(
    query: [:0]const u8,
    candidate: [:0]const u8,
    positions: []usize,
) MatchError!ScoreResult {
    if (positions.len < query.len) return error.PositionBufferTooSmall;
    if (!try hasMatch(query, candidate)) return .no_match;
    return .{ .matched = c.match_positions(query.ptr, candidate.ptr, positions.ptr) };
}

fn validate(query: [:0]const u8, candidate: [:0]const u8) MatchError!void {
    if (query.len == 0) return error.EmptyQuery;
    if (query.len > max_len) return error.QueryTooLong;
    if (candidate.len > max_len) return error.CandidateTooLong;
}
