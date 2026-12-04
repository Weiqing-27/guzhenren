// ai-lingma-start 2026-12-04 11:01:20 weiqing
const router = require('express').Router();
const { randomBytes, randomUUID } = require('node:crypto');
const wechat = require('./wechat');
const actions = new Set(['get', 'create', 'join', 'rotate', 'subscribe', 'saveDish', 'deleteDish', 'publish', 'order', 'status']);
const categories = new Set(['荤菜', '家常', '素菜', '主食', '汤羹', '其他']);
const statuses = new Set(['accepted', 'done', 'cancelled']);
const familyId = /^f-[a-f0-9]{30}$/;
const dishId = /^[a-z0-9-]{1,48}$/;
const bucket = 'family-menu-photos';
function check(condition, message) {
  if (!condition) throw Object.assign(new Error(message), { status: 400 });
}
function field(value, limit, label, required = true) {
  const text = typeof value === 'string' ? value.trim() : '';
  check(Array.from(text).length <= limit && (!required || text), label + '长度不符合要求');
  return text;
}
function date(value) {
  const limit = new Date(Date.now() + (8 + 30 * 24) * 3600000).toISOString().slice(0, 10);
  check(typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value) && value >= '0001-01-01' && value <= limit, '请选择有效的用餐日期');
  const parsed = new Date(value + 'T00:00:00Z');
  check(!Number.isNaN(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value, '请选择有效的用餐日期');
  return value;
}
function validId(value, pattern) {
  return typeof value === 'string' && pattern.test(value);
}
function payload(action, body) {
  if (action === 'create') return {
    name: field(body.name, 18, '家庭名称'),
    newFamily: 'f-' + randomBytes(15).toString('hex'),
    newInvite: randomBytes(16).toString('hex')
  };
  if (action === 'join') {
    check(validId(body.target, familyId), '邀请链接无效');
    return { target: body.target, invite: validId(body.invite, /^[a-f0-9]{32}$/) ? body.invite : '' };
  }
  if (action === 'get') return { date: date(body.date) };
  check(validId(body.familyId, familyId), '请先选择家庭');
  const base = { familyId: body.familyId };
  switch (action) {
    case 'rotate': return { ...base, newInvite: randomBytes(16).toString('hex') };
    case 'subscribe': return { ...base, templateId: field(body.templateId, 256, '模板 ID') };
    case 'deleteDish':
      check(validId(body.id, dishId), '菜品编号无效');
      return { ...base, id: body.id };
    case 'saveDish':
      check(validId(body.id || body.newId, dishId) && categories.has(body.category), '请选择有效的菜品和分类');
      return { ...base, id: body.id || '', newId: body.newId || '', name: field(body.name, 20, '菜名'),
        category: body.category, description: field(body.description, 60, '菜品描述', false), clearImage: body.clearImage === true };
    case 'publish': {
      const { ids, time } = body;
      check(Array.isArray(ids) && ids.length >= 1 && ids.length <= 20 && new Set(ids).size === ids.length &&
        ids.every(id => validId(id, dishId)), '每份菜单可选 1–20 道菜');
      check(validId(time, /^(?:[01][0-9]|2[0-3]):[0-5][0-9]$/), '请选择有效的开饭时间');
      return { ...base, date: date(body.date), ids, time, note: field(body.note, 60, '菜单备注', false) };
    }
    case 'order': {
      const { items, id } = body;
      check(validId(id, /^[a-z0-9-]{8,48}$/), '请重新打开点菜篮');
      check(Array.isArray(items) && items.length >= 1 && items.length <= 20 &&
        items.every(item => item && validId(item.id, dishId) && Number.isInteger(item.quantity) &&
          item.quantity >= 1 && item.quantity <= 20) && new Set(items.map(item => item.id)).size === items.length,
      '每单可点 1–20 种菜，每道菜最多点 20 份');
      return { ...base, date: date(body.date), id, name: field(body.name, 12, '称呼'),
        note: field(body.note, 80, '备注', false), items: items.map(({ id, quantity }) => ({ id, quantity })) };
    }
    case 'status':
      check(validId(body.id, /^[a-z0-9-]{8,48}$/) && statuses.has(body.status), '订单操作无效');
      return { ...base, date: date(body.date), id: body.id, status: body.status };
  }
}
function parsePhoto(encoded) {
  check(typeof encoded === 'string' && encoded.length <= 699052 && /^[A-Za-z0-9+/]+={0,2}$/.test(encoded), '图片最大支持 512 KB');
  const data = Buffer.from(encoded, 'base64');
  check(data.length <= 512 * 1024, '图片最大支持 512 KB');
  const png = data.subarray(0, 8).toString('hex') === '89504e470d0a1a0a';
  check(png || data.subarray(0, 3).toString('hex') === 'ffd8ff', '请选择 JPG 或 PNG 图片');
  return { data, extension: png ? 'png' : 'jpg', contentType: png ? 'image/png' : 'image/jpeg' };
}
async function removePhoto(storage, path) {
  if (!path) return;
  try {
    const { error } = await storage.remove([path]);
    if (error) console.warn('[family-menu] 旧图片清理未完成', error.statusCode);
  } catch {
    console.warn('[family-menu] 旧图片清理未完成');
  }
}
async function signPhotos(storage, dishes) {
  const paths = dishes.map(dish => dish.photo).filter(Boolean);
  let signed = new Map();
  if (paths.length) {
    try {
      const { data, error } = await storage.createSignedUrls(paths, 600);
      if (error) throw error;
      signed = new Map(data.map(item => [item.path, item.signedUrl]));
    } catch {
      console.warn('[family-menu] 无法获取菜品图片链接');
    }
  }
  return dishes.map(({ photo, ...dish }) => ({ ...dish, hasImage: Boolean(photo), image: signed.get(photo) || '' }));
}
function respond(handler) {
  return async (req, res) => {
    res.set('Cache-Control', 'no-store');
    try {
      res.json({ ok: true, data: await handler(req) });
    } catch (error) {
      const status = error.status || (/^PT4\d\d$/.test(error.code || '') && Number(error.code.slice(2))) || 500;
      if (status === 500) console.error('[family-menu] 请求失败', error.code || error.name);
      res.status(status).json({ ok: false, message: status === 500 ? '暂时无法完成操作，请稍后再试' : error.message });
    }
  };
}
router.post('/login', respond(async req => {
  const code = req.body && req.body.code;
  check(typeof code === 'string' && code.length >= 1 && code.length <= 128, '缺少微信登录凭证');
  return { token: await wechat.login(code) };
}));
router.post('/actions', respond(async req => {
  const actor = wechat.authenticate(req.get('authorization'));
  const body = req.body || {};
  const { action } = body;
  check(actions.has(action), '操作无效');
  const args = payload(action, body);
  const supabase = req.app.get('supabaseAdmin');
  const storage = supabase.storage.from(bucket);
  const template = wechat.template();
  const run = async (verb, payload) => {
    const { data, error } = await supabase.rpc('family_menu_action', { actor, verb, payload, template_id: template.id });
    if (error) throw error;
    return data;
  };
  if (action === 'saveDish' && body.imageBase64) {
    const photo = parsePhoto(body.imageBase64);
    const target = await run('photoTarget', args);
    const path = target.familyId + '/' + randomUUID() + '.' + photo.extension;
    const { error } = await storage.upload(path, photo.data, { contentType: photo.contentType });
    if (error) throw error;
    args.newPhoto = path;
  }
  let result;
  try {
    result = await run(action, args);
  } catch (error) {
    if (args.newPhoto && /^PT4\d\d$/.test(error.code || '')) await removePhoto(storage, args.newPhoto);
    throw error;
  }
  if (action === 'get') return { ...result, dishes: await signPhotos(storage, result.dishes) };
  if (action === 'publish') return wechat.notify(result, args.familyId, template);
  if (action === 'create' || action === 'join') return result;
  await removePhoto(storage, result.orphan);
  return {};
}));
module.exports = router;
// ai-lingma-end 2026-12-04 11:01:20 weiqing
