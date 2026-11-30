// k6 load test for jobtrack: page views as the web UI makes them, against a running
// instance. Run with loadtest/run.sh (docs/perf.md has how, and the results).
//
//   PROFILE   smoke     25 page views, one at a time: does every journey work?
//             baseline  a steady 5 page views a second for 3 minutes
//             stress    page views per second stepping up 5, 10, 20, 40, 80, a minute
//                       each, stopping early once p95 is over 2 s or 5% fail
//   BASE_URL  default https://localhost:9443; through tailscale serve, which adds the
//             caller's Tailscale login
//   LOGIN     sent as Tailscale-User-Login, only when calling the api directly
//             (http://127.0.0.1:8090 on the Pi), bypassing tailscale serve
//   FIXTURES  applications to create first (default 150): a busy job search's board
//
// Production has real data, so everything the test writes goes under one company named
// "k6 load test <time>", and teardown deletes it with all its applications (their events
// and notes go with them). Setup first deletes any such company a crashed run left.
import http from "k6/http";
import { check, fail } from "k6";

const BASE = (__ENV.BASE_URL || "https://localhost:9443").replace(/\/$/, "");
const PROFILE = __ENV.PROFILE || "smoke";
const FIXTURES = Number(__ENV.FIXTURES || 150);
const PREFIX = "k6 load test";

const params = { headers: { "Content-Type": "application/json" } };
if (__ENV.LOGIN) {
  params.headers["Tailscale-User-Login"] = __ENV.LOGIN;
}

const profiles = {
  smoke: { executor: "shared-iterations", vus: 1, iterations: 25 },
  baseline: {
    executor: "constant-arrival-rate",
    rate: 5,
    timeUnit: "1s",
    duration: "3m",
    preAllocatedVUs: 10,
    maxVUs: 50,
  },
  stress: {
    executor: "ramping-arrival-rate",
    startRate: 5,
    timeUnit: "1s",
    preAllocatedVUs: 20,
    maxVUs: 200,
    stages: [
      { target: 5, duration: "1m" },
      { target: 10, duration: "15s" },
      { target: 10, duration: "1m" },
      { target: 20, duration: "15s" },
      { target: 20, duration: "1m" },
      { target: 40, duration: "15s" },
      { target: 40, duration: "1m" },
      { target: 80, duration: "15s" },
      { target: 80, duration: "1m" },
    ],
  },
};
if (!profiles[PROFILE]) {
  throw new Error(`PROFILE must be one of ${Object.keys(profiles).join(", ")}; got ${PROFILE}`);
}

// Requests are named by route, so /applications/17 and /applications/18 add up.
const routes = [
  "GET /api/v1/applications",
  "GET /api/v1/postings",
  "GET /api/v1/postings (next page)",
  "GET /api/v1/watches",
  "GET /api/v1/companies",
  "GET /api/v1/applications/{id}",
  "GET /api/v1/applications/{id}/timeline",
  "GET /api/v1/applications/{id}/notes",
  "GET /api/v1/applications/{id}/contacts",
  "GET /api/v1/contacts",
  "GET /api/v1/stats",
  "POST /api/v1/applications",
  "POST /api/v1/applications/{id}/transitions",
  "POST /api/v1/applications/{id}/notes",
];

// The SLO's targets (docs/SLOs.md) apply to the page views; setup and teardown don't
// count. Per-route thresholds that can't fail make k6 report every route separately.
const thresholds = {
  "http_req_failed{scenario:load}": [{ threshold: "rate<0.005" }],
  "http_req_duration{scenario:load}": [{ threshold: "p(95)<300" }],
};
for (const r of routes) {
  thresholds[`http_req_duration{name:${r}}`] = ["max>=0"];
}
if (PROFILE === "stress") {
  // Stop once it's clearly overloaded: past that, more load only measures the queue.
  thresholds["http_req_duration{scenario:load}"].push({
    threshold: "p(95)<2000",
    abortOnFail: true,
    delayAbortEval: "20s",
  });
  thresholds["http_req_failed{scenario:load}"].push({ threshold: "rate<0.05", abortOnFail: true, delayAbortEval: "20s" });
}

export const options = {
  scenarios: { load: profiles[PROFILE] },
  thresholds,
  summaryTrendStats: ["avg", "min", "med", "p(90)", "p(95)", "p(99)", "max", "count"],
  // A full minute: setup makes FIXTURES applications one after another.
  setupTimeout: "5m",
  teardownTimeout: "5m",
  userAgent: "jobtrack-loadtest (k6)",
};

function url(path, query) {
  const q = query
    ? "?" +
      Object.entries(query)
        .map(([k, v]) => `${k}=${encodeURIComponent(v)}`)
        .join("&")
    : "";
  return `${BASE}${path}${q}`;
}

function get(name, path, query) {
  const res = http.get(url(path, query), { ...params, tags: { name } });
  check(res, { [`${name}: 200`]: (r) => r.status === 200 });
  return res;
}

function post(name, path, body, want = 201) {
  const res = http.post(url(path), JSON.stringify(body), { ...params, tags: { name } });
  check(res, { [`${name}: ${want}`]: (r) => r.status === want });
  return res;
}

function del(path) {
  const res = http.del(url(path), null, { ...params, tags: { name: "teardown DELETE" } });
  if (res.status !== 204 && res.status !== 404) {
    fail(`DELETE ${path}: ${res.status} ${res.body}`);
  }
}

function must(res, what) {
  if (res.status < 200 || res.status > 299) {
    fail(`${what}: ${res.status} ${res.body}`);
  }
  return res.json();
}

function pick(list) {
  return list[Math.floor(Math.random() * list.length)];
}

// deleteCompany removes a test company: its applications first (the database won't
// delete a company that still has some), then the company.
function deleteCompany(id) {
  for (;;) {
    const page = must(
      http.get(url("/api/v1/applications", { company_id: id, limit: 200 }), { ...params, tags: { name: "teardown GET" } }),
      "list the test applications",
    );
    if (page.applications.length === 0) {
      break;
    }
    for (const a of page.applications) {
      del(`/api/v1/applications/${a.id}`);
    }
  }
  del(`/api/v1/companies/${id}`);
}

// A spread of stages, as a real board has: [status to move to, how many of each 10].
const spread = [
  ["wishlist", 3],
  ["applied", 3],
  ["screening", 1],
  ["interviewing", 1],
  ["rejected", 2],
];
// New applications start as applied unless created as wishlist; then these moves.
const pathTo = {
  wishlist: [],
  applied: [],
  screening: ["screening"],
  interviewing: ["screening", "interviewing"],
  rejected: ["rejected"],
};

export function setup() {
  const companies = must(http.get(url("/api/v1/companies"), { ...params, tags: { name: "setup GET" } }), "list companies");
  for (const c of companies.companies.filter((c) => c.name.startsWith(PREFIX))) {
    console.log(`deleting ${c.name}, left by an earlier run`);
    deleteCompany(c.id);
  }

  const company = must(
    http.post(url("/api/v1/companies"), JSON.stringify({ name: `${PREFIX} ${new Date().toISOString()}` }), {
      ...params,
      tags: { name: "setup POST" },
    }),
    "create the test company",
  );
  const statuses = spread.flatMap(([s, n]) => Array(n).fill(s));
  const apps = [];
  for (let i = 0; i < FIXTURES; i++) {
    const status = statuses[i % statuses.length];
    const app = must(
      http.post(
        url("/api/v1/applications"),
        JSON.stringify({
          company_id: company.id,
          role: `Load test role ${i + 1}`,
          location: "Bengaluru",
          source: "k6",
          status: status === "wishlist" ? "wishlist" : "applied",
        }),
        { ...params, tags: { name: "setup POST" } },
      ),
      "create a test application",
    );
    for (const to of pathTo[status]) {
      must(
        http.post(url(`/api/v1/applications/${app.id}/transitions`), JSON.stringify({ to }), {
          ...params,
          tags: { name: "setup POST" },
        }),
        "move a test application",
      );
    }
    must(
      http.post(url(`/api/v1/applications/${app.id}/notes`), JSON.stringify({ body: "Recruiter call went well." }), {
        ...params,
        tags: { name: "setup POST" },
      }),
      "add a note",
    );
    apps.push(app.id);
  }
  console.log(`made ${FIXTURES} test applications under company ${company.id}`);
  return { companyId: company.id, apps };
}

export function teardown(data) {
  deleteCompany(data.companyId);
  console.log(`deleted test company ${data.companyId} and its applications`);
}

// The journeys: what each page of the UI asks for when it opens.
const journeys = [
  [30, board],
  [30, inbox],
  [20, application],
  [10, stats],
  [10, addApplication],
];
const totalWeight = journeys.reduce((n, [w]) => n + w, 0);

export default function (data) {
  let r = Math.random() * totalWeight;
  for (const [w, journey] of journeys) {
    if ((r -= w) < 0) {
      return journey(data);
    }
  }
}

// The board: every application, up to 200 per page.
function board() {
  get("GET /api/v1/applications", "/api/v1/applications", { limit: 200 });
}

// The postings inbox: the watches and companies for its filters, the first 50 postings
// (a third of the time for one company), and a third of the time "Load more".
function inbox() {
  get("GET /api/v1/watches", "/api/v1/watches");
  const companies = get("GET /api/v1/companies", "/api/v1/companies").json("companies") || [];
  const query = { limit: 50 };
  if (Math.random() < 1 / 3 && companies.length > 0) {
    query.company_id = pick(companies).id;
  }
  const page = get("GET /api/v1/postings", "/api/v1/postings", query);
  const next = page.status === 200 ? page.json("next_cursor") : null;
  if (next && Math.random() < 1 / 3) {
    get("GET /api/v1/postings (next page)", "/api/v1/postings", { ...query, cursor: next });
  }
}

// One application's page: details, stage history, notes and contacts.
function application(data) {
  const id = pick(data.apps);
  get("GET /api/v1/applications/{id}", `/api/v1/applications/${id}`);
  get("GET /api/v1/applications/{id}/timeline", `/api/v1/applications/${id}/timeline`);
  get("GET /api/v1/applications/{id}/notes", `/api/v1/applications/${id}/notes`);
  get("GET /api/v1/applications/{id}/contacts", `/api/v1/applications/${id}/contacts`);
  get("GET /api/v1/contacts", "/api/v1/contacts");
}

function stats() {
  get("GET /api/v1/stats", "/api/v1/stats");
}

// Adding an application to the wishlist, marking it applied, and noting why.
function addApplication(data) {
  const res = post("POST /api/v1/applications", "/api/v1/applications", {
    company_id: data.companyId,
    role: "Load test role (added)",
    source: "k6",
    status: "wishlist",
  });
  if (res.status !== 201) {
    return;
  }
  const id = res.json("id");
  post("POST /api/v1/applications/{id}/transitions", `/api/v1/applications/${id}/transitions`, { to: "applied" });
  post("POST /api/v1/applications/{id}/notes", `/api/v1/applications/${id}/notes`, { body: "Referred by a friend." });
}

// The summary as k6 prints it, plus summary.json for docs/perf.md.
export function handleSummary(data) {
  return {
    stdout: textSummary(data),
    [`/results/${PROFILE}-summary.json`]: JSON.stringify(data, null, 2),
  };
}

function ms(v) {
  return v === undefined ? "-" : v < 10 ? v.toFixed(1) : Math.round(v).toString();
}

// One row per route: requests, median, p95, p99, max (ms), and failed checks.
function textSummary(data) {
  const m = data.metrics;
  const lines = [`\njobtrack load test: ${PROFILE} against ${BASE}\n`];
  const load = m["http_req_duration{scenario:load}"];
  const failed = m["http_req_failed{scenario:load}"];
  const iters = m.iterations;
  if (load) {
    lines.push(
      `page views ${iters ? iters.values.count : 0} (${iters ? iters.values.rate.toFixed(1) : 0}/s), ` +
        `requests ${load.values.count}, failed ${failed ? (failed.values.rate * 100).toFixed(2) : 0}%`,
    );
    lines.push(`all requests: median ${ms(load.values.med)} ms, p95 ${ms(load.values["p(95)"])} ms, p99 ${ms(load.values["p(99)"])} ms\n`);
  }
  lines.push(`${"route".padEnd(46)} ${"count".padStart(6)} ${"med".padStart(6)} ${"p95".padStart(6)} ${"p99".padStart(6)} ${"max".padStart(6)}`);
  for (const r of routes) {
    const t = m[`http_req_duration{name:${r}}`];
    if (!t || !t.values.count) {
      continue;
    }
    const v = t.values;
    lines.push(
      `${r.padEnd(46)} ${String(v.count).padStart(6)} ${ms(v.med).padStart(6)} ${ms(v["p(95)"]).padStart(6)} ${ms(v["p(99)"]).padStart(6)} ${ms(v.max).padStart(6)}`,
    );
  }
  lines.push("");
  for (const [name, t] of Object.entries(m)) {
    if (t.thresholds) {
      for (const [th, res] of Object.entries(t.thresholds)) {
        if (!th.startsWith("max>=")) {
          lines.push(`${res.ok ? "ok  " : "FAIL"} ${name} ${th}`);
        }
      }
    }
  }
  const checks = m.checks;
  if (checks) {
    lines.push(`checks passed: ${(checks.values.rate * 100).toFixed(2)}% (${checks.values.passes} of ${checks.values.passes + checks.values.fails})`);
  }
  return lines.join("\n") + "\n";
}
