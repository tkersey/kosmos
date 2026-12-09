test {
    _ = @import("src/interpreter_v2/resident_binding_tests.zig");
    _ = @import("test/v2/native_decode.zig");
    _ = @import("test/v2/control_provenance.zig");
    _ = @import("test/v2/control_provenance_alias.zig");
    _ = @import("test/v2/implicit_disposal.zig");
    _ = @import("test/v2/refusal_entries.zig");
}
