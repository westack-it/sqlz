//! Backend-neutral forward-only planning over the ledger (ADR 0044). A
//! database is at ledger position `k` when its applied revisions are exactly
//! the first `k` ledger entries, in order, with matching checksums. A plan is
//! the ledger slice from that position to a target. Nothing here touches a
//! database; the CLI, runtime, and bootstrap share it.
const std = @import("std");

/// The ledger's longest supported history. Mirrors the default revision limit.
pub const revisions_max: u32 = 10_000;

/// One ledger entry: its revision ID and canonical checksum.
pub const LedgerRevision = struct {
    id: []const u8,
    checksum: []const u8,
};

/// One applied-revision row as stored in database state.
pub const AppliedRevision = struct {
    position: u32,
    id: []const u8,
    checksum: []const u8,
};

pub const DivergenceKind = enum {
    /// A position before this one has no applied row.
    gap,
    /// The applied ID is not in the ledger.
    unknown_revision,
    /// The applied ID is in the ledger, but at another position.
    reordered_revision,
    /// The applied ID is at its position, but its content changed.
    checksum_mismatch,
};

pub const Divergence = struct {
    /// First ledger position where state and ledger disagree.
    position: u32,
    kind: DivergenceKind,
    /// The applied revision ID at that position, when one exists.
    applied_id: ?[]const u8,
};

pub const State = union(enum) {
    /// The number of ledger entries applied.
    prefix: u32,
    diverged: Divergence,
};

/// Validates applied state against the ledger. `applied` must be sorted by position.
pub fn appliedState(ledger: []const LedgerRevision, applied: []const AppliedRevision) State {
    std.debug.assert(ledger.len <= revisions_max);
    for (applied, 0..) |row, index| {
        const position: u32 = @intCast(index);
        if (index > 0) std.debug.assert(row.position > applied[index - 1].position);
        if (row.position != position) return .{ .diverged = .{
            .position = position,
            .kind = .gap,
            .applied_id = null,
        } };
        if (position >= ledger.len or !std.mem.eql(u8, ledger[position].id, row.id)) {
            const kind: DivergenceKind = if (ledgerIndex(ledger, row.id) == null)
                .unknown_revision
            else
                .reordered_revision;
            return .{ .diverged = .{ .position = position, .kind = kind, .applied_id = row.id } };
        }
        if (!std.mem.eql(u8, ledger[position].checksum, row.checksum)) return .{ .diverged = .{
            .position = position,
            .kind = .checksum_mismatch,
            .applied_id = row.id,
        } };
    }
    const result: u32 = @intCast(applied.len);
    std.debug.assert(result <= ledger.len);
    return .{ .prefix = result };
}

pub const Target = union(enum) {
    head,
    /// A full revision ID or an unambiguous prefix of one.
    revision: []const u8,
    /// `+N`: N revisions past the applied position.
    relative: u32,
};

pub const TargetError = error{
    InvalidTarget,
    UnknownTarget,
    AmbiguousTarget,
    TargetBehindPosition,
    TargetBeyondHead,
};

/// Parses `head`, `+N`, or a lowercase hexadecimal revision ID or prefix.
pub fn parseTarget(text: []const u8) TargetError!Target {
    if (std.mem.eql(u8, text, "head")) return .head;
    if (text.len > 1 and text[0] == '+') {
        const count = std.fmt.parseInt(u32, text[1..], 10) catch return error.InvalidTarget;
        if (count == 0 or count > revisions_max) return error.InvalidTarget;
        return .{ .relative = count };
    }
    if (text.len == 0 or text.len > 12) return error.InvalidTarget;
    for (text) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidTarget;
    }
    return .{ .revision = text };
}

/// The ledger position a target names: the count of entries applied once it is reached.
pub fn targetPosition(ledger: []const LedgerRevision, target: Target, current: u32) TargetError!u32 {
    std.debug.assert(current <= ledger.len);
    const ledger_len: u32 = @intCast(ledger.len);
    const position: u32 = switch (target) {
        .head => ledger_len,
        .relative => |count| blk: {
            if (count > ledger_len - current) return error.TargetBeyondHead;
            break :blk current + count;
        },
        .revision => |prefix| blk: {
            var found: ?u32 = null;
            for (ledger, 0..) |entry, index| {
                if (!std.mem.startsWith(u8, entry.id, prefix)) continue;
                if (found != null) return error.AmbiguousTarget;
                found = @intCast(index + 1);
            }
            break :blk found orelse return error.UnknownTarget;
        },
    };
    if (position < current) return error.TargetBehindPosition;
    std.debug.assert(position <= ledger_len);
    return position;
}

pub const Plan = struct {
    /// Applied position before the plan runs.
    start: u32,
    /// Applied position after the plan runs.
    end: u32,

    pub fn revisions(self: Plan, ledger: []const LedgerRevision) []const LedgerRevision {
        return ledger[self.start..self.end];
    }

    pub fn isEmpty(self: Plan) bool {
        return self.start == self.end;
    }
};

pub const PlanError = TargetError || error{StateDiverged};

/// Plans an upgrade. A diverged state yields `StateDiverged`; callers report
/// its details from `appliedState`.
pub fn planUpgrade(
    ledger: []const LedgerRevision,
    applied: []const AppliedRevision,
    target: Target,
) PlanError!Plan {
    const current = switch (appliedState(ledger, applied)) {
        .prefix => |count| count,
        .diverged => return error.StateDiverged,
    };
    const end = try targetPosition(ledger, target, current);
    std.debug.assert(current <= end);
    return .{ .start = current, .end = end };
}

pub const StampError = PlanError || error{StampNotForward};

/// Plans `state stamp TARGET`: records ledger entries as applied without SQL.
/// It keeps the prefix invariant, so the target must lie after the current position.
pub fn planStamp(
    ledger: []const LedgerRevision,
    applied: []const AppliedRevision,
    target: Target,
) StampError!Plan {
    const result = try planUpgrade(ledger, applied, target);
    if (result.isEmpty()) return error.StampNotForward;
    return result;
}

fn ledgerIndex(ledger: []const LedgerRevision, id: []const u8) ?usize {
    for (ledger, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, id)) return index;
    }
    return null;
}
