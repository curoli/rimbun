// npm's engine-strict protects dependency installation; the lifecycle hooks
// also check the runtime when node_modules already exists.
const [major, minor] = process.versions.node.split(".").map(Number);
if (major !== 24 || minor < 11) {
  console.error(
    `Rimbun frontend requires Node.js 24 LTS (24.11.0 or newer within 24.x); found ${process.version}.`,
  );
  process.exitCode = 1;
}
