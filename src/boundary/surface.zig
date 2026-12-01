// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const errors = @import("errors.zig");
const boundary = @import("host.zig");
const functions = @import("functions.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const session = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
const checks = @import("checks.zig");

pub fn Surface(comptime compiler: type) type {
    return struct {
        pub const Host = boundary.HostOf(compiler);
        pub const Compiler = functions.Compiler(compiler);
        pub const Diagnostics = DiagnosticsOf(Host);
    };
}

fn DiagnosticsOf(comptime Host: type) type {
    return struct {
        pub const Realization = runtime_types.Realization;
        pub const Statistics = runtime_types.Statistics;
        pub const refusal = errors.refusal;
        pub const Census = struct {
            prepared: usize,
            resident: usize,
            runtime: usize,
            experiment: usize = 0,
            replay: usize = 0,
        };

        pub fn census(host: *Host) error{Busy}!Census {
            const table = boundary.Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            return .{
                .prepared = table.live(session.Prepared),
                .resident = table.live(boundary.Running),
                .runtime = table.live(trusted.Artifact),
                .experiment = table.live(boundary.Trial),
                .replay = table.live(@import("../semantic/certification.zig").Job),
            };
        }
        pub const prepare = boundary.Access(Host).prepare;
        pub const derive = boundary.Access(Host).derive;
        pub const realization = boundary.Access(Host).realization;
        pub fn deriveBase(host: *Host, prepared: boundary.Prepared) errors.Error!boundary.Prepared {
            return boundary.Access(Host).deriveOuter(host, prepared, .core, true);
        }
        pub fn selection(host: *Host, prepared: boundary.Prepared) errors.Handle!session.Selection {
            const table = boundary.Access(Host).objects(host);
            return table.call(session.Prepared, prepared, session.Prepared.selection, .{});
        }
        pub const Certification = boundary.Certification(Host);
        pub const CheckStatistics = checks.Statistics;
        pub const checkStatistics = checks.statistics;
        pub const Physical = session.Resident.Physical;
        pub fn physical(host: *Host, resident: boundary.Resident) errors.Error!Physical {
            const held = try boundary.Access(Host).objects(host).lease(boundary.Running, resident);
            defer held.leave();
            return held.run(held.object.resident.physical());
        }
        pub fn observeStatistics(host: *Host, resident: boundary.Resident) !void {
            const held = try boundary.Access(Host).objects(host).lease(boundary.Running, resident);
            defer held.leave();
            return held.run(held.object.resident.setStatistics(&held.object.counters));
        }
        pub fn observeGuestCensus(host: *Host, resident: boundary.Resident) !void {
            const held = try boundary.Access(Host).objects(host).lease(boundary.Running, resident);
            defer held.leave();
            return held.run(held.object.resident.observeCensus());
        }
        pub fn guestCensus(
            host: *Host,
            resident: boundary.Resident,
            output: std.mem.Allocator,
        ) ![]u8 {
            const held = try boundary.Access(Host).objects(host).lease(boundary.Running, resident);
            defer held.leave();
            return held.run(held.object.resident.encodeCensus(output));
        }
        pub fn statistics(host: *Host, resident: boundary.Resident) errors.Handle!Statistics {
            const table = boundary.Access(Host).objects(host);
            return table.call(boundary.Running, resident, boundary.Running.statistics, .{});
        }
    };
}
