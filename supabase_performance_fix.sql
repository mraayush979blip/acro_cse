-- =============================================================================
-- PERFORMANCE FIX: attendance / marks reads got slow as data grew (2+ semesters)
-- Run once in the Supabase SQL editor for EACH year project (2nd, 3rd, 4th).
-- Safe to re-run.
-- =============================================================================

-- 1. RLS: wrap helper calls in (SELECT ...) so Postgres evaluates them ONCE per
--    query (an "initPlan") instead of ONCE PER ROW. With ~100k attendance rows the
--    old policy ran is_staff() -> profiles + whitelist lookups 100k times.
DROP POLICY IF EXISTS "Students read own attendance, others read all" ON public.attendance;
CREATE POLICY "Students read own attendance, others read all"
ON public.attendance FOR SELECT TO authenticated
USING (student_id = (SELECT auth.uid()) OR (SELECT public.is_staff()));

DROP POLICY IF EXISTS "Only Staff can modify attendance" ON public.attendance;
CREATE POLICY "Only Staff can modify attendance"
ON public.attendance FOR ALL TO authenticated
USING ((SELECT public.is_staff()))
WITH CHECK ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "Students read own marks, others read all" ON public.marks;
CREATE POLICY "Students read own marks, others read all"
ON public.marks FOR SELECT TO authenticated
USING (student_id = (SELECT auth.uid()) OR (SELECT public.is_staff()));

DROP POLICY IF EXISTS "Only Staff can modify marks" ON public.marks;
CREATE POLICY "Only Staff can modify marks"
ON public.marks FOR ALL TO authenticated
USING ((SELECT public.is_staff()))
WITH CHECK ((SELECT public.is_staff()));

-- 2. Composite indexes matching the app's actual query shapes
--    (single-column indexes force Postgres to combine/scan large ranges).
CREATE INDEX IF NOT EXISTS idx_attendance_branch_subject_id
  ON public.attendance (branch_id, subject_id, id);          -- teacher class view
CREATE INDEX IF NOT EXISTS idx_attendance_branch_id_id
  ON public.attendance (branch_id, id);                      -- coordinator branch view
CREATE INDEX IF NOT EXISTS idx_attendance_branch_date_slot
  ON public.attendance (branch_id, date, lecture_slot);      -- overwrite / shift / date checks
CREATE INDEX IF NOT EXISTS idx_attendance_student_id_id
  ON public.attendance (student_id, id);                     -- student timeline
CREATE INDEX IF NOT EXISTS idx_marks_subject_type_student
  ON public.marks (subject_id, mid_sem_type, student_id);

-- 3. is_admin() does lower(email) lookups on whitelist; index that expression.
CREATE INDEX IF NOT EXISTS idx_whitelist_lower_email
  ON public.whitelist (lower(email));

ANALYZE public.attendance;
ANALYZE public.marks;
ANALYZE public.whitelist;
