// npm's engine-strict protects dependency installation; the lifecycle hooks
// also check the runtime when node_modules already exists.
import { supportsNodeVersion } from "./supported-node-version.mjs";

if (!supportsNodeVersion(process.version)) {
  console.error(
    `Rimbun frontend requires Node.js 24 LTS (24.11.0 or newer within 24.x); found ${process.version}.`,
  );
  process.exitCode = 1;
}
