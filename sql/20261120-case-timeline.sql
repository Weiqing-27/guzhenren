BEGIN;
CREATE TABLE public.case_timeline (
 id uuid PRIMARY KEY,
 user_id uuid NOT NULL REFERENCES public.users(user_id),
 event_at timestamptz NOT NULL CHECK(event_at >= '1900-01-01' AND event_at < '2101-01-01'),
 title text NOT NULL CHECK(length(btrim(title)) BETWEEN 1 AND 120),
 type text NOT NULL CHECK(type IN ('requirement','technical','learning')),
 background text NOT NULL CHECK(length(btrim(background)) BETWEEN 1 AND 20000),
 description text NOT NULL CHECK(length(btrim(description)) BETWEEN 1 AND 20000),
 process text NOT NULL CHECK(length(btrim(process)) BETWEEN 1 AND 20000),
 conclusion text NOT NULL CHECK(length(btrim(conclusion)) BETWEEN 1 AND 20000),
 reflection text NOT NULL CHECK(length(btrim(reflection)) BETWEEN 1 AND 20000),
 tags text[] NOT NULL DEFAULT '{}' CHECK(cardinality(tags)<=12 AND array_position(tags,NULL) IS NULL),
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX case_timeline_owner_time ON public.case_timeline(user_id,event_at DESC,created_at DESC,id DESC);
CREATE INDEX case_timeline_tags ON public.case_timeline USING gin(tags);
ALTER TABLE public.case_timeline ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.case_timeline FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,INSERT ON public.case_timeline TO service_role;
CREATE FUNCTION public.reject_case_timeline_mutation() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'Case timeline is append-only' USING ERRCODE='42501'; END;
$$;
REVOKE ALL ON FUNCTION public.reject_case_timeline_mutation() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER case_timeline_immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON public.case_timeline FOR EACH STATEMENT EXECUTE FUNCTION public.reject_case_timeline_mutation();
NOTIFY pgrst,'reload schema';
COMMIT;
