CREATE OR REPLACE FUNCTION public.contact_email_hint(p_phone text)
RETURNS json
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public
AS $function$
  SELECT json_build_object('has_email', true)
$function$;
REVOKE ALL ON FUNCTION public.contact_email_hint(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.contact_email_hint(text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.verify_contact_by_phone(p_phone text)
RETURNS TABLE(id uuid, has_secret_code boolean, rate_limited boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_placeholder_id constant uuid := '00000000-0000-0000-0000-000000000000';
BEGIN
  IF NOT public.check_rate_limit(p_phone, 'verify_phone') THEN
    RETURN QUERY SELECT v_placeholder_id, true, true;
    RETURN;
  END IF;

  -- Compatibility for older clients: never return a real contact ID or code status.
  RETURN QUERY SELECT v_placeholder_id, true, false;
END;
$function$;