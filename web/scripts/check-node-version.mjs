// npm's engine-strict protects dependency installation; the lifecycle hooks
// also check the runtime when node_modules already exists.
import { pathToFileURL } from "node:url";

export function supportsNodeVersion(version) {
  const match = /^v24\.(\d+)\.\d+(?:\+[0-9A-Za-z.-]+)?$/.exec(version);
  return match !== null && Number(match[1]) >= 11;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href &&
    !supportsNodeVersion(process.version)) {
  console.error(
    `Rimbun frontend requires Node.js 24 LTS (24.11.0 or newer within 24.x); found ${process.version}.`,
  );
  process.exitCode = 1;
}
