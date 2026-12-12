-- =============================================================================
-- SECURITY CHECK (read-only, changes nothing)
-- Run in the Supabase SQL Editor of EACH year, before and after security_fix.sql.
-- Every row is something to look at. Do not share the output publicly.
-- =============================================================================
SELECT '1. Has admin power - do you recognise every one?' AS finding,
       p.email || '  (' || p.role || ')' AS detail
FROM public.profiles p WHERE upper(p.role) IN ('ADMIN', 'DEVELOPER')

UNION ALL
SELECT '2. Whitelisted as admin - do you recognise every one?', w.email || '  (' || w.role || ')'
FROM public.whitelist w WHERE upper(w.role) IN ('ADMIN', 'DEVELOPER')

UNION ALL
SELECT '3. Admin email with NO account - a stranger could register it', w.email
FROM public.whitelist w
WHERE upper(w.role) IN ('ADMIN', 'DEVELOPER')
  AND NOT EXISTS (SELECT 1 FROM auth.users u WHERE lower(u.email) = lower(w.email))

UNION ALL
SELECT '4. Staff still using a default password - reset it', p.email
FROM public.profiles p JOIN auth.users u ON u.id = p.id
WHERE upper(p.role) <> 'STUDENT'
  AND u.encrypted_password LIKE '$2%'
  AND (u.encrypted_password = extensions.crypt('password123', u.encrypted_password)
    OR u.encrypted_password = extensions.crypt('123456', u.encrypted_password))

UNION ALL
SELECT '5. Login exists but no profile - failed add, or a self-registered stranger', u.email::text
FROM auth.users u
WHERE NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = u.id)

UNION ALL
SELECT '6. Broken account - cannot log in (security_fix.sql repairs it)', u.email::text
FROM auth.users u
WHERE u.confirmation_token IS NULL OR u.recovery_token IS NULL
   OR u.email_change_token_new IS NULL OR u.email_change IS NULL

UNION ALL
SELECT '7. Login email differs from profile email', u.email || ' / ' || p.email
FROM public.profiles p JOIN auth.users u ON u.id = p.id
WHERE lower(u.email) IS DISTINCT FROM lower(p.email)

UNION ALL
SELECT '8. Table readable or writable WITHOUT login', tablename || ': ' || policyname || ' (' || cmd || ')'
FROM pg_policies
WHERE schemaname = 'public' AND roles && ARRAY['public', 'anon']::name[]
  AND NOT (tablename = 'system_settings' AND cmd = 'SELECT')

UNION ALL
SELECT '9. Table with security rules switched OFF', c.relname::text
FROM pg_class c
WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND NOT c.relrowsecurity
ORDER BY 1, 2;
