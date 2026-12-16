// Ablauf bei Nutzungslimit: Gemini springt ein, Claude macht den Feinschliff und die Abnahme.
// GitHub und Docker sind simuliert.
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loadConfig, setFactoryLogin, tick } from "./main.ts";

const codexAuthDir = mkdtempSync(join(tmpdir(), "sf-codex-auth-"));
writeFileSync(join(codexAuthDir, "auth.json"), "{}");
process.env.CODEX_AUTH_DIR = codexAuthDir;
process.env.CLAUDE_CODE_OAUTH_TOKEN = "test";
process.env.GEMINI_API_KEY = "test";

const issue = { number: 7, title: "t", body: "Spec: x", url: "https://x/issues/7", labels: [{ name: "factory" }], comments: [] as any[] };
let container: Record<string, any> | null = null;
let runs: { provider: string; phase: string; polish: boolean }[] = [];

(globalThis as any).Bun = {
  spawn(cmd: string[], opts: any) {
    const done = (async () => {
      const stdin = opts.stdin instanceof Blob ? await opts.stdin.text() : "";
      const [tool, a, b] = cmd;
      if (tool === "gh" && a === "issue" && b === "list") return cmd.includes("closed") ? "[]" : JSON.stringify([issue]);
      if (tool === "gh" && a === "issue" && b === "view") return JSON.stringify(issue);
      if (tool === "gh" && a === "issue" && b === "edit") {
        cmd.forEach((arg, i) => {
          if (arg === "--add-label") issue.labels.push({ name: cmd[i + 1] });
          if (arg === "--remove-label") issue.labels = issue.labels.filter((l) => l.name !== cmd[i + 1]);
        });
      }
      if (tool === "gh" && a === "issue" && b === "comment") issue.comments.push({ author: { login: "alex" }, body: stdin, createdAt: new Date().toISOString() });
      if (tool === "gh" && a === "pr" && b === "list") return JSON.stringify([{ number: 1, url: "https://x/pull/1", state: "OPEN" }]);
      if (tool === "gh" && a === "pr" && b === "diff") return "src/app/page.tsx\n";
      if (tool === "gh" && a === "api" && String(b).includes("/git/ref/heads/")) return "abc\n";
      if (tool === "gh" && a === "auth") return "token\n";
      if (tool === "docker" && a === "run") {
        const labels: Record<string, string> = {};
        cmd.forEach((arg, i) => { if (arg === "--label") { const [k, v] = cmd[i + 1].split("="); labels[k] = v; } });
        container = labels;
        runs.push({ provider: labels["sf.provider"], phase: labels["sf.phase"], polish: labels["sf.polish"] === "1" });
      }
      if (tool === "docker" && a === "ps") return cmd.includes("label=software-factory=1") && container ? "job\n" : "";
      if (tool === "docker" && a === "inspect") {
        return JSON.stringify([{ Config: { Labels: container }, State: { Running: false, ExitCode: 0, StartedAt: "2026-01-01T00:00:00Z", FinishedAt: "2026-01-01T00:05:00Z" } }]);
      }
      if (tool === "docker" && a === "rm") container = null;
      return "";
    })();
    let ctl: any;
    const stdout = new ReadableStream({ start(c) { ctl = c; } });
    done.then((out) => { ctl.enqueue(new TextEncoder().encode(out)); ctl.close(); });
    return { stdout, stderr: new Blob([""]).stream(), kill() {}, exited: done.then(() => 0) };
  },
};

const dataDir = mkdtempSync(join(tmpdir(), "sf-fallback-"));
const cfg = { ...loadConfig(writeConfig()), dataDir };
function writeConfig() {
  const path = join(mkdtempSync(join(tmpdir(), "sf-cfg-")), "config.json");
  writeFileSync(path, JSON.stringify({ repos: ["a/b"] }));
  return path;
}

/** Was der Agent im Container am Ende hinterlässt */
function agentReports(status: string, result: object = {}) {
  stage(status); // das Label setzt in echt factory-report
  const dir = join(dataDir, "jobs", "a__b__7");
  if (!existsSync(dir)) mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "status.json"), JSON.stringify({ status, pr: "https://x/pull/1" }));
  writeFileSync(join(dir, "verify.json"), JSON.stringify({ ok: true, sha: "abc", results: [{}] }));
  writeFileSync(join(dir, "claude.jsonl"), JSON.stringify({ result: "ok", ...result }) + "\n");
}
const stage = (s: string) => { issue.labels = [{ name: "factory" }, { name: `factory:${s}` }]; };
const last = () => runs[runs.length - 1];
const limit = { is_error: true, result: "You've hit your 5-hour limit · resets 11:59pm (UTC)" };

test("Claude-Limit: Gemini baut, Claude macht Feinschliff und Abnahme", async () => {
  setFactoryLogin("alex");
  stage("approved");
  await tick(cfg);
  assert.deepEqual(last(), { provider: "claude", phase: "build", polish: false });

  agentReports("working", limit); // Claude läuft ins Limit
  await tick(cfg);
  assert.deepEqual(last(), { provider: "gemini", phase: "build", polish: false });

  agentReports("accepting"); // Gemini ist fertig -> erst Feinschliff statt Abnahme
  await tick(cfg);
  assert.deepEqual(last(), { provider: "claude", phase: "build", polish: true });

  const before = runs.length;
  agentReports("working", limit); // Claude noch im Limit: warten, nicht zu Gemini wechseln
  await tick(cfg);
  assert.equal(runs.length, before);

  issue.comments.push({ author: { login: "alex" }, body: "nochmal", createdAt: new Date().toISOString() });
  await tick(cfg);
  assert.deepEqual(last(), { provider: "claude", phase: "build", polish: true });

  agentReports("accepting");
  await tick(cfg);
  assert.deepEqual(last(), { provider: "claude", phase: "accept", polish: false });

  const accepts = runs.length;
  agentReports("review", limit); // Limit in der Abnahme: ebenfalls warten
  await tick(cfg);
  assert.equal(runs.length, accepts);
});

test("OpenAI (/openai): baut und nimmt eigenständig ohne Claude-Feinschliff ab", async () => {
  setFactoryLogin("alex");
  issue.comments = [{ author: { login: "alex" }, body: "/openai", createdAt: new Date().toISOString() }];
  stage("approved");
  await tick(cfg);
  assert.deepEqual(last(), { provider: "openai", phase: "build", polish: false });

  agentReports("accepting"); // OpenAI ist fertig -> direkt Abnahme durch OpenAI, kein Claude-Feinschliff
  await tick(cfg);
  assert.deepEqual(last(), { provider: "openai", phase: "accept", polish: false });
});
