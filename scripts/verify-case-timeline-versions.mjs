const { PGlite } = await import(
  process.env.PGLITE_MODULE || "@electric-sql/pglite"
);
import fs from "node:fs/promises";
import assert from "node:assert/strict";
const db = new PGlite();
await db.waitReady;
await db.exec(
  `CREATE ROLE anon;CREATE ROLE authenticated;CREATE ROLE service_role BYPASSRLS;CREATE TABLE public.users(user_id uuid PRIMARY KEY);INSERT INTO public.users VALUES ('11111111-1111-4111-8111-111111111111'),('22222222-2222-4222-8222-222222222222');`,
);
const root = new URL("../", import.meta.url);
await db.exec(
  await fs.readFile(new URL("sql/20261120-case-timeline.sql", root), "utf8"),
);
await db.exec(
  await fs.readFile(
    new URL("sql/20261123-case-timeline-versions.sql", root),
    "utf8",
  ),
);
const id = "33333333-3333-4333-8333-333333333333",
  user = "11111111-1111-4111-8111-111111111111",
  other = "22222222-2222-4222-8222-222222222222";
await db.query(
  `INSERT INTO public.case_timeline(id,user_id,event_at,title,type,background,description,process,conclusion,reflection,tags) VALUES($1,$2,now(),'Original','technical','Background','Details','Process','Conclusion','Review',ARRAY['Old'])`,
  [id, user],
);
const payload = {
  event_at: "2026-11-23T04:00:00.000Z",
  title: "Edited",
  type: "learning",
  background: "Background",
  description: "Details",
  process: "Process",
  conclusion: "New conclusion",
  reflection: "Review",
  tags: ["New"],
};
const run = (request, expected, p = payload, actor = user) =>
  db.query(
    "SELECT public.append_case_timeline_version($1,$2,$3,$4,$5::jsonb,$6) AS result",
    [id, actor, request, expected, JSON.stringify(p), "Changed conclusion"],
  );
const request = "44444444-4444-4444-8444-444444444444";
await db.exec("SET ROLE service_role");
assert.equal((await run(request, 1)).rows[0].result.version, 2);
assert.equal((await run(request, 1)).rows[0].result.replayed, true);
await assert.rejects(
  run("55555555-5555-4555-8555-555555555555", 1),
  (e) => e.code === "40001",
);
await assert.rejects(
  run("66666666-6666-4666-8666-666666666666", 2, payload, other),
  (e) => e.code === "P0002",
);
await assert.rejects(
  run(request, 1, { ...payload, title: "Collision" }),
  (e) => e.code === "23505",
);
assert.equal(
  (await db.query("SELECT title,version FROM public.case_timeline_current"))
    .rows[0].title,
  "Edited",
);
assert.equal(
  (await db.query("SELECT title FROM public.case_timeline")).rows[0].title,
  "Original",
);
await assert.rejects(
  db.exec("UPDATE public.case_timeline_versions SET change_note='bad'"),
  (e) => e.code === "42501",
);
await db.exec("RESET ROLE");
await assert.rejects(
  db.exec("DELETE FROM public.case_timeline_versions"),
  (e) => e.code === "42501",
);
await assert.rejects(
  db.exec("TRUNCATE public.case_timeline_versions"),
  (e) => e.code === "42501",
);
await db.exec("SET ROLE anon");
await assert.rejects(
  db.exec("SELECT * FROM public.case_timeline_current"),
  (e) => e.code === "42501",
);
await assert.rejects(
  run("77777777-7777-4777-8777-777777777777", 2),
  (e) => e.code === "42501",
);
await db.exec("RESET ROLE");
assert.equal(
  (
    await db.query(
      "SELECT count(*)::int AS total FROM public.case_timeline_versions",
    )
  ).rows[0].total,
  1,
);
console.log(
  "PostgreSQL migration, role privileges, snapshot preservation, replay, conflicts and immutable history passed",
);
await db.close();
