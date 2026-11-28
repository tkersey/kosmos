const errors = @import("errors");

export fn translate(fail: bool) u16 {
    const result: error{UnclassifiedEngineError}!void = if (fail) error.UnclassifiedEngineError;
    errors.stable(result) catch |err| return @intFromError(err);
    return 0;
}
