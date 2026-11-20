const { badRequest } = require('./webAccess');
const TYPES = ['requirement','technical','learning'];
const FIELDS = ['title','background','description','process','conclusion','reflection'];
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
function parseRecord(body) {
  if (!body || !UUID.test(body.id || '')) badRequest('提交标识无效');
  if (!TYPES.includes(body.type)) badRequest('记录类型无效');
  if (typeof body.event_at !== 'string' || !/(Z|[+-]\d{2}:\d{2})$/.test(body.event_at) || !Number.isFinite(Date.parse(body.event_at))) badRequest('事件时间须包含时区');
  const row = { id: body.id, type: body.type, event_at: new Date(body.event_at).toISOString() };
  if (row.event_at < '1900' || row.event_at >= '2101') badRequest('事件时间须在1900至2100年之间');
  for (const key of FIELDS) {
    if (typeof body[key] !== 'string' || !body[key].trim() || body[key].length > (key === 'title' ? 120 : 20000)) badRequest(`${key}不能为空或超出长度限制`);
    row[key] = body[key].trim();
  }
  if (!Array.isArray(body.tags) || body.tags.length > 12 || body.tags.some(tag => typeof tag !== 'string' || !tag.trim() || tag.trim().length > 40)) badRequest('最多12个标签，每个1至40字符');
  row.tags = [...new Set(body.tags.map(tag => tag.trim()))].sort();
  return row;
}
function sameRecord(a,b) { return ['id','type','event_at',...FIELDS,'tags'].every(key => JSON.stringify(key === 'event_at' ? new Date(a[key]).toISOString() : a[key]) === JSON.stringify(b[key])); }
module.exports = { parseRecord, sameRecord, TYPES, UUID };
