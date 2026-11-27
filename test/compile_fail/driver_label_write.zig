const kosmos = @import("kosmos").internal;

export fn forge(session: *kosmos.Session) void {
    session.driver.selected.sealed.?.content.value.hooks = .{};
}
