const kosmos = @import("kosmos").internal;

export fn forge(runtime: *kosmos.RuntimeArtifact) void {
    runtime.sealed.?.identity = @splat(0);
}
