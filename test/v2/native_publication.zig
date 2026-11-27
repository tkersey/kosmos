//! Exercise the public Kosmos module as a native consumer sees it.
test {
    _ = @import("publication.zig");
    _ = @import("host.zig");
}
