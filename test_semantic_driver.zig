//! Qualification root includes the portable implementation and frozen oracle.
test {
    _ = @import("src/semantic_driver_tests.zig");
    _ = @import("src/semantic_root_tests.zig");
    _ = @import("src/semantic_root_binding_tests.zig");
    _ = @import("src/semantic_root_compiled_tests.zig");
    _ = @import("src/semantic_root_fuel_tests.zig");
    _ = @import("src/semantic_root_law_tests.zig");
}
