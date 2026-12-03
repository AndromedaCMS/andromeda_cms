// Long-running Node process behind Andromeda::Script::NodeRuntime.
//
// Reads one JSON document per line from stdin (the runtime.js input), runs
// it in a fresh `vm` context so files cannot see each other's globals, and
// writes one line back: runtime.js's JSON result. stdout carries only these
// lines; anything content prints goes nowhere (see runtime.js's console).
//
// A `vm` context is not a security boundary. MDX is trusted, author-written
// content, as in Astro, which runs it in Node with full access.
"use strict";

const fs = require("node:fs");
const path = require("node:path");
const readline = require("node:readline");
const vm = require("node:vm");

const runtime = new vm.Script(fs.readFileSync(path.join(__dirname, "runtime.js"), "utf8"), {
  filename: "andromeda/runtime.js",
});

async function render(line) {
  const context = vm.createContext({});
  runtime.runInContext(context);
  return context.__andromedaRender(line);
}

const lines = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let queue = Promise.resolve();

lines.on("line", (line) => {
  // One request at a time, in order: the host waits for each answer.
  queue = queue.then(async () => {
    let result;
    try {
      result = await render(line);
    } catch (error) {
      result = JSON.stringify({ ok: false, error: String(error && error.stack ? error.stack : error) });
    }
    process.stdout.write(result + "\n");
  });
});
