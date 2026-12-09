export function prepareRuntime(kernel, guest, artifact, digest) {
  return kernel.prepareRuntime({ guest, artifact, expectedSha256: digest, approvedRoots: [digest] });
}
