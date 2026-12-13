// Compiles contracts/ with solc-js (same settings as foundry.toml) and
// writes ABI + bytecode artifacts to build/. Fails on any compiler error.
//
// Usage: npm install && node compile.js
const fs = require("fs");
const path = require("path");
const solc = require("solc");

const ROOT = __dirname;
const CONTRACTS_DIR = path.join(ROOT, "contracts");
const BUILD_DIR = path.join(ROOT, "build");

function walk(dir) {
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walk(full));
    else if (entry.name.endsWith(".sol")) out.push(full);
  }
  return out;
}

const sources = {};
for (const file of walk(CONTRACTS_DIR)) {
  const rel = path.relative(ROOT, file).split(path.sep).join("/");
  sources[rel] = { content: fs.readFileSync(file, "utf8") };
}

const input = {
  language: "Solidity",
  sources,
  settings: {
    optimizer: { enabled: true, runs: 200 },
    evmVersion: "cancun",
    outputSelection: {
      "*": { "*": ["abi", "evm.bytecode.object", "evm.deployedBytecode.object"] },
    },
  },
};

function findImports(importPath) {
  // Imports are relative to the importing file; solc passes the path as
  // written, so resolve against every known source directory.
  const candidates = [
    path.join(ROOT, importPath),
    path.join(CONTRACTS_DIR, importPath),
    path.join(CONTRACTS_DIR, "interfaces", path.basename(importPath)),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) {
      return { contents: fs.readFileSync(candidate, "utf8") };
    }
  }
  return { error: `Import not found: ${importPath}` };
}

const output = JSON.parse(solc.compile(JSON.stringify(input), { import: findImports }));

let failed = false;
for (const err of output.errors || []) {
  console.error(err.formattedMessage);
  if (err.severity === "error") failed = true;
}
if (failed) {
  console.error("Compilation FAILED");
  process.exit(1);
}

fs.mkdirSync(BUILD_DIR, { recursive: true });
for (const [file, contracts] of Object.entries(output.contracts)) {
  for (const [name, artifact] of Object.entries(contracts)) {
    const deployedSize = artifact.evm.deployedBytecode.object.length / 2;
    const record = {
      contractName: name,
      sourceName: file,
      abi: artifact.abi,
      bytecode: "0x" + artifact.evm.bytecode.object,
      deployedBytecode: "0x" + artifact.evm.deployedBytecode.object,
      deployedSizeBytes: deployedSize,
    };
    fs.writeFileSync(path.join(BUILD_DIR, `${name}.json`), JSON.stringify(record, null, 2));
    console.log(`${name}: deployed ${deployedSize} bytes (limit 24576) -> build/${name}.json`);
  }
}
console.log("Compilation OK");
