BEGIN;
CREATE TABLE public.case_timeline_versions (
 id uuid PRIMARY KEY,
 case_id uuid NOT NULL REFERENCES public.case_timeline(id),
 user_id uuid NOT NULL REFERENCES public.users(user_id),
 version integer NOT NULL CHECK(version>=2),
 expected_version integer NOT NULL CHECK(expected_version=version-1),
 payload jsonb NOT NULL CHECK(jsonb_typeof(payload)='object'),
 change_note text NOT NULL CHECK(length(btrim(change_note)) BETWEEN 1 AND 120),
 created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(case_id,version)
);
CREATE INDEX case_versions_owner ON public.case_timeline_versions(user_id,case_id,version DESC);
ALTER TABLE public.case_timeline_versions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.case_timeline_versions FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.case_timeline_versions TO service_role;
CREATE TRIGGER case_versions_immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON public.case_timeline_versions FOR EACH STATEMENT EXECUTE FUNCTION public.reject_case_timeline_mutation();
CREATE VIEW public.case_timeline_current WITH (security_invoker=true) AS
SELECT b.id,b.user_id,
 COALESCE((v.payload->>'event_at')::timestamptz,b.event_at) AS event_at,
 COALESCE(v.payload->>'title',b.title) AS title,
 COALESCE(v.payload->>'type',b.type) AS type,
 COALESCE(v.payload->>'background',b.background) AS background,
 COALESCE(v.payload->>'description',b.description) AS description,
 COALESCE(v.payload->>'process',b.process) AS process,
 COALESCE(v.payload->>'conclusion',b.conclusion) AS conclusion,
 COALESCE(v.payload->>'reflection',b.reflection) AS reflection,
 CASE WHEN v.id IS NULL THEN b.tags ELSE ARRAY(SELECT jsonb_array_elements_text(v.payload->'tags')) END AS tags,
 b.created_at,COALESCE(v.created_at,b.created_at) AS updated_at,
 COALESCE(v.version,1) AS version,COALESCE(v.change_note,'首次记录') AS change_note
FROM public.case_timeline b LEFT JOIN LATERAL (
 SELECT * FROM public.case_timeline_versions r WHERE r.case_id=b.id AND r.user_id=b.user_id ORDER BY r.version DESC LIMIT 1
) v ON true;
REVOKE ALL ON public.case_timeline_current FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.case_timeline_current TO service_role;
CREATE FUNCTION public.append_case_timeline_version(p_case_id uuid,p_user_id uuid,p_request_id uuid,p_expected_version integer,p_payload jsonb,p_change_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE original public.case_timeline%ROWTYPE; existing public.case_timeline_versions%ROWTYPE; added public.case_timeline_versions%ROWTYPE; current_version integer; field text; value text; event_time timestamptz;
BEGIN
 SELECT * INTO original FROM public.case_timeline WHERE id=p_case_id AND user_id=p_user_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Record not found' USING ERRCODE='P0002'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_case_id::text,0));
 IF p_expected_version IS NULL OR p_expected_version<1 OR p_request_id IS NULL OR p_payload IS NULL OR jsonb_typeof(p_payload)<>'object' OR p_change_note IS NULL OR length(btrim(p_change_note)) NOT BETWEEN 1 AND 120 THEN RAISE EXCEPTION 'Invalid version request' USING ERRCODE='22023'; END IF;
 FOREACH field IN ARRAY ARRAY['title','background','description','process','conclusion','reflection'] LOOP
  value:=p_payload->>field;
  IF jsonb_typeof(p_payload->field) IS DISTINCT FROM 'string' OR value IS NULL OR length(btrim(value)) NOT BETWEEN 1 AND (CASE WHEN field='title' THEN 120 ELSE 20000 END) THEN RAISE EXCEPTION 'Invalid snapshot field' USING ERRCODE='22023'; END IF;
 END LOOP;
 IF p_payload->>'type' IS NULL OR p_payload->>'type' NOT IN ('requirement','technical','learning') OR jsonb_typeof(p_payload->'tags') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid type or tags' USING ERRCODE='22023'; END IF;
 IF jsonb_array_length(p_payload->'tags')>12 OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'tags') tag WHERE jsonb_typeof(tag)<>'string' OR length(btrim(tag#>>'{}')) NOT BETWEEN 1 AND 40) THEN RAISE EXCEPTION 'Invalid tags' USING ERRCODE='22023'; END IF;
 IF jsonb_typeof(p_payload->'event_at') IS DISTINCT FROM 'string' THEN RAISE EXCEPTION 'Invalid event time' USING ERRCODE='22023'; END IF;
 event_time:=(p_payload->>'event_at')::timestamptz;
 IF event_time IS NULL OR event_time<'1900-01-01'::timestamptz OR event_time>='2101-01-01'::timestamptz THEN RAISE EXCEPTION 'Invalid event time' USING ERRCODE='22023'; END IF;
 SELECT * INTO existing FROM public.case_timeline_versions WHERE id=p_request_id;
 IF FOUND THEN
  IF existing.user_id=p_user_id AND existing.case_id=p_case_id AND existing.expected_version=p_expected_version AND existing.payload=p_payload AND existing.change_note=btrim(p_change_note) THEN RETURN jsonb_build_object('replayed',true,'version',existing.version); END IF;
  RAISE EXCEPTION 'Request already used' USING ERRCODE='23505';
 END IF;
 SELECT COALESCE(max(version),1) INTO current_version FROM public.case_timeline_versions WHERE case_id=p_case_id;
 IF current_version<>p_expected_version THEN RAISE EXCEPTION 'Version conflict' USING ERRCODE='40001'; END IF;
 INSERT INTO public.case_timeline_versions(id,case_id,user_id,version,expected_version,payload,change_note) VALUES(p_request_id,p_case_id,p_user_id,current_version+1,p_expected_version,p_payload,btrim(p_change_note)) RETURNING * INTO added;
 RETURN jsonb_build_object('replayed',false,'version',added.version);
END;
$$;
REVOKE ALL ON FUNCTION public.append_case_timeline_version(uuid,uuid,uuid,integer,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.append_case_timeline_version(uuid,uuid,uuid,integer,jsonb,text) TO service_role;
NOTIFY pgrst,'reload schema';
COMMIT;
