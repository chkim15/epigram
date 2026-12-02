-- Let the database editor save with a team passphrase instead of the service-role key.
-- The editor sends the passphrase in an `x-editor-passphrase` header with the anon key;
-- these policies allow content writes only when its SHA-256 matches the stored hash.
--
-- Set or change the passphrase (Supabase SQL editor, never in a committed file):
--   select private.set_editor_passphrase('at least 12 random characters');

-- 1. Private storage for the passphrase hash (not exposed through the API)
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS private.editor_passphrase (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  hash text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION private.set_editor_passphrase(passphrase text)
RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF length(coalesce(passphrase, '')) < 12 THEN
    RAISE EXCEPTION 'Passphrase must be at least 12 characters';
  END IF;
  INSERT INTO private.editor_passphrase (id, hash, updated_at)
  VALUES (true, encode(sha256(convert_to(passphrase, 'UTF8')), 'hex'), now())
  ON CONFLICT (id) DO UPDATE SET hash = EXCLUDED.hash, updated_at = EXCLUDED.updated_at;
END;
$$;
REVOKE ALL ON FUNCTION private.set_editor_passphrase(text) FROM PUBLIC, anon, authenticated;

-- 2. True when the request carries the current passphrase
CREATE OR REPLACE FUNCTION public.is_editor()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM private.editor_passphrase p
    WHERE p.hash = encode(sha256(convert_to(
      coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'x-editor-passphrase', ''),
      'UTF8')), 'hex')
  );
$$;
REVOKE ALL ON FUNCTION public.is_editor() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_editor() TO anon, authenticated;

-- 3. Content tables the editor writes to
GRANT INSERT, UPDATE, DELETE ON
  public.problems, public.solutions, public.hints, public.subproblems, public.documents,
  public.problem_topics, public.problem_quant_topics, public.problem_four_week_topics
TO anon;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['problems', 'solutions', 'hints', 'subproblems', 'documents',
                           'problem_topics', 'problem_quant_topics', 'problem_four_week_topics']
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Editors can write" ON public.%I', t);
    EXECUTE format(
      'CREATE POLICY "Editors can write" ON public.%I FOR ALL TO anon, authenticated '
      'USING ((SELECT public.is_editor())) WITH CHECK ((SELECT public.is_editor()))', t);
  END LOOP;
END $$;

-- 4. Problem images bucket
DROP POLICY IF EXISTS "Editors can upload problem images" ON storage.objects;
DROP POLICY IF EXISTS "Editors can update problem images" ON storage.objects;
DROP POLICY IF EXISTS "Editors can delete problem images" ON storage.objects;

CREATE POLICY "Editors can upload problem images" ON storage.objects FOR INSERT TO anon, authenticated
  WITH CHECK (bucket_id = 'math-problems' AND (SELECT public.is_editor()));
CREATE POLICY "Editors can update problem images" ON storage.objects FOR UPDATE TO anon, authenticated
  USING (bucket_id = 'math-problems' AND (SELECT public.is_editor()))
  WITH CHECK (bucket_id = 'math-problems' AND (SELECT public.is_editor()));
CREATE POLICY "Editors can delete problem images" ON storage.objects FOR DELETE TO anon, authenticated
  USING (bucket_id = 'math-problems' AND (SELECT public.is_editor()));
