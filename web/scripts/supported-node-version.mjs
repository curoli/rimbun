export function supportsNodeVersion(version) {
  const match = /^v24\.(\d+)\.\d+(?:\+[0-9A-Za-z.-]+)?$/.exec(version);
  return match !== null && Number(match[1]) >= 11;
}
