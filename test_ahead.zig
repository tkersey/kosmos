// Copyright (c) 2026 World contributors. MIT license.
test {
    _ = @import("src/compiled/ahead_tests.zig");
    _ = @import("src/compiled/ahead_certification_tests.zig");
    _ = @import("src/compiled/ahead_fence_tests.zig");
    _ = @import("src/compiled/executor_tests.zig");
    _ = @import("src/compiled/executor_ahead_tests.zig");
}
