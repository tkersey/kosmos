test {
    _ = @import("src/direct/tests.zig");
    _ = @import("src/semantic/trusted_tests.zig");
    _ = @import("src/interpreter_v2/tenure.zig");
}
