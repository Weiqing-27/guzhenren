# 问题案例时序：版本编辑

原始记录是 v1，继续保存在 `case_timeline`。编辑只向 `case_timeline_versions` 追加完整快照，不更新 v1 或任何历史版本。默认列表通过只读视图 `case_timeline_current` 读取最新版，标题、类型、标签和时间筛选都在最新版上执行；一条案例始终只占一个时间线节点。

## 接口

- `GET /api/case-timeline`：最新列表，返回 `version`、`updated_at`、`change_note`。
- `GET /api/case-timeline/:id`：编辑前重新读取最新版。
- `GET /api/case-timeline/:id/versions?page=1&limit=20`：按版本号倒序分页，含完整 v1。
- `POST /api/case-timeline/:id/versions`：提交全部内容、随机 UUID `id`、`expected_version` 和 1–120 字 `change_note`。保存结果是新版本号。

所有接口从已验证 JWT 获取账号，忽略客户端伪造的账号字段。SQL 函数仅允许 service_role 调用，服务角色对版本表只有 SELECT 权限，新增通过函数完成。原表与版本表均禁止更新、删除和清空。

数据库函数按案例取得事务级 advisory lock，再核对版本号；旧版本提交返回 409。同一个提交 UUID 和同一内容的重试返回原结果；UUID 被不同内容重复使用时返回 409。前端在网络结果不确定时冻结原提交内容并允许核实重试，不生成新的提交标识。

编辑弹窗会保留冲突时的输入；“重新加载最新版”需明确确认放弃本次未保存内容。历史查看支持分页，历史快照不提供直接编辑入口。

## 上线与验证

1. 基础表已存在时，先执行 `sql/20261123-case-timeline-versions.sql`。脚本不回填、改写或删除历史数据；整份事务执行，严格建表，重复执行会失败而不会覆盖数据。
2. 再发布对应后端，最后发布前端。新后端依赖新增视图/函数；未迁移会返回初始化错误，不能先切后端再等待迁移。
3. 验收同一账号的编辑、历史分页、筛选，以及两个账号之间的隔离。不要将本地 mock 数据写入生产库。

本地 HTTP 回归：`node --test test/case-timeline.test.js`。另有 `scripts/verify-case-timeline-versions.mjs`，使用可选的 `@electric-sql/pglite` PostgreSQL 内核执行两份迁移、角色权限与版本测试；不添加生产依赖。可在临时目录安装该包，再把 `PGLITE_MODULE` 指向它的 `dist/index.js` 后运行脚本。

已通过本地 PostgreSQL 内核验证。2026-11-23 已在 Supabase 正式项目 `whlskeiukggvjaqgfiry` 执行版本迁移，并通过结构与权限核验：原始记录 2 条，最新版视图 2 条，版本快照 0 条；RLS、视图调用者权限、两张表的不可变触发器、服务角色表只读权限、客户端访问限制及追加函数权限均符合预期。执行记录见 `case-timeline-versions-migration-20261123.json`。

本次前后端代码尚未发布，仍需发布后完成线上编辑与历史查看联调。此前浏览器验收使用正式 Vue 组件及模拟 HTTP 响应。
