const kosmos = @import("kosmos");

export fn forge(session: *kosmos.Session) void {
    _ = kosmos.Prepared.share(&session.driver.guest, &session.driver.selected);
}
