const test = require("node:test");
const assert = require("node:assert/strict");
const express = require("express");
process.env.JWT_SECRET = "timeline-test-secret-with-more-than-32-chars";
const { generateToken } = require("../utils/jwt");
const { parseRecord } = require("../utils/caseTimeline");
const A = "11111111-1111-4111-8111-111111111111",
  B = "22222222-2222-4222-8222-222222222222";
const body = {
  id: "33333333-3333-4333-8333-333333333333",
  event_at: "2026-11-20T12:00:00+08:00",
  title: "排查超时",
  type: "technical",
  background: "项目联调",
  description: "调用超时",
  process: "检查连接",
  conclusion: "调整超时",
  reflection: "记录边界",
  tags: ["Node", "Node"],
};
test("validate fixed fields and normalize time/tags", () => {
  const parsed = parseRecord(body);
  assert.equal(parsed.event_at, "2026-11-20T04:00:00.000Z");
  assert.deepEqual(parsed.tags, ["Node"]);
  for (const override of [
    { type: "unknown" },
    { event_at: "2026-11-20" },
    { reflection: "" },
    { title: "x".repeat(121) },
    { tags: ["x".repeat(41)] },
  ])
    assert.throws(() => parseRecord({ ...body, ...override }));
});
test("HTTP ownership, append-only methods, retries, and filtering", async () => {
  const rows = [],
    versions = [];
  class Query {
    constructor(table) {
      this.table = table;
      this.filters = [];
      this.bounds = [0, 999];
    }
    select() {
      return this;
    }
    eq(k, v) {
      this.filters.push((r) => r[k] === v);
      return this;
    }
    order() {
      return this;
    }
    range(a, b) {
      this.bounds = [a, b];
      return this;
    }
    contains(k, values) {
      this.filters.push((r) => values.every((v) => r[k].includes(v)));
      return this;
    }
    gte(k, v) {
      this.filters.push((r) => r[k] >= v);
      return this;
    }
    lte(k, v) {
      this.filters.push((r) => r[k] <= v);
      return this;
    }
    insert(row) {
      this.row = row;
      return this;
    }
    single() {
      this.one = true;
      return this;
    }
    maybeSingle() {
      this.one = true;
      return this;
    }
    then(resolve, reject) {
      return Promise.resolve()
        .then(() => {
          if (this.row) {
            if (rows.some((r) => r.id === this.row.id))
              return { error: { code: "23505" } };
            const data = { ...this.row, created_at: new Date().toISOString() };
            rows.push(data);
            return { data, error: null };
          }
          const source =
            this.table === "case_timeline_versions"
              ? [...versions].sort((a, b) => b.version - a.version)
              : this.table === "case_timeline_current"
                ? rows.map((row) => {
                    const latest = versions
                      .filter((v) => v.case_id === row.id)
                      .sort((a, b) => b.version - a.version)[0];
                    return {
                      ...row,
                      ...(latest ? latest.payload : {}),
                      version: latest?.version || 1,
                    };
                  })
                : rows;
          const found = source.filter((r) => this.filters.every((fn) => fn(r)));
          return {
            data: this.one
              ? found[0] || null
              : found.slice(this.bounds[0], this.bounds[1] + 1),
            count: found.length,
            error: null,
          };
        })
        .then(resolve, reject);
    }
  }
  const app = express();
  app.use(express.json());
  app.set("hasSupabaseServiceRole", true);
  app.set("supabaseAdmin", {
    from: (table) => new Query(table),
    rpc: async (name, args) => {
      const base = rows.find(
        (row) => row.id === args.p_case_id && row.user_id === args.p_user_id,
      );
      if (!base) return { error: { code: "P0002" } };
      const prior = versions.find((row) => row.id === args.p_request_id);
      if (prior) {
        if (
          prior.case_id === args.p_case_id &&
          prior.expected_version === args.p_expected_version &&
          JSON.stringify(prior.payload) === JSON.stringify(args.p_payload) &&
          prior.change_note === args.p_change_note
        )
          return { data: { replayed: true, version: prior.version } };
        return { error: { code: "23505" } };
      }
      const number = Math.max(
        1,
        ...versions
          .filter((row) => row.case_id === args.p_case_id)
          .map((row) => row.version),
      );
      if (number !== args.p_expected_version)
        return { error: { code: "40001" } };
      versions.push({
        id: args.p_request_id,
        case_id: args.p_case_id,
        user_id: args.p_user_id,
        version: number + 1,
        expected_version: number,
        payload: args.p_payload,
        change_note: args.p_change_note,
        created_at: new Date().toISOString(),
      });
      return { data: { replayed: false, version: number + 1 } };
    },
  });
  app.use("/api/case-timeline", require("../routes/caseTimeline"));
  const server = app.listen(0, "127.0.0.1");
  await new Promise((resolve) => server.once("listening", resolve));
  const base = `http://127.0.0.1:${server.address().port}/api/case-timeline`;
  const request = async (path = "", method = "GET", user = A, value) => {
    const res = await fetch(base + path, {
      method,
      headers: {
        "Content-Type": "application/json",
        ...(user
          ? { Authorization: "Bearer " + generateToken({ userId: user }) }
          : {}),
      },
      ...(value ? { body: JSON.stringify(value) } : {}),
    });
    return { status: res.status, data: await res.json() };
  };
  try {
    assert.equal((await request("", "GET", null)).status, 401);
    assert.equal(
      (await request("", "POST", A, { ...body, reflection: "" })).status,
      400,
    );
    assert.equal(
      (await request("", "POST", A, { ...body, user_id: B })).status,
      201,
    );
    assert.equal(rows[0].user_id, A);
    assert.equal((await request("", "POST", A, body)).status, 200);
    assert.equal(rows.length, 1);
    assert.equal(
      (await request("", "POST", A, { ...body, title: "changed" })).status,
      409,
    );
    assert.equal((await request("/" + body.id, "GET", B)).status, 404);
    for (const method of ["PUT", "PATCH", "DELETE"])
      assert.equal((await request("/" + body.id, method)).status, 405);
    assert.equal(
      (await request("?type=technical&tag=Node")).data.data.total,
      1,
    );
    assert.equal((await request("?type=learning")).data.data.total, 0);
    assert.equal((await request("", "GET", B)).data.data.total, 0);
    assert.equal(
      (await request("?from=2026-11-21T00:00:00Z&to=2026-11-20T00:00:00Z"))
        .status,
      400,
    );
    const versionBody = {
      ...body,
      id: "44444444-4444-4444-8444-444444444444",
      title: "已补充根因",
      tags: ["Updated"],
      expected_version: 1,
      change_note: "补充根因",
    };
    const path = "/" + body.id + "/versions";
    assert.equal(
      (await request(path, "POST", A, { ...versionBody, expected_version: 0 }))
        .status,
      400,
    );
    assert.equal((await request(path, "POST", B, versionBody)).status, 404);
    assert.equal((await request(path, "POST", A, versionBody)).status, 201);
    assert.equal((await request(path, "POST", A, versionBody)).status, 200);
    assert.equal(versions.length, 1);
    assert.equal(
      (await request(path, "POST", A, { ...versionBody, title: "different" }))
        .status,
      409,
    );
    assert.equal(
      (
        await request(path, "POST", A, {
          ...versionBody,
          id: "55555555-5555-4555-8555-555555555555",
        })
      ).status,
      409,
    );
    assert.equal((await request("/" + body.id)).data.data.version, 2);
    assert.equal((await request("?tag=Updated")).data.data.total, 1);
    assert.equal((await request("?tag=Node")).data.data.total, 0);
    const history = (await request(path)).data.data;
    assert.equal(history.total, 2);
    assert.equal(history.list[0].title, "已补充根因");
    assert.equal(history.list[1].title, body.title);
    assert.equal(
      (await request(path + "?limit=1&page=2")).data.data.list[0].version,
      1,
    );
    assert.equal((await request(path, "GET", B)).status, 404);
    assert.equal((await request(path, "DELETE")).status, 405);
    assert.equal(rows[0].title, body.title);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});
