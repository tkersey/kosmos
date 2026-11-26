const kosmos = @import("kosmos");

export fn forge(session: *kosmos.Session) void {
    _ = kosmos.Prepared.share(session.prepared, session.driver.selected);
}
