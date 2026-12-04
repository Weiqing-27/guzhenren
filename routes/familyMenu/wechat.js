// ai-lingma-start 2026-12-04 11:01:20 weiqing
const { createHmac } = require('node:crypto');
const jwt = require('jsonwebtoken');
const issuer = 'guzhenren/family-menu';
const audience = 'family-menu-miniprogram';
const wechatAPI = 'https://api.weixin.qq.com';
let cachedToken;
let tokenRequest;
function settings() {
  const appid = process.env.FAMILY_MENU_WX_APPID;
  const sharedSecret = appid === process.env.WECHAT_MINI_APPID ? process.env.WECHAT_MINI_SECRET : undefined;
  const secret = process.env.FAMILY_MENU_WX_SECRET || sharedSecret;
  const jwtSecret = process.env.JWT_SECRET;
  if (!/^wx[a-f0-9]{16}$/i.test(appid || '') || !secret || !jwtSecret || jwtSecret.length < 32) {
    throw Object.assign(new Error('家庭点菜微信登录尚未配置'), { status: 503 });
  }
  return { appid, secret, signingKey: createHmac('sha256', jwtSecret).update(issuer).digest() };
}
function template() {
  const id = process.env.FAMILY_MENU_TEMPLATE_ID || '';
  const summary = process.env.FAMILY_MENU_SUMMARY_KEY || '';
  const date = process.env.FAMILY_MENU_DATE_KEY || '';
  const requestedState = process.env.FAMILY_MENU_MESSAGE_STATE;
  const state = ['developer', 'trial', 'formal'].includes(requestedState) ? requestedState : 'formal';
  return { id: /^thing\d+$/.test(summary) && /^(date|time)\d+$/.test(date) ? id : '', summary, date, state };
}
async function request(path, params, body) {
  const url = new URL(path, wechatAPI);
  url.search = new URLSearchParams(params);
  const response = await fetch(url, {
    method: body ? 'POST' : 'GET',
    headers: body ? { 'Content-Type': 'application/json' } : undefined,
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(5000)
  });
  if (!response.ok) throw Object.assign(new Error('微信服务暂时不可用'), { status: 502 });
  return response.json();
}
async function login(code) {
  const { appid, secret, signingKey } = settings();
  const result = await request('/sns/jscode2session', { appid, secret, js_code: code, grant_type: 'authorization_code' });
  if (result.errcode || !/^[a-zA-Z0-9_-]{1,128}$/.test(result.openid || '')) {
    throw Object.assign(new Error('微信登录失败，请重试'), { status: result.errcode === -1 ? 502 : 401 });
  }
  return jwt.sign({}, signingKey, { issuer, audience, subject: appid + ':' + result.openid, expiresIn: '24h', algorithm: 'HS256' });
}
function authenticate(header) {
  const { appid, signingKey } = settings();
  try {
    const token = /^Bearer ([^\s]+)$/.exec(header || '');
    const claims = jwt.verify(token && token[1], signingKey, { issuer, audience, algorithms: ['HS256'] });
    if (typeof claims.sub === 'string' && claims.sub.startsWith(appid + ':')) return claims.sub;
  } catch (error) {
    if (!(error instanceof jwt.JsonWebTokenError)) throw error;
  }
  throw Object.assign(new Error('请重新登录'), { status: 401 });
}
async function accessToken() {
  const { appid, secret } = settings();
  if (cachedToken && cachedToken.appid === appid && cachedToken.until > Date.now()) return cachedToken.value;
  if (!tokenRequest) {
    tokenRequest = request('/cgi-bin/stable_token', {}, { appid, secret, grant_type: 'client_credential' })
      .then(result => {
        if (!result.access_token) throw new Error('微信通知凭证不可用');
        cachedToken = { appid, value: result.access_token, until: Date.now() + Math.max(0, result.expires_in - 120) * 1000 };
        return cachedToken.value;
      })
      .finally(() => { tokenRequest = null; });
  }
  return tokenRequest;
}
async function notify(delivery, familyId, config) {
  const { recipients, summary, date, time } = delivery;
  if (!recipients.length) return { sent: 0, failed: 0 };
  let token;
  try {
    token = await accessToken();
  } catch {
    return { sent: 0, failed: recipients.length };
  }
  const results = await Promise.all(recipients.map(async openid => {
    try {
      const result = await request('/cgi-bin/message/subscribe/send', { access_token: token }, {
        touser: openid,
        template_id: config.id,
        miniprogram_state: config.state,
        page: 'pages/index/index?f=' + familyId + '&date=' + date,
        lang: 'zh_CN',
        data: {
          [config.summary]: { value: Array.from(summary).slice(0, 20).join('') },
          [config.date]: { value: config.date.startsWith('time') ? date + ' ' + time : date }
        }
      });
      if (result.errcode === 40001 || result.errcode === 42001) cachedToken = null;
      return result.errcode === 0;
    } catch {
      return false;
    }
  }));
  const sent = results.filter(Boolean).length;
  return { sent, failed: results.length - sent };
}
module.exports = { login, authenticate, notify, template };
// ai-lingma-end 2026-12-04 11:01:20 weiqing
