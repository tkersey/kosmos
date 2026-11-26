const kosmos = @import("kosmos");

export fn forge(runtime: *kosmos.RuntimeArtifact) void {
    runtime.sealed.?.identity = @splat(0);
}
