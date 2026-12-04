test {
    _ = @import("src/direct/allocation_fixture_tests.zig");
    _ = @import("src/direct/allocation_pressure_tests.zig");
    _ = @import("src/direct/tests.zig");
    _ = @import("src/direct/census_tests.zig");
    _ = @import("src/semantic/trusted_tests.zig");
    _ = @import("src/kernel/prepare_tests.zig");
}
