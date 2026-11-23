const express = require("express");
const { authenticate } = require("../middleware/auth");
const {
  serverClient,
  pagination,
  replyError,
  badRequest,
  notFound,
} = require("../utils/webAccess");
const {
  parseRecord,
  sameRecord,
  TYPES,
  UUID,
} = require("../utils/caseTimeline");
const router = express.Router();
const columns =
  "id,event_at,title,type,background,description,process,conclusion,reflection,tags,created_at";
router.use(authenticate);
function fail(res, error) {
  if (error.code === "40001")
    return res
      .status(409)
      .json({
        code: 409,
        message: "已有新版本，请保留本次内容，重新加载最新版后再编辑",
      });
  if (error.code === "P0002")
    return res.status(404).json({ code: 404, message: "记录不存在或无权访问" });
  if (error.code === "23505")
    return res
      .status(409)
      .json({ code: 409, message: "提交标识已使用，请重新打开编辑" });
  if (["42P01", "PGRST205", "PGRST202", "42883"].includes(error.code))
    return res
      .status(503)
      .json({
        code: 503,
        message: "问题案例时序尚未初始化，请联系管理员执行数据库迁移",
      });
  return replyError(res, error, "读取或追加案例失败，请重试");
}
router.get("/", async (req, res) => {
  try {
    const { page, limit, offset } = pagination(req.query, 20, 50);
    let query = serverClient(req)
      .from("case_timeline_current")
      .select(columns + ",version,updated_at,change_note", { count: "exact" })
      .eq("user_id", req.user.userId);
    if (req.query.type) {
      if (!TYPES.includes(req.query.type)) badRequest("类型无效");
      query = query.eq("type", req.query.type);
    }
    for (const [key, operator] of [
      ["from", "gte"],
      ["to", "lte"],
    ])
      if (req.query[key]) {
        if (
          !/(Z|[+-]\d{2}:\d{2})$/.test(req.query[key]) ||
          !Number.isFinite(Date.parse(req.query[key]))
        )
          badRequest("筛选时间无效");
        query = query[operator](
          "event_at",
          new Date(req.query[key]).toISOString(),
        );
      }
    if (
      req.query.from &&
      req.query.to &&
      Date.parse(req.query.from) > Date.parse(req.query.to)
    )
      badRequest("起始时间不能晚于结束时间");
    if (req.query.q) {
      if (typeof req.query.q !== "string" || req.query.q.length > 120)
        badRequest("关键词过长");
      query = query.ilike(
        "title",
        "%" + req.query.q.replace(/[\\%_]/g, "\\$&") + "%",
      );
    }
    if (req.query.tag) {
      if (typeof req.query.tag !== "string" || req.query.tag.length > 40)
        badRequest("标签无效");
      query = query.contains("tags", [req.query.tag]);
    }
    const { data, count, error } = await query
      .order("event_at", { ascending: false })
      .order("created_at", { ascending: false })
      .order("id", { ascending: false })
      .range(offset, offset + limit - 1);
    if (error) throw error;
    res.json({ code: 200, data: { list: data, total: count, page, limit } });
  } catch (error) {
    return fail(res, error);
  }
});
router.get("/:id/versions", async (req, res) => {
  try {
    if (!UUID.test(req.params.id)) badRequest("记录标识无效");
    const client = serverClient(req),
      { page, limit, offset } = pagination(req.query, 20, 50);
    const base = await client
      .from("case_timeline")
      .select(columns)
      .eq("user_id", req.user.userId)
      .eq("id", req.params.id)
      .maybeSingle();
    if (base.error) throw base.error;
    if (!base.data) notFound();
    const revisions = await client
      .from("case_timeline_versions")
      .select("id,payload,version,created_at,change_note", { count: "exact" })
      .eq("user_id", req.user.userId)
      .eq("case_id", req.params.id)
      .order("version", { ascending: false })
      .range(offset, offset + limit - 1);
    if (revisions.error) throw revisions.error;
    const list = (revisions.data || []).map((row) => ({
      ...row.payload,
      id: req.params.id,
      request_id: row.id,
      version: row.version,
      saved_at: row.created_at,
      change_note: row.change_note,
    }));
    if (offset <= revisions.count && offset + limit > revisions.count)
      list.push({
        ...base.data,
        version: 1,
        saved_at: base.data.created_at,
        change_note: "首次记录",
      });
    res.json({
      code: 200,
      data: { list, total: revisions.count + 1, page, limit },
    });
  } catch (error) {
    return fail(res, error);
  }
});
router.post("/:id/versions", async (req, res) => {
  try {
    if (!UUID.test(req.params.id)) badRequest("记录标识无效");
    const { id, ...payload } = parseRecord(req.body);
    if (
      !Number.isSafeInteger(req.body.expected_version) ||
      req.body.expected_version < 1
    )
      badRequest("原版本号无效");
    if (
      typeof req.body.change_note !== "string" ||
      !req.body.change_note.trim() ||
      req.body.change_note.length > 120
    )
      badRequest("请填写1至120字的修改说明");
    const { data, error } = await serverClient(req).rpc(
      "append_case_timeline_version",
      {
        p_case_id: req.params.id,
        p_user_id: req.user.userId,
        p_request_id: id,
        p_expected_version: req.body.expected_version,
        p_payload: payload,
        p_change_note: req.body.change_note.trim(),
      },
    );
    if (error) throw error;
    const status = data.replayed ? 200 : 201;
    res
      .status(status)
      .json({
        code: status,
        data: { id: req.params.id, version: data.version },
      });
  } catch (error) {
    return fail(res, error);
  }
});
router.get("/:id", async (req, res) => {
  try {
    if (!UUID.test(req.params.id)) badRequest("记录标识无效");
    const { data, error } = await serverClient(req)
      .from("case_timeline_current")
      .select(columns + ",version,updated_at,change_note")
      .eq("user_id", req.user.userId)
      .eq("id", req.params.id)
      .maybeSingle();
    if (error) throw error;
    if (!data) notFound();
    res.json({ code: 200, data });
  } catch (error) {
    return fail(res, error);
  }
});
router.post("/", async (req, res) => {
  try {
    const row = parseRecord(req.body),
      client = serverClient(req);
    const { data, error } = await client
      .from("case_timeline")
      .insert({ ...row, user_id: req.user.userId })
      .select(columns)
      .single();
    if (error?.code === "23505") {
      const existing = await client
        .from("case_timeline")
        .select(columns)
        .eq("user_id", req.user.userId)
        .eq("id", row.id)
        .maybeSingle();
      if (existing.error) throw existing.error;
      if (existing.data && sameRecord(existing.data, row))
        return res.json({ code: 200, data: existing.data });
      return res
        .status(409)
        .json({ code: 409, message: "提交标识已被使用，请刷新后重新追加" });
    }
    if (error) throw error;
    res.status(201).json({ code: 201, data });
  } catch (error) {
    return fail(res, error);
  }
});
router.all(["/", "/:id", "/:id/versions"], (req, res) =>
  res
    .status(405)
    .set("Allow", "GET, POST")
    .json({ code: 405, message: "历史记录只可查看，不允许修改或删除" }),
);
module.exports = router;
