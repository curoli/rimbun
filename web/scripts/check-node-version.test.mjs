import assert from "node:assert/strict";
import test from "node:test";
import { supportsNodeVersion } from "./supported-node-version.mjs";

test("only supported stable Node 24 versions pass the frontend runtime guard", () => {
  for (const version of ["v24.11.0", "v24.11.0+build", "v24.24.0", "v24.99.1"]) {
    assert.equal(supportsNodeVersion(version), true, version);
  }
  for (const version of ["v20.20.2", "v22.18.0", "v24.10.9", "v24.11.0-rc.1", "v24.24.0-nightly", "v25.0.0", "invalid"]) {
    assert.equal(supportsNodeVersion(version), false, version);
  }
});
