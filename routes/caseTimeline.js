const express = require('express');
const { authenticate } = require('../middleware/auth');
const { serverClient, pagination, replyError, badRequest, notFound } = require('../utils/webAccess');
const { parseRecord, sameRecord, TYPES, UUID } = require('../utils/caseTimeline');
const router = express.Router();
const columns = 'id,event_at,title,type,background,description,process,conclusion,reflection,tags,created_at';
router.use(authenticate);
function fail(res,error) { if (['42P01','PGRST205'].includes(error.code)) return res.status(503).json({code:503,message:'问题案例时序尚未初始化，请联系管理员执行数据库迁移'}); return replyError(res,error,'读取或追加案例失败，请重试'); }
router.get('/',async(req,res)=>{
  try {
    const {page,limit,offset}=pagination(req.query,20,50);
    let query=serverClient(req).from('case_timeline').select(columns,{count:'exact'}).eq('user_id',req.user.userId);
    if(req.query.type){if(!TYPES.includes(req.query.type)) badRequest('类型无效');query=query.eq('type',req.query.type);}
    for(const [key,operator] of [['from','gte'],['to','lte']]) if(req.query[key]) { if(!/(Z|[+-]\d{2}:\d{2})$/.test(req.query[key]) || !Number.isFinite(Date.parse(req.query[key]))) badRequest('筛选时间无效');query=query[operator]('event_at',new Date(req.query[key]).toISOString()); }
    if(req.query.from && req.query.to && Date.parse(req.query.from)>Date.parse(req.query.to)) badRequest('起始时间不能晚于结束时间');
    if(req.query.q){if(typeof req.query.q!=='string'||req.query.q.length>120) badRequest('关键词过长');query=query.ilike('title','%'+req.query.q.replace(/[\\%_]/g,'\\$&')+'%');}
    if(req.query.tag){if(typeof req.query.tag!=='string'||req.query.tag.length>40) badRequest('标签无效');query=query.contains('tags',[req.query.tag]);}
    const {data,count,error}=await query.order('event_at',{ascending:false}).order('created_at',{ascending:false}).order('id',{ascending:false}).range(offset,offset+limit-1);
    if(error) throw error;
    res.json({code:200,data:{list:data,total:count,page,limit}});
  }catch(error){return fail(res,error);}
});
router.get('/:id',async(req,res)=>{
  try {if(!UUID.test(req.params.id)) badRequest('记录标识无效');const {data,error}=await serverClient(req).from('case_timeline').select(columns).eq('user_id',req.user.userId).eq('id',req.params.id).maybeSingle();if(error)throw error;if(!data)notFound();res.json({code:200,data});}catch(error){return fail(res,error);}
});
router.post('/',async(req,res)=>{
  try {
    const row=parseRecord(req.body),client=serverClient(req);
    const {data,error}=await client.from('case_timeline').insert({...row,user_id:req.user.userId}).select(columns).single();
    if(error?.code==='23505') {
      const existing=await client.from('case_timeline').select(columns).eq('user_id',req.user.userId).eq('id',row.id).maybeSingle();
      if(existing.error)throw existing.error;
      if(existing.data && sameRecord(existing.data,row))return res.json({code:200,data:existing.data});
      return res.status(409).json({code:409,message:'提交标识已被使用，请刷新后重新追加'});
    }
    if(error)throw error;
    res.status(201).json({code:201,data});
  }catch(error){return fail(res,error);}
});
router.all(['/', '/:id'],(req,res)=>res.status(405).set('Allow','GET, POST').json({code:405,message:'历史记录只可查看，不允许修改或删除'}));
module.exports=router;
