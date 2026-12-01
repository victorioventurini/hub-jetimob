-- =====================================================================
-- 1. Restrict internal-only SECURITY DEFINER helpers to service_role
-- =====================================================================
REVOKE ALL ON FUNCTION public._milestone_email_metadata(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._milestone_email_metadata(uuid) TO service_role;

REVOKE ALL ON FUNCTION public._project_email_metadata(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._project_email_metadata(uuid) TO service_role;

REVOKE ALL ON FUNCTION public._ticket_email_metadata(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._ticket_email_metadata(uuid) TO service_role;

REVOKE ALL ON FUNCTION public.count_bu_calls_today(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_bu_calls_today(uuid) TO service_role;

REVOKE ALL ON FUNCTION public.count_user_calls_today(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_user_calls_today(uuid, uuid) TO service_role;

-- =====================================================================
-- 2. Harden auto_transition_cycle_statuses, cleanup_old_logs, create_mention_notification
-- =====================================================================
CREATE OR REPLACE FUNCTION public.auto_transition_cycle_statuses()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_activated int := 0;
  v_closed int := 0;
  v_today date := current_date;
  rec record;
  v_closed_in_loop int;
BEGIN
  IF auth.role() <> 'service_role'
     AND current_user <> 'postgres'
     AND NOT public.is_platform_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Forbidden: only system or platform admins can transition cycle statuses';
  END IF;

  FOR rec IN
    SELECT c.id, c.type, c.bu_id
    FROM cycles c
    WHERE c.status = 'planning'
      AND c.start_date <= v_today
      AND c.bu_id IN (
        SELECT bmc.bu_id
        FROM bu_module_configs bmc
        JOIN modules m ON m.id = bmc.module_id
        WHERE m.slug = 'okrs'
          AND bmc.is_enabled = true
          AND (bmc.config->>'auto_cycle_transition')::boolean = true
      )
    ORDER BY c.start_date
  LOOP
    UPDATE cycles SET status = 'closed'
    WHERE bu_id = rec.bu_id
      AND type = rec.type
      AND status = 'active';
    GET DIAGNOSTICS v_closed_in_loop = ROW_COUNT;
    v_closed := v_closed + v_closed_in_loop;

    UPDATE cycles SET status = 'active' WHERE id = rec.id;
    v_activated := v_activated + 1;
  END LOOP;

  UPDATE cycles SET status = 'closed'
  WHERE status = 'active'
    AND end_date < v_today
    AND bu_id IN (
      SELECT bmc.bu_id
      FROM bu_module_configs bmc
      JOIN modules m ON m.id = bmc.module_id
      WHERE m.slug = 'okrs'
        AND bmc.is_enabled = true
        AND (bmc.config->>'auto_cycle_transition')::boolean = true
    );
  GET DIAGNOSTICS v_closed_in_loop = ROW_COUNT;
  v_closed := v_closed + v_closed_in_loop;

  RETURN jsonb_build_object('activated', v_activated, 'closed', v_closed);
END;
$function$;

REVOKE ALL ON FUNCTION public.auto_transition_cycle_statuses() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.auto_transition_cycle_statuses() TO service_role;

CREATE OR REPLACE FUNCTION public.cleanup_old_logs(
  p_agent_logs_days integer DEFAULT 60,
  p_perf_days integer DEFAULT 14,
  p_cron_days integer DEFAULT 14,
  p_wizard_days integer DEFAULT 30,
  p_audit_logs_days integer DEFAULT 180
)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Forbidden: only system maintenance can clean up logs';
  END IF;

  IF p_agent_logs_days < 1 OR p_perf_days < 1 OR p_cron_days < 1 OR p_wizard_days < 1 OR p_audit_logs_days < 1 THEN
    RAISE EXCEPTION 'Invalid retention period: must be at least 1 day';
  END IF;

  DELETE FROM public.ai_agent_logs
   WHERE created_at < now() - make_interval(days => p_agent_logs_days);
  DELETE FROM public.perf_metrics_snapshots
   WHERE collected_at < now() - make_interval(days => p_perf_days);
  DELETE FROM public.cron_execution_logs
   WHERE created_at < now() - make_interval(days => p_cron_days);
  DELETE FROM public.okr_wizard_sessions
   WHERE updated_at < now() - make_interval(days => p_wizard_days)
     AND status IN ('draft','abandoned');
  DELETE FROM public.audit_logs
   WHERE created_at < now() - make_interval(days => p_audit_logs_days);
END;
$function$;

REVOKE ALL ON FUNCTION public.cleanup_old_logs(integer, integer, integer, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_old_logs(integer, integer, integer, integer, integer) TO service_role;

CREATE OR REPLACE FUNCTION public.create_mention_notification(
  p_mentioned_user_id uuid,
  p_author_id uuid,
  p_bu_id uuid,
  p_context_type text,
  p_context_id uuid,
  p_parent_type text,
  p_parent_id uuid,
  p_context_url text,
  p_author_name text
)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_notification_id UUID;
  v_mention_id UUID;
  v_title TEXT;
  v_message TEXT;
BEGIN
  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    IF auth.uid() IS NULL
       OR p_author_id IS DISTINCT FROM public.my_profile_id()
       OR NOT public.user_has_bu_access(auth.uid(), p_bu_id) THEN
      RAISE EXCEPTION 'Forbidden: unauthorized mention notification';
    END IF;
  END IF;

  IF p_mentioned_user_id = p_author_id THEN
    RETURN NULL;
  END IF;

  v_title := p_author_name || ' mencionou você';
  v_message := CASE
    WHEN p_context_type = 'checkin' THEN 'em um check-in de KR'
    ELSE 'em um comentário'
  END;

  INSERT INTO public.notifications (
    user_id, bu_id, type, title, message,
    context_type, context_id, context_url, actor_id
  )
  VALUES (
    p_mentioned_user_id, p_bu_id, 'mention', v_title, v_message,
    p_parent_type, p_parent_id, p_context_url, p_author_id
  )
  RETURNING id INTO v_notification_id;

  INSERT INTO public.notification_deliveries (notification_id, channel, status, sent_at)
  VALUES (v_notification_id, 'internal', 'sent', now());

  INSERT INTO public.mentions (
    mentioned_user_id, author_id, bu_id,
    context_type, context_id, parent_type, parent_id, notification_id
  )
  VALUES (
    p_mentioned_user_id, p_author_id, p_bu_id,
    p_context_type, p_context_id, p_parent_type, p_parent_id, v_notification_id
  )
  RETURNING id INTO v_mention_id;

  RETURN v_notification_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_mention_notification(uuid, uuid, uuid, text, uuid, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_mention_notification(uuid, uuid, uuid, text, uuid, text, uuid, text, text) TO service_role;

-- =====================================================================
-- 3. Harden admin RPCs: health alerts & notification templates
-- =====================================================================
CREATE OR REPLACE FUNCTION public.acknowledge_health_alert(p_alert_id uuid, p_notes text DEFAULT NULL::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_profile_id uuid;
  v_bu_id uuid;
BEGIN
  SELECT bu_id INTO v_bu_id FROM public.notification_health_alerts WHERE id = p_alert_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Alert not found';
  END IF;

  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    IF auth.uid() IS NULL OR NOT (
      public.is_platform_admin(auth.uid())
      OR (v_bu_id IS NOT NULL AND public.is_bu_admin(auth.uid(), v_bu_id))
    ) THEN
      RAISE EXCEPTION 'Forbidden: admin access required';
    END IF;
  END IF;

  SELECT id INTO v_profile_id FROM public.profiles WHERE user_id = auth.uid();
  INSERT INTO public.notification_health_alert_actions (alert_id, action, actor_profile_id, notes)
  VALUES (p_alert_id, 'acknowledged', v_profile_id, p_notes);
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.acknowledge_health_alert(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.acknowledge_health_alert(uuid, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.resolve_health_alert(p_alert_id uuid, p_notes text DEFAULT NULL::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_profile_id uuid;
  v_bu_id uuid;
BEGIN
  SELECT bu_id INTO v_bu_id FROM public.notification_health_alerts WHERE id = p_alert_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Alert not found';
  END IF;

  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    IF auth.uid() IS NULL OR NOT (
      public.is_platform_admin(auth.uid())
      OR (v_bu_id IS NOT NULL AND public.is_bu_admin(auth.uid(), v_bu_id))
    ) THEN
      RAISE EXCEPTION 'Forbidden: admin access required';
    END IF;
  END IF;

  SELECT id INTO v_profile_id FROM public.profiles WHERE user_id = auth.uid();
  UPDATE public.notification_health_alerts
  SET resolved_at = now(), is_active = false, updated_at = now()
  WHERE id = p_alert_id;
  INSERT INTO public.notification_health_alert_actions (alert_id, action, actor_profile_id, notes)
  VALUES (p_alert_id, 'resolved', v_profile_id, p_notes);
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.resolve_health_alert(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_health_alert(uuid, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.create_template_version(
  p_template_id uuid,
  p_subject text,
  p_body text,
  p_reason text DEFAULT NULL::text
)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_version_id UUID;
  v_new_version INTEGER;
  v_event_slug TEXT;
  v_bu_id UUID;
  v_variables_used TEXT[];
  v_validation JSONB;
BEGIN
  SELECT event_slug, bu_id INTO v_event_slug, v_bu_id
  FROM public.notification_templates
  WHERE id = p_template_id;

  IF v_event_slug IS NULL THEN
    RAISE EXCEPTION 'Template não encontrado';
  END IF;

  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    IF auth.uid() IS NULL OR NOT (
      public.is_platform_admin(auth.uid())
      OR (v_bu_id IS NOT NULL AND public.is_bu_admin(auth.uid(), v_bu_id))
    ) THEN
      RAISE EXCEPTION 'Forbidden: admin access required';
    END IF;
  END IF;

  v_validation := validate_template_variables(v_event_slug, p_body, p_subject);

  IF (v_validation->>'valid')::boolean = false THEN
    RAISE EXCEPTION 'Variáveis inválidas: %', v_validation->>'invalid_variables';
  END IF;

  v_variables_used := ARRAY(
    SELECT DISTINCT m[1]
    FROM regexp_matches(COALESCE(p_body, '') || ' ' || COALESCE(p_subject, ''), '\{\{([a-z_]+)\}\}', 'g') AS m
  );

  SELECT COALESCE(MAX(version), 0) + 1 INTO v_new_version
  FROM public.notification_template_versions
  WHERE template_id = p_template_id;

  INSERT INTO public.notification_template_versions (
    template_id, version, subject, body, variables_used, created_by, is_approved
  )
  VALUES (
    p_template_id, v_new_version, p_subject, p_body, v_variables_used, auth.uid(), true
  )
  RETURNING id INTO v_version_id;

  UPDATE public.notification_templates
  SET
    current_version_id = v_version_id,
    subject_template = p_subject,
    body_template = p_body,
    version = v_new_version,
    updated_at = now()
  WHERE id = p_template_id;

  INSERT INTO public.notification_template_audit_log (
    template_id, version_id, action, actor_id, changes
  )
  VALUES (
    p_template_id,
    v_version_id,
    'create',
    auth.uid(),
    jsonb_build_object(
      'version', v_new_version,
      'reason', p_reason,
      'subject', p_subject,
      'body_preview', LEFT(p_body, 200)
    )
  );

  RETURN v_version_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_template_version(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_template_version(uuid, text, text, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.activate_template_version(
  p_template_id uuid,
  p_version_id uuid,
  p_reason text DEFAULT NULL::text
)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_version_record RECORD;
  v_old_version_id UUID;
  v_bu_id UUID;
  v_action TEXT;
BEGIN
  SELECT current_version_id, bu_id INTO v_old_version_id, v_bu_id
  FROM public.notification_templates
  WHERE id = p_template_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Template não encontrado';
  END IF;

  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    IF auth.uid() IS NULL OR NOT (
      public.is_platform_admin(auth.uid())
      OR (v_bu_id IS NOT NULL AND public.is_bu_admin(auth.uid(), v_bu_id))
    ) THEN
      RAISE EXCEPTION 'Forbidden: admin access required';
    END IF;
  END IF;

  SELECT id, version, subject, body INTO v_version_record
  FROM public.notification_template_versions
  WHERE id = p_version_id AND template_id = p_template_id;

  IF v_version_record.id IS NULL THEN
    RAISE EXCEPTION 'Versão não encontrada';
  END IF;

  IF v_old_version_id IS NOT NULL THEN
    SELECT
      CASE
        WHEN ntv.version > v_version_record.version THEN 'rollback'
        ELSE 'activate'
      END INTO v_action
    FROM public.notification_template_versions ntv
    WHERE ntv.id = v_old_version_id;
  ELSE
    v_action := 'activate';
  END IF;

  UPDATE public.notification_templates
  SET
    current_version_id = p_version_id,
    subject_template = v_version_record.subject,
    body_template = v_version_record.body,
    version = v_version_record.version,
    updated_at = now()
  WHERE id = p_template_id;

  INSERT INTO public.notification_template_audit_log (
    template_id, version_id, action, actor_id, changes
  )
  VALUES (
    p_template_id,
    p_version_id,
    v_action,
    auth.uid(),
    jsonb_build_object(
      'version', v_version_record.version,
      'reason', p_reason,
      'previous_version_id', v_old_version_id
    )
  );

  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.activate_template_version(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.activate_template_version(uuid, uuid, text) TO authenticated, service_role;

-- =====================================================================
-- 4. Harden can_manage_inventory, can_manage_gifts, calculate_objective_health
-- =====================================================================
CREATE OR REPLACE FUNCTION public.can_manage_inventory(p_user_id uuid, p_bu_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT CASE
    WHEN auth.role() = 'service_role'
      OR current_user = 'postgres'
      OR (
        auth.uid() IS NOT NULL AND (
          p_user_id = auth.uid()
          OR p_user_id = public.my_profile_id()
          OR public.is_platform_admin(auth.uid())
          OR public.is_bu_admin(auth.uid(), p_bu_id)
        )
      )
    THEN public.has_asset_permission(
      p_user_id,
      p_bu_id,
      ARRAY['assets_admin', 'inventory_admin', 'inventory_manager']::asset_permission_role[]
    )
    ELSE false
  END;
$function$;

REVOKE ALL ON FUNCTION public.can_manage_inventory(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_inventory(uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.can_manage_gifts(p_user_id uuid, p_bu_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT CASE
    WHEN auth.role() = 'service_role'
      OR current_user = 'postgres'
      OR (
        auth.uid() IS NOT NULL AND (
          p_user_id = auth.uid()
          OR p_user_id = public.my_profile_id()
          OR public.is_platform_admin(auth.uid())
          OR public.is_bu_admin(auth.uid(), p_bu_id)
        )
      )
    THEN public.has_asset_permission(
      p_user_id,
      p_bu_id,
      ARRAY['assets_admin', 'gifts_admin', 'gifts_manager']::asset_permission_role[]
    )
    ELSE false
  END;
$function$;

REVOKE ALL ON FUNCTION public.can_manage_gifts(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_gifts(uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.calculate_objective_health(
  p_bu_id uuid,
  p_objective_type text,
  p_objective_id uuid
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_kr_count INT := 0;
  v_active_kr_count INT := 0;
  v_kr_progress_avg NUMERIC := 0;
  v_confidence_score NUMERIC := 50;
  v_cadence_score NUMERIC := 50;
  v_kpi_trend_score NUMERIC := 50;
  v_initiatives_score NUMERIC := 0.5;
  v_stale_threshold INTERVAL := INTERVAL '14 days';
  v_final_score INT;
  v_health_status TEXT;
  v_kr RECORD;
  v_stale_count INT := 0;
  v_total_confidence NUMERIC := 0;
  v_checkin_count INT := 0;
  v_initiative_count INT := 0;
  v_completed_initiatives INT := 0;
  v_last_confidence TEXT;
  v_obj_exists BOOLEAN := false;
BEGIN
  IF auth.role() <> 'service_role' AND current_user <> 'postgres' THEN
    IF auth.uid() IS NULL OR NOT public.user_has_bu_access(auth.uid(), p_bu_id) THEN
      RAISE EXCEPTION 'Forbidden: no access to business unit';
    END IF;
  END IF;

  IF p_objective_type = 'org' THEN
    SELECT EXISTS(
      SELECT 1 FROM public.okr_org_objectives
      WHERE id = p_objective_id AND bu_id = p_bu_id AND deleted_at IS NULL
    ) INTO v_obj_exists;
  ELSE
    SELECT EXISTS(
      SELECT 1 FROM public.okr_team_objectives
      WHERE id = p_objective_id AND bu_id = p_bu_id AND deleted_at IS NULL
    ) INTO v_obj_exists;
  END IF;

  IF NOT v_obj_exists THEN
    RAISE EXCEPTION 'Objective not found in business unit';
  END IF;

  IF p_objective_type = 'org' THEN
    SELECT
      COUNT(*),
      COUNT(*) FILTER (WHERE cancelled_at IS NULL),
      AVG(
        CASE
          WHEN direction = 'up' THEN
            CASE
              WHEN target = baseline THEN CASE WHEN current_value >= target THEN 100 ELSE 0 END
              ELSE GREATEST(0, LEAST(100, ((current_value - baseline) / NULLIF(target - baseline, 0)) * 100))
            END
          ELSE
            CASE
              WHEN baseline = target THEN CASE WHEN current_value <= target THEN 100 ELSE 0 END
              ELSE GREATEST(0, LEAST(100, ((baseline - current_value) / NULLIF(baseline - target, 0)) * 100))
            END
        END
      ) FILTER (WHERE cancelled_at IS NULL)
    INTO v_kr_count, v_active_kr_count, v_kr_progress_avg
    FROM public.okr_org_key_results
    WHERE org_objective_id = p_objective_id AND bu_id = p_bu_id AND deleted_at IS NULL;
  ELSE
    SELECT
      COUNT(*),
      COUNT(*) FILTER (WHERE cancelled_at IS NULL),
      AVG(
        CASE
          WHEN direction = 'up' THEN
            CASE
              WHEN target = baseline THEN CASE WHEN current_value >= target THEN 100 ELSE 0 END
              ELSE GREATEST(0, LEAST(100, ((current_value - baseline) / NULLIF(target - baseline, 0)) * 100))
            END
          ELSE
            CASE
              WHEN baseline = target THEN CASE WHEN current_value <= target THEN 100 ELSE 0 END
              ELSE GREATEST(0, LEAST(100, ((baseline - current_value) / NULLIF(baseline - target, 0)) * 100))
            END
        END
      ) FILTER (WHERE cancelled_at IS NULL)
    INTO v_kr_count, v_active_kr_count, v_kr_progress_avg
    FROM public.okr_team_key_results
    WHERE team_objective_id = p_objective_id AND bu_id = p_bu_id AND deleted_at IS NULL;
  END IF;

  IF v_active_kr_count = 0 THEN
    RETURN jsonb_build_object(
      'score', 0,
      'status', 'risk',
      'components', jsonb_build_object(
        'progress', 0, 'confidence', 0, 'cadence', 0, 'kpi_trend', 0, 'initiatives_flow', 0
      ),
      'meta', jsonb_build_object(
        'computed_at', now(), 'kr_count', v_kr_count, 'active_kr_count', v_active_kr_count, 'no_krs', true
      )
    );
  END IF;

  IF p_objective_type = 'team' THEN
    FOR v_kr IN
      SELECT id, last_checkin_at
      FROM public.okr_team_key_results
      WHERE team_objective_id = p_objective_id AND bu_id = p_bu_id AND deleted_at IS NULL AND cancelled_at IS NULL
    LOOP
      IF v_kr.last_checkin_at IS NULL OR v_kr.last_checkin_at < (now() - v_stale_threshold) THEN
        v_stale_count := v_stale_count + 1;
      END IF;

      SELECT confidence INTO v_last_confidence
      FROM public.okr_checkins
      WHERE kr_id = v_kr.id
      ORDER BY date DESC
      LIMIT 1;

      IF v_last_confidence IS NOT NULL THEN
        v_checkin_count := v_checkin_count + 1;
        v_total_confidence := v_total_confidence +
          CASE v_last_confidence
            WHEN 'high' THEN 1.0
            WHEN 'medium' THEN 0.5
            ELSE 0.0
          END;
      END IF;
    END LOOP;

    IF v_checkin_count > 0 THEN
      v_confidence_score := (v_total_confidence / v_checkin_count) * 100;
    END IF;

    IF v_active_kr_count > 0 THEN
      v_cadence_score := ((v_active_kr_count - v_stale_count)::NUMERIC / v_active_kr_count) * 100;
    END IF;

    SELECT
      COUNT(*),
      COUNT(*) FILTER (WHERE status IN ('completed', 'in_progress'))
    INTO v_initiative_count, v_completed_initiatives
    FROM public.okr_initiatives i
    INNER JOIN public.okr_team_key_results kr ON i.kr_id = kr.id
    WHERE kr.team_objective_id = p_objective_id AND kr.bu_id = p_bu_id AND i.deleted_at IS NULL;

    IF v_initiative_count > 0 THEN
      v_initiatives_score := v_completed_initiatives::NUMERIC / v_initiative_count;
    END IF;
  END IF;

  v_final_score := ROUND(
    (COALESCE(v_kr_progress_avg, 0) * 0.40) +
    (COALESCE(v_confidence_score, 50) * 0.20) +
    (COALESCE(v_cadence_score, 50) * 0.15) +
    (COALESCE(v_kpi_trend_score, 50) * 0.15) +
    (COALESCE(v_initiatives_score * 100, 50) * 0.10)
  )::INT;

  v_health_status := CASE
    WHEN v_final_score >= 80 THEN 'healthy'
    WHEN v_final_score >= 60 THEN 'attention'
    ELSE 'risk'
  END;

  RETURN jsonb_build_object(
    'score', v_final_score,
    'status', v_health_status,
    'components', jsonb_build_object(
      'progress', ROUND(COALESCE(v_kr_progress_avg, 0)),
      'confidence', ROUND(COALESCE(v_confidence_score, 50)),
      'cadence', ROUND(COALESCE(v_cadence_score, 50)),
      'kpi_trend', ROUND(COALESCE(v_kpi_trend_score, 50)),
      'initiatives_flow', ROUND(COALESCE(v_initiatives_score * 100, 50))
    ),
    'meta', jsonb_build_object(
      'computed_at', now(),
      'kr_count', v_kr_count,
      'active_kr_count', v_active_kr_count,
      'stale_count', v_stale_count
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.calculate_objective_health(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.calculate_objective_health(uuid, text, uuid) TO authenticated, service_role;

-- =====================================================================
-- 5. Tighten 16 RLS SELECT policies to require active BU membership / admin
-- =====================================================================
DROP POLICY IF EXISTS "modules_select_v2" ON public.modules;
CREATE POLICY "modules_select_v2" ON public.modules
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "Anyone authenticated can read templates v2" ON public.permission_templates_v2;
CREATE POLICY "Anyone authenticated can read templates v2" ON public.permission_templates_v2
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "Anyone authenticated can read template items v2" ON public.permission_template_items_v2;
CREATE POLICY "Anyone authenticated can read template items v2" ON public.permission_template_items_v2
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "okr_cancellation_reasons_select" ON public.okr_cancellation_reasons;
CREATE POLICY "okr_cancellation_reasons_select" ON public.okr_cancellation_reasons
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "runbooks_select" ON public.notification_health_runbooks;
CREATE POLICY "runbooks_select" ON public.notification_health_runbooks
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.bu_user_memberships m
      WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL AND m.role_in_bu IN ('admin', 'super_admin')
    )
  );

DROP POLICY IF EXISTS "okr_reports_config_select_v2" ON public.okr_reports_config;
CREATE POLICY "okr_reports_config_select_v2" ON public.okr_reports_config
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR public.has_permission(public.my_profile_id(), NULL::uuid, 'platform.okr_reports.manage:global')
    OR EXISTS (
      SELECT 1 FROM public.bu_user_memberships m
      WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL AND m.role_in_bu IN ('admin', 'super_admin')
    )
  );

DROP POLICY IF EXISTS "Template versions readable by authenticated" ON public.notification_template_versions;
CREATE POLICY "Template versions readable by authenticated" ON public.notification_template_versions
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.notification_templates nt
      WHERE nt.id = notification_template_versions.template_id
        AND (
          (nt.bu_id IS NULL AND EXISTS (
            SELECT 1 FROM public.bu_user_memberships m
            WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL AND m.role_in_bu IN ('admin', 'super_admin')
          ))
          OR (nt.bu_id IS NOT NULL AND public.is_bu_admin(auth.uid(), nt.bu_id))
        )
    )
  );

DROP POLICY IF EXISTS "permission_catalog_select_v2" ON public.permission_catalog;
CREATE POLICY "permission_catalog_select_v2" ON public.permission_catalog
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "Template variables readable by authenticated" ON public.notification_template_variables;
CREATE POLICY "Template variables readable by authenticated" ON public.notification_template_variables
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.bu_user_memberships m
      WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL AND m.role_in_bu IN ('admin', 'super_admin')
    )
  );

DROP POLICY IF EXISTS "notification_channels_select" ON public.notification_channels;
CREATE POLICY "notification_channels_select" ON public.notification_channels
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "notification_events_select" ON public.notification_events;
CREATE POLICY "notification_events_select" ON public.notification_events
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "notification_templates_select" ON public.notification_templates;
CREATE POLICY "notification_templates_select" ON public.notification_templates
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR (bu_id IS NOT NULL AND public.user_has_bu_access(auth.uid(), bu_id))
    OR (bu_id IS NULL AND EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL))
  );

DROP POLICY IF EXISTS "automation_action_catalog_select" ON public.automation_action_catalog;
CREATE POLICY "automation_action_catalog_select" ON public.automation_action_catalog
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "hub_integrations_catalog_select" ON public.hub_integrations_catalog;
CREATE POLICY "hub_integrations_catalog_select" ON public.hub_integrations_catalog
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "permission_presets_select" ON public.permission_presets;
CREATE POLICY "permission_presets_select" ON public.permission_presets
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );

DROP POLICY IF EXISTS "automation_event_catalog_select" ON public.automation_event_catalog;
CREATE POLICY "automation_event_catalog_select" ON public.automation_event_catalog
  FOR SELECT TO authenticated
  USING (
    public.is_platform_admin(auth.uid())
    OR EXISTS (SELECT 1 FROM public.bu_user_memberships m WHERE m.user_id = auth.uid() AND m.deleted_at IS NULL)
  );