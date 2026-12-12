-- =============================================================================
-- SECURITY FIX + "ADD TEACHER" FIX
-- Run the whole file once in the Supabase SQL Editor of EACH year (2nd, 3rd, 4th).
-- Safe to re-run. Does not delete any student, attendance or marks data.
-- Run security_check.sql first and remove any admin you do not recognise.
-- =============================================================================
BEGIN;

-- -----------------------------------------------------------------------------
-- 1. Make sure the real admins have an admin profile (is_admin() relies on it).
-- -----------------------------------------------------------------------------
INSERT INTO public.profiles (id, email, display_name, role)
SELECT u.id, u.email, split_part(u.email, '@', 1), upper(w.role)
FROM auth.users u JOIN public.whitelist w ON lower(u.email) = lower(w.email)
WHERE upper(w.role) IN ('ADMIN', 'DEVELOPER')
ON CONFLICT (id) DO UPDATE SET role = EXCLUDED.role
WHERE public.profiles.role IS DISTINCT FROM EXCLUDED.role;

-- -----------------------------------------------------------------------------
-- 2. Who is admin / staff. Decided by account id, never by email: a login email
--    can be changed by its owner, the profile role cannot (see step 3).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_admin() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.profiles
                 WHERE id = auth.uid() AND upper(role) IN ('ADMIN', 'DEVELOPER'));
$$;

CREATE OR REPLACE FUNCTION public.is_staff() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.profiles
                 WHERE id = auth.uid()
                   AND upper(role) IN ('FACULTY', 'COORDINATOR', 'ADMIN', 'DEVELOPER'));
$$;

-- -----------------------------------------------------------------------------
-- 3. Users may update their own profile row (last_login), but nothing else in it.
--    Before this, any student could set their own role to ADMIN.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.protect_profile_fields() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_admin()
     AND (to_jsonb(NEW) - 'last_login') IS DISTINCT FROM (to_jsonb(OLD) - 'last_login') THEN
    RAISE EXCEPTION 'Only an administrator can change profile details.' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS protect_profile_fields ON public.profiles;
CREATE TRIGGER protect_profile_fields BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.protect_profile_fields();

-- -----------------------------------------------------------------------------
-- 4. Remove EVERY old rule on the app's tables, whatever it was called, and
--    recreate one strict set. An old permissive rule left behind wins over a
--    strict one, which is how profiles stayed readable without login.
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  t text;
  r record;
BEGIN
  FOREACH t IN ARRAY ARRAY['whitelist','branches','batches','subjects','profiles','assignments',
    'coordinators','attendance','marks','notifications','system_settings','deleted_attendance','audit_logs']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    FOR r IN SELECT policyname FROM pg_policies WHERE schemaname = 'public' AND tablename = t LOOP
      EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, t);
    END LOOP;
  END LOOP;

  -- Class structure: anyone logged in reads, only admins change.
  FOREACH t IN ARRAY ARRAY['branches','batches','subjects','assignments'] LOOP
    EXECUTE format('CREATE POLICY "Logged-in users read" ON public.%I FOR SELECT TO authenticated USING (true)', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['branches','batches','subjects','assignments','coordinators','whitelist','system_settings'] LOOP
    EXECUTE format('CREATE POLICY "Admins manage" ON public.%I FOR ALL TO authenticated
      USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()))', t);
  END LOOP;

  -- Attendance and marks: staff work with them, students read only their own.
  FOREACH t IN ARRAY ARRAY['attendance','marks','deleted_attendance'] LOOP
    EXECUTE format('CREATE POLICY "Staff manage" ON public.%I FOR ALL TO authenticated
      USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()))', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['attendance','marks'] LOOP
    EXECUTE format('CREATE POLICY "Students read own" ON public.%I FOR SELECT TO authenticated
      USING (student_id = (SELECT auth.uid()))', t);
  END LOOP;
END $$;

CREATE POLICY "Staff read" ON public.coordinators FOR SELECT TO authenticated
  USING ((SELECT public.is_staff()));

-- Profiles: staff see everyone; students see themselves and teachers (for names).
CREATE POLICY "Read own, teachers, or all if staff" ON public.profiles FOR SELECT TO authenticated
  USING (id = (SELECT auth.uid()) OR role = 'FACULTY' OR (SELECT public.is_staff()));
CREATE POLICY "Update own last_login, admins update all" ON public.profiles FOR UPDATE TO authenticated
  USING (id = (SELECT auth.uid()) OR (SELECT public.is_admin()))
  WITH CHECK (id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Admins insert" ON public.profiles FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY "Admins delete" ON public.profiles FOR DELETE TO authenticated
  USING ((SELECT public.is_admin()));

CREATE POLICY "Own notifications, staff all" ON public.notifications FOR ALL TO authenticated
  USING (to_user_id = (SELECT auth.uid()) OR from_user_id = (SELECT auth.uid()) OR (SELECT public.is_staff()))
  WITH CHECK (from_user_id = (SELECT auth.uid()) OR to_user_id = (SELECT auth.uid()) OR (SELECT public.is_staff()));

-- The login page reads this before anyone is logged in.
CREATE POLICY "Everyone reads settings" ON public.system_settings FOR SELECT TO anon, authenticated USING (true);

CREATE POLICY "Staff write audit log" ON public.audit_logs FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY "Admins read audit log" ON public.audit_logs FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));
CREATE POLICY "Admins delete audit log" ON public.audit_logs FOR DELETE TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 5. Creating accounts. One internal function used by single add and CSV import.
--    Works for a new person and for a half-created one (login exists, no profile),
--    which used to fail with "User already registered".
--    Never changes the password of someone who already has a working account.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ams_create_account(
  p_email text, p_password text, p_display_name text, p_role text,
  p_profile jsonb, p_must_be_new boolean
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions, pg_temp AS $$
DECLARE
  v_email  text := lower(trim(coalesce(p_email, '')));
  v_id     uuid;
  v_role   text;
  v_status text;
BEGIN
  IF p_role NOT IN ('FACULTY', 'STUDENT') THEN RAISE EXCEPTION 'Invalid role.'; END IF;
  IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN RAISE EXCEPTION 'Invalid email: %', v_email; END IF;
  IF EXISTS (SELECT 1 FROM public.whitelist
             WHERE lower(email) = v_email AND upper(role) IN ('ADMIN', 'DEVELOPER')) THEN
    RAISE EXCEPTION '% is an administrator account.', v_email;
  END IF;

  SELECT u.id, upper(p.role) INTO v_id, v_role
  FROM auth.users u LEFT JOIN public.profiles p ON p.id = u.id
  WHERE lower(u.email) = v_email LIMIT 1;

  IF v_role IS NOT NULL THEN
    IF v_role <> p_role THEN
      RAISE EXCEPTION '% already has a % account.', v_email, v_role;
    ELSIF p_must_be_new THEN
      RAISE EXCEPTION '% already has an account.', v_email;
    END IF;
    v_status := 'existing';
  ELSE
    IF length(coalesce(p_password, '')) < (CASE WHEN p_role = 'FACULTY' THEN 8 ELSE 6 END) THEN
      RAISE EXCEPTION 'Password is too short (minimum % characters).',
        CASE WHEN p_role = 'FACULTY' THEN 8 ELSE 6 END;
    END IF;
    IF p_role = 'FACULTY' AND lower(p_password) IN ('password', 'password123', '12345678', '123456789') THEN
      RAISE EXCEPTION 'This password is too easy to guess. Choose another one.';
    END IF;

    IF v_id IS NULL THEN
      v_status := 'created';
      v_id := gen_random_uuid();
      -- The four token columns must be '' and not NULL, or Supabase login fails.
      INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
        confirmation_token, recovery_token, email_change_token_new, email_change,
        raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
      VALUES (v_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', v_email,
        crypt(p_password, gen_salt('bf', 10)), now(), '', '', '', '',
        '{"provider":"email","providers":["email"]}'::jsonb,
        jsonb_build_object('display_name', p_display_name), now(), now());
    ELSE
      v_status := 'repaired';
      UPDATE auth.users
      SET encrypted_password = crypt(p_password, gen_salt('bf', 10)),
          email_confirmed_at = coalesce(email_confirmed_at, now()), updated_at = now()
      WHERE id = v_id;
      DELETE FROM auth.sessions WHERE user_id = v_id;
    END IF;

    INSERT INTO auth.identities (user_id, provider_id, provider, identity_data, created_at, updated_at)
    SELECT v_id, v_id::text, 'email',
      jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true, 'phone_verified', false),
      now(), now()
    WHERE NOT EXISTS (SELECT 1 FROM auth.identities WHERE user_id = v_id AND provider = 'email');
  END IF;

  INSERT INTO public.whitelist (email, role) VALUES (v_email, p_role)
  ON CONFLICT (email) DO UPDATE SET role = EXCLUDED.role;

  INSERT INTO public.profiles AS p
    (id, email, display_name, role, branch_id, batch_id, enrollment_id, roll_no, mobile_no)
  VALUES (v_id, v_email, p_display_name, p_role,
    nullif(p_profile->>'branch_id', ''), nullif(p_profile->>'batch_id', ''),
    nullif(p_profile->>'enrollment_id', ''), nullif(p_profile->>'roll_no', ''), nullif(p_profile->>'mobile_no', ''))
  ON CONFLICT (id) DO UPDATE SET
    display_name  = coalesce(nullif(EXCLUDED.display_name, ''), p.display_name),
    branch_id     = coalesce(EXCLUDED.branch_id, p.branch_id),
    batch_id      = coalesce(EXCLUDED.batch_id, p.batch_id),
    enrollment_id = coalesce(EXCLUDED.enrollment_id, p.enrollment_id),
    roll_no       = coalesce(EXCLUDED.roll_no, p.roll_no),
    mobile_no     = coalesce(EXCLUDED.mobile_no, p.mobile_no);

  RETURN jsonb_build_object('id', v_id, 'status', v_status);
END;
$$;

-- Single add (teacher or student), called by the Admin screen.
CREATE OR REPLACE FUNCTION public.admin_create_user(
  p_email text, p_password text, p_display_name text, p_role text,
  p_profile jsonb DEFAULT '{}'::jsonb, p_must_be_new boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Only administrators can add users.' USING ERRCODE = '42501';
  END IF;
  RETURN public.ams_create_account(p_email, p_password, p_display_name, p_role, p_profile, p_must_be_new);
END;
$$;

DROP FUNCTION IF EXISTS public.admin_bulk_import_faculty(jsonb);
CREATE FUNCTION public.admin_bulk_import_faculty(faculty_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  f jsonb; res jsonb;
  ok int := 0; bad int := 0;
  errs text[] := '{}'; created text[] := '{}';
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Only administrators can import faculty.' USING ERRCODE = '42501';
  END IF;
  FOR f IN SELECT * FROM jsonb_array_elements(faculty_data) LOOP
    BEGIN
      res := public.ams_create_account(f->>'email', f->>'password', f->>'displayName', 'FACULTY',
               jsonb_build_object('roll_no', f->>'serialNo'), false);
      ok := ok + 1;
      IF res->>'status' <> 'existing' THEN created := array_append(created, lower(trim(f->>'email'))); END IF;
    EXCEPTION WHEN OTHERS THEN
      bad := bad + 1;
      errs := array_append(errs, coalesce(f->>'displayName', f->>'email', 'Unknown') || ': ' || SQLERRM);
    END;
  END LOOP;
  RETURN jsonb_build_object('success', ok, 'failed', bad, 'errors', errs, 'created', created);
END;
$$;

DROP FUNCTION IF EXISTS public.admin_bulk_import_students(jsonb);
CREATE FUNCTION public.admin_bulk_import_students(students_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  s jsonb;
  ok int := 0; bad int := 0;
  errs text[] := '{}';
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Only administrators can import students.' USING ERRCODE = '42501';
  END IF;
  FOR s IN SELECT * FROM jsonb_array_elements(students_data) LOOP
    BEGIN
      PERFORM public.ams_create_account(s->>'email', s->>'password', s->>'displayName', 'STUDENT',
        jsonb_build_object('branch_id', s->>'branchId', 'batch_id', s->>'batchId',
          'enrollment_id', upper(s->>'enrollmentId'), 'roll_no', s->>'rollNo', 'mobile_no', s->>'mobileNo'), false);
      ok := ok + 1;
    EXCEPTION WHEN OTHERS THEN
      bad := bad + 1;
      errs := array_append(errs, coalesce(s->>'displayName', s->>'email', 'Unknown') || ': ' || SQLERRM);
    END;
  END LOOP;
  RETURN jsonb_build_object('success', ok, 'failed', bad, 'errors', errs);
END;
$$;

-- -----------------------------------------------------------------------------
-- 6. Password reset now also logs the account out everywhere, so an intruder
--    who is already inside is thrown out.
-- -----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.admin_reset_password(uuid, text);
CREATE FUNCTION public.admin_reset_password(target_user_id uuid, new_password text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions, pg_temp AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Only administrators can reset passwords.' USING ERRCODE = '42501';
  END IF;
  IF length(coalesce(new_password, '')) < 8 OR lower(new_password) IN ('password', 'password123', '12345678', '123456789') THEN
    RAISE EXCEPTION 'Password must be at least 8 characters and not a common one.';
  END IF;
  UPDATE auth.users SET encrypted_password = crypt(new_password, gen_salt('bf', 10)), updated_at = now()
  WHERE id = target_user_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'User not found.'; END IF;
  DELETE FROM auth.sessions WHERE user_id = target_user_id;
END;
$$;

DROP FUNCTION IF EXISTS public.admin_delete_user(uuid);
CREATE FUNCTION public.admin_delete_user(target_user_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Only administrators can delete users.' USING ERRCODE = '42501';
  END IF;
  DELETE FROM auth.users WHERE id = target_user_id;
END;
$$;

-- -----------------------------------------------------------------------------
-- 7. Nobody can call these without logging in; the internal one, nobody at all.
-- -----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.ams_create_account(text, text, text, text, jsonb, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_create_user(text, text, text, text, jsonb, boolean),
  public.admin_bulk_import_faculty(jsonb), public.admin_bulk_import_students(jsonb),
  public.admin_reset_password(uuid, text), public.admin_delete_user(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_create_user(text, text, text, text, jsonb, boolean),
  public.admin_bulk_import_faculty(jsonb), public.admin_bulk_import_students(jsonb),
  public.admin_reset_password(uuid, text), public.admin_delete_user(uuid),
  public.is_admin(), public.is_staff() TO authenticated;

-- -----------------------------------------------------------------------------
-- 8. Repair accounts made by the old CSV import, which could not log in.
-- -----------------------------------------------------------------------------
UPDATE auth.users SET
  confirmation_token     = coalesce(confirmation_token, ''),
  recovery_token         = coalesce(recovery_token, ''),
  email_change_token_new = coalesce(email_change_token_new, ''),
  email_change           = coalesce(email_change, '')
WHERE confirmation_token IS NULL OR recovery_token IS NULL
   OR email_change_token_new IS NULL OR email_change IS NULL;

INSERT INTO auth.identities (user_id, provider_id, provider, identity_data, created_at, updated_at)
SELECT u.id, u.id::text, 'email',
  jsonb_build_object('sub', u.id::text, 'email', u.email, 'email_verified', true, 'phone_verified', false),
  now(), now()
FROM auth.users u
WHERE u.email IS NOT NULL
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = u.id)
  AND NOT EXISTS (SELECT 1 FROM auth.identities i WHERE i.user_id = u.id AND i.provider = 'email');

COMMIT;

NOTIFY pgrst, 'reload schema';
