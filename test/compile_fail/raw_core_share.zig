const kosmos = @import("kosmos").internal;

export fn forge(session: *kosmos.Session) void {
    _ = kosmos.Prepared.share(&session.driver.guest, &session.driver.selected);
}
