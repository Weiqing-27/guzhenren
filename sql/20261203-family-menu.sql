BEGIN;
CREATE TABLE public.family_menu_homes (
  id text PRIMARY KEY,
  app_id text NOT NULL,
  owner_id text NOT NULL,
  name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 18),
  invite text NOT NULL
);
CREATE TABLE public.family_menu_members (
  home_id text REFERENCES public.family_menu_homes(id),
  user_id text,
  subscription text,
  PRIMARY KEY (home_id, user_id)
);
CREATE TABLE public.family_menu_active (
  user_id text PRIMARY KEY,
  home_id text NOT NULL,
  FOREIGN KEY (home_id, user_id) REFERENCES public.family_menu_members(home_id, user_id)
);
CREATE TABLE public.family_menu_dishes (
  home_id text REFERENCES public.family_menu_homes(id),
  id text,
  name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 20),
  category text NOT NULL CHECK (category IN ('荤菜', '家常', '素菜', '主食', '汤羹', '其他')),
  description text NOT NULL DEFAULT '' CHECK (char_length(description) <= 60),
  photo text,
  art text,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (home_id, id)
);
CREATE TABLE public.family_menu_days (
  home_id text REFERENCES public.family_menu_homes(id),
  meal_date date,
  dishes text[] NOT NULL CHECK (cardinality(dishes) BETWEEN 1 AND 20),
  note text NOT NULL CHECK (char_length(note) <= 60),
  meal_time time NOT NULL,
  PRIMARY KEY (home_id, meal_date)
);
CREATE TABLE public.family_menu_orders (
  home_id text,
  meal_date date,
  id text,
  user_id text NOT NULL,
  name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 12),
  note text NOT NULL CHECK (char_length(note) <= 80),
  items jsonb NOT NULL CHECK (jsonb_typeof(items) = 'array' AND jsonb_array_length(items) BETWEEN 1 AND 20),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'done', 'cancelled')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (home_id, meal_date, id),
  FOREIGN KEY (home_id, meal_date) REFERENCES public.family_menu_days(home_id, meal_date),
  FOREIGN KEY (home_id, user_id) REFERENCES public.family_menu_members(home_id, user_id)
);
ALTER TABLE public.family_menu_homes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.family_menu_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.family_menu_active ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.family_menu_dishes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.family_menu_days ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.family_menu_orders ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.family_menu_homes, public.family_menu_members, public.family_menu_active,
  public.family_menu_dishes, public.family_menu_days, public.family_menu_orders FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.family_menu_homes, public.family_menu_members, public.family_menu_active,
  public.family_menu_dishes, public.family_menu_days, public.family_menu_orders TO service_role;
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('family-menu-photos', 'family-menu-photos', false, 524288, ARRAY['image/jpeg', 'image/png']);
CREATE FUNCTION public.family_menu_action(actor text, verb text, payload jsonb,
  template_id text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  home public.family_menu_homes%ROWTYPE;
  day public.family_menu_days%ROWTYPE;
  dish public.family_menu_dishes%ROWTYPE;
  current_order public.family_menu_orders%ROWTYPE;
  today date := (now() AT TIME ZONE 'Asia/Shanghai')::date;
  selected_date date;
  owner boolean;
  target_id text;
  selected_ids text[];
  snapshot jsonb;
  recipients jsonb := '[]';
  next_status text;
BEGIN
  IF verb <> 'get' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('family-menu:' || actor, 0));
  END IF;
  IF verb = 'join' THEN
    SELECT * INTO home FROM public.family_menu_homes
      WHERE id = payload->>'target' AND app_id = split_part(actor, ':', 1) FOR UPDATE;
    IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE = '家庭不存在'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.family_menu_members WHERE home_id = home.id AND user_id = actor) THEN
      IF home.invite IS DISTINCT FROM payload->>'invite' THEN
        RAISE SQLSTATE 'PT403' USING MESSAGE = '邀请已失效，请向家长索要新邀请';
      END IF;
      IF (SELECT count(*) FROM public.family_menu_members WHERE home_id = home.id) >= 20 THEN
        RAISE SQLSTATE 'PT409' USING MESSAGE = '家庭成员已满';
      END IF;
      INSERT INTO public.family_menu_members (home_id, user_id) VALUES (home.id, actor);
    END IF;
    INSERT INTO public.family_menu_active AS a (user_id, home_id) VALUES (actor, home.id)
      ON CONFLICT (user_id) DO UPDATE SET home_id = excluded.home_id;
    RETURN jsonb_build_object('familyId', home.id);
  END IF;
  SELECT home_id INTO target_id FROM public.family_menu_active WHERE user_id = actor;
  IF verb = 'get' THEN
    SELECT * INTO home FROM public.family_menu_homes WHERE id = target_id FOR SHARE;
  ELSE
    SELECT * INTO home FROM public.family_menu_homes WHERE id = target_id FOR UPDATE;
  END IF;
  IF verb = 'create' THEN
    IF home.id IS NOT NULL THEN RETURN jsonb_build_object('familyId', home.id); END IF;
    INSERT INTO public.family_menu_homes(id, app_id, owner_id, name, invite)
      VALUES (payload->>'newFamily', split_part(actor, ':', 1), actor, payload->>'name', payload->>'newInvite') RETURNING * INTO home;
    INSERT INTO public.family_menu_members (home_id, user_id) VALUES (home.id, actor);
    INSERT INTO public.family_menu_active (user_id, home_id) VALUES (actor, home.id);
    INSERT INTO public.family_menu_dishes (home_id, id, name, category, description, art) VALUES
      (home.id, 'pork', '红烧肉', '荤菜', '小火慢炖，软糯入味', 'pork'),
      (home.id, 'egg', '番茄炒蛋', '家常', '酸甜鲜软，拌饭正好', 'egg'),
      (home.id, 'greens', '蒜蓉青菜', '素菜', '蒜香脆嫩，清爽解腻', 'greens'),
      (home.id, 'rice', '白米饭', '主食', '现煮的米饭，松软粒粒香', 'rice');
    RETURN jsonb_build_object('familyId', home.id);
  END IF;
  selected_date := (payload->>'date')::date;
  IF verb = 'get' AND home.id IS NULL THEN
    RETURN jsonb_build_object('date', selected_date, 'today', today, 'family', null, 'day', null, 'orders', '[]'::jsonb, 'dishes', '[]'::jsonb);
  END IF;
  IF home.id IS NULL OR (verb <> 'get' AND home.id IS DISTINCT FROM payload->>'familyId') THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE = '当前家庭已变更，请刷新后再试';
  END IF;
  owner := home.owner_id = actor;
  IF verb IN ('saveDish', 'deleteDish', 'photoTarget', 'publish', 'rotate') AND NOT owner THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE = '只有家长可以管理家庭菜单';
  END IF;
  IF verb = 'rotate' THEN
    UPDATE public.family_menu_homes SET invite = payload->>'newInvite' WHERE id = home.id;
    RETURN '{}'::jsonb;
  ELSIF verb = 'subscribe' THEN
    IF template_id = '' OR payload->>'templateId' IS DISTINCT FROM template_id THEN
      RAISE SQLSTATE 'PT400' USING MESSAGE = '菜单提醒暂未开放';
    END IF;
    UPDATE public.family_menu_members SET subscription = template_id WHERE home_id = home.id AND user_id = actor;
    RETURN '{}'::jsonb;
  ELSIF verb = 'photoTarget' THEN
    RETURN jsonb_build_object('familyId', home.id);
  ELSIF verb IN ('saveDish', 'deleteDish') THEN
    target_id := coalesce(nullif(payload->>'id', ''), payload->>'newId');
    SELECT * INTO dish FROM public.family_menu_dishes WHERE home_id = home.id AND id = target_id;
    IF verb = 'deleteDish' THEN
      DELETE FROM public.family_menu_dishes WHERE home_id = home.id AND id = target_id;
      RETURN jsonb_build_object('orphan', dish.photo);
    END IF;
    IF dish.id IS NULL AND nullif(payload->>'id', '') IS NOT NULL THEN
      RAISE SQLSTATE 'PT404' USING MESSAGE = '菜品已删除';
    END IF;
    IF dish.id IS NULL AND (SELECT count(*) FROM public.family_menu_dishes WHERE home_id = home.id) >= 60 THEN
      RAISE SQLSTATE 'PT409' USING MESSAGE = '菜库最多保存 60 道菜';
    END IF;
    INSERT INTO public.family_menu_dishes AS d (home_id, id, name, category, description, photo, art)
      VALUES (home.id, target_id, payload->>'name', payload->>'category', payload->>'description',
        coalesce(payload->>'newPhoto', CASE WHEN NOT (payload->>'clearImage')::boolean THEN dish.photo END),
        CASE WHEN NOT (payload->>'clearImage')::boolean THEN dish.art END)
      ON CONFLICT (home_id, id) DO UPDATE SET name = excluded.name, category = excluded.category,
        description = excluded.description, photo = excluded.photo, art = excluded.art;
    RETURN jsonb_build_object('orphan', CASE WHEN payload ? 'newPhoto' OR (payload->>'clearImage')::boolean THEN dish.photo END);
  END IF;
  SELECT * INTO day FROM public.family_menu_days WHERE home_id = home.id AND meal_date = selected_date;
  IF verb = 'get' THEN
    RETURN jsonb_build_object('date', selected_date, 'today', today,
      'family', jsonb_build_object('id', home.id, 'name', home.name, 'owner', owner,
        'invite', CASE WHEN owner THEN home.invite ELSE '' END, 'templateId', template_id,
        'members', (SELECT count(*) FROM public.family_menu_members WHERE home_id = home.id),
        'subscribed', EXISTS (SELECT 1 FROM public.family_menu_members
          WHERE home_id = home.id AND user_id = actor AND subscription = template_id)),
      'day', CASE WHEN day.meal_date IS NOT NULL THEN jsonb_build_object('ids', day.dishes, 'note', day.note, 'time', to_char(day.meal_time, 'HH24:MI')) END,
      'dishes', coalesce((SELECT jsonb_agg(jsonb_build_object('id', id, 'name', name, 'category', category,
        'description', description, 'photo', photo, 'art', art) ORDER BY created_at, id)
        FROM public.family_menu_dishes WHERE home_id = home.id AND (owner OR id = ANY(day.dishes))), '[]'::jsonb),
      'orders', coalesce((SELECT jsonb_agg(jsonb_build_object('id', id, 'name', name, 'note', note,
        'items', items, 'status', status, 'mine', user_id = actor) ORDER BY created_at DESC, id)
        FROM public.family_menu_orders WHERE home_id = home.id AND meal_date = selected_date AND (owner OR user_id = actor)), '[]'::jsonb));
  ELSIF verb = 'publish' THEN
    IF selected_date < today THEN RAISE SQLSTATE 'PT400' USING MESSAGE = '请选择今天或之后的日期'; END IF;
    selected_ids := ARRAY(SELECT jsonb_array_elements_text(payload->'ids'));
    IF (SELECT count(*) FROM public.family_menu_dishes WHERE home_id = home.id AND id = ANY(selected_ids)) <> cardinality(selected_ids) THEN
      RAISE SQLSTATE 'PT409' USING MESSAGE = '部分菜品已删除，请刷新后再试';
    END IF;
    INSERT INTO public.family_menu_days (home_id, meal_date, dishes, note, meal_time)
      VALUES (home.id, selected_date, selected_ids, payload->>'note', (payload->>'time')::time)
      ON CONFLICT (home_id, meal_date) DO UPDATE SET dishes = excluded.dishes, note = excluded.note, meal_time = excluded.meal_time;
    IF day.meal_date IS NULL AND template_id <> '' THEN
      WITH claimed AS (
        UPDATE public.family_menu_members SET subscription = NULL
          WHERE home_id = home.id AND user_id <> actor AND subscription = template_id
          RETURNING split_part(user_id, ':', 2) AS openid
      )
      SELECT coalesce(jsonb_agg(openid), '[]') INTO recipients FROM claimed;
    END IF;
    RETURN jsonb_build_object('recipients', recipients, 'date', selected_date, 'time', payload->>'time',
      'summary', (SELECT string_agg(d.name, '、' ORDER BY array_position(selected_ids, d.id))
        FROM public.family_menu_dishes d WHERE d.home_id = home.id AND d.id = ANY(selected_ids)));
  END IF;
  IF day.meal_date IS NULL THEN RAISE SQLSTATE 'PT409' USING MESSAGE = '这天还没有发布菜单'; END IF;
  target_id := payload->>'id';
  SELECT * INTO current_order FROM public.family_menu_orders
    WHERE home_id = home.id AND meal_date = selected_date AND id = target_id;
  IF verb = 'order' THEN
    IF current_order.id IS NOT NULL THEN
      IF current_order.user_id = actor THEN RETURN '{}'::jsonb; END IF;
      RAISE SQLSTATE 'PT409' USING MESSAGE = '请重新打开点菜篮';
    END IF;
    IF selected_date < today THEN RAISE SQLSTATE 'PT400' USING MESSAGE = '该日期已结束'; END IF;
    IF (SELECT count(*) FROM public.family_menu_orders WHERE home_id = home.id AND meal_date = selected_date) >= 80 THEN
      RAISE SQLSTATE 'PT409' USING MESSAGE = '当天订单已满';
    END IF;
    SELECT jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'quantity', item->'quantity') ORDER BY position)
      INTO snapshot FROM jsonb_array_elements(payload->'items') WITH ORDINALITY AS picked(item, position)
      JOIN public.family_menu_dishes d ON d.home_id = home.id AND d.id = item->>'id' AND d.id = ANY(day.dishes);
    IF snapshot IS NULL OR jsonb_array_length(snapshot) <> jsonb_array_length(payload->'items') THEN
      RAISE SQLSTATE 'PT409' USING MESSAGE = '菜单有变动，请刷新后重新选择';
    END IF;
    INSERT INTO public.family_menu_orders (home_id, meal_date, id, user_id, name, note, items)
      VALUES (home.id, selected_date, target_id, actor, payload->>'name', payload->>'note', snapshot);
  ELSIF verb = 'status' THEN
    IF current_order.id IS NULL OR (NOT owner AND current_order.user_id <> actor) THEN
      RAISE SQLSTATE 'PT404' USING MESSAGE = '订单不存在或无权操作';
    END IF;
    next_status := payload->>'status';
    IF current_order.status = next_status THEN RETURN '{}'::jsonb; END IF;
    IF NOT ((current_order.status = 'pending' AND next_status = 'cancelled') OR
      (owner AND ((current_order.status = 'pending' AND next_status = 'accepted') OR
                  (current_order.status = 'accepted' AND next_status = 'done')))) THEN
      RAISE SQLSTATE 'PT409' USING MESSAGE = '订单状态已变化，请刷新后再试';
    END IF;
    UPDATE public.family_menu_orders SET status = next_status
      WHERE home_id = home.id AND meal_date = selected_date AND id = target_id;
  ELSE
    RAISE SQLSTATE 'PT400' USING MESSAGE = '操作无效';
  END IF;
  RETURN '{}'::jsonb;
END;
$$;
REVOKE ALL ON FUNCTION public.family_menu_action(text, text, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.family_menu_action(text, text, jsonb, text) TO service_role;
COMMIT;
