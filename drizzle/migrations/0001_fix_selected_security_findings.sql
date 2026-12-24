ALTER TABLE public.otp_edit_sessions
  ADD COLUMN IF NOT EXISTS verified_email_hash text;

CREATE OR REPLACE FUNCTION public.contact_email_hint(p_phone text)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = public
AS $function$
BEGIN
  -- Phone-only lookups must not reveal whether a saved email exists.
  RETURN json_build_object('has_email', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.contact_email_hint(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.setup_admin_contact(p_name text, p_phone text DEFAULT NULL::text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_id uuid;
BEGIN
  v_id := public.get_admin_contact_id();
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Not admin';
  END IF;
  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.prevent_admin_escalation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $function$
DECLARE
  v_table_owner name;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.is_admin = true THEN
    SELECT pg_catalog.pg_get_userbyid(c.relowner)
      INTO v_table_owner
      FROM pg_catalog.pg_class c
     WHERE c.oid = 'public.contacts'::regclass;
    IF current_user <> v_table_owner THEN
      RAISE EXCEPTION 'Cannot create admin contact via direct insert';
    END IF;
  ELSIF TG_OP = 'UPDATE' AND (
    NEW.is_admin IS DISTINCT FROM OLD.is_admin
    OR NEW.auth_user_id IS DISTINCT FROM OLD.auth_user_id
  ) THEN
    SELECT pg_catalog.pg_get_userbyid(c.relowner)
      INTO v_table_owner
      FROM pg_catalog.pg_class c
     WHERE c.oid = 'public.contacts'::regclass;
    IF current_user <> v_table_owner THEN
      RAISE EXCEPTION 'Cannot modify admin status or account link directly';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.enforce_message_reply_same_conversation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_reply public.messages%ROWTYPE;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.reply_to_id IS NOT DISTINCT FROM OLD.reply_to_id THEN
    RETURN NEW;
  END IF;
  IF NEW.reply_to_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_reply
    FROM public.messages
   WHERE id = NEW.reply_to_id;
  IF v_reply.id IS NULL OR NOT (
    (v_reply.sender_id = NEW.sender_id AND v_reply.receiver_id = NEW.receiver_id)
    OR (v_reply.sender_id = NEW.receiver_id AND v_reply.receiver_id = NEW.sender_id)
  ) THEN
    RAISE EXCEPTION 'Reply target must belong to the same conversation';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.enforce_message_reply_same_conversation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS messages_reply_check_insert ON public.messages;
DROP TRIGGER IF EXISTS messages_reply_check_update ON public.messages;
CREATE TRIGGER messages_reply_check_insert
  BEFORE INSERT ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.enforce_message_reply_same_conversation();
CREATE TRIGGER messages_reply_check_update
  BEFORE UPDATE OF reply_to_id ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.enforce_message_reply_same_conversation();

CREATE OR REPLACE FUNCTION public.get_messages(p_token text, p_other_id uuid)
RETURNS TABLE(
  id uuid, sender_id uuid, receiver_id uuid, content text, image_url text,
  is_read boolean, created_at timestamptz, delivered_at timestamptz,
  read_at timestamptz, edited_at timestamptz, original_content text,
  reply_to_id uuid, reply_content text, reply_sender_id uuid, is_pinned boolean,
  unsent_at timestamptz, has_edit_history boolean, reactions jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_me uuid;
  v_count integer := 0;
  v_topic text;
BEGIN
  v_me := public.validate_chat_session(p_token);
  IF v_me IS NULL THEN RETURN; END IF;

  WITH updated AS (
    UPDATE public.messages m
       SET is_read = true,
           read_at = COALESCE(m.read_at, now()),
           delivered_at = COALESCE(m.delivered_at, now())
     WHERE m.sender_id = p_other_id
       AND m.receiver_id = v_me
       AND NOT m.is_read
    RETURNING m.id
  )
  SELECT count(*) INTO v_count FROM updated;

  IF v_count > 0 THEN
    v_topic := 'msg:' || LEAST(v_me::text, p_other_id::text) || ':' || GREATEST(v_me::text, p_other_id::text);
    PERFORM realtime.send(
      jsonb_build_object('sender_id', p_other_id, 'receiver_id', v_me, 'event', 'read'),
      'msg_update', v_topic, false
    );
  END IF;

  RETURN QUERY
    SELECT m.id, m.sender_id, m.receiver_id, m.content, m.image_url, m.is_read, m.created_at,
      m.delivered_at, m.read_at, m.edited_at, m.original_content, m.reply_to_id,
      r.content AS reply_content, r.sender_id AS reply_sender_id, m.is_pinned,
      m.unsent_at,
      EXISTS(SELECT 1 FROM public.message_edit_history h WHERE h.message_id = m.id) AS has_edit_history,
      COALESCE((
        SELECT jsonb_agg(jsonb_build_object('emoji', mr.emoji, 'reactor_id', mr.reactor_id))
        FROM public.message_reactions mr WHERE mr.message_id = m.id
      ), '[]'::jsonb) AS reactions
    FROM public.messages m
    LEFT JOIN public.messages r
      ON r.id = m.reply_to_id
     AND ((r.sender_id = m.sender_id AND r.receiver_id = m.receiver_id)
       OR (r.sender_id = m.receiver_id AND r.receiver_id = m.sender_id))
    WHERE ((m.sender_id = v_me AND m.receiver_id = p_other_id)
       OR (m.sender_id = p_other_id AND m.receiver_id = v_me))
      AND NOT m.deleted_by_sender
      AND NOT (v_me = ANY(m.deleted_for))
    ORDER BY m.created_at ASC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_admin_messages(p_other_id uuid)
RETURNS TABLE(
  id uuid, sender_id uuid, receiver_id uuid, content text, image_url text,
  is_read boolean, created_at timestamptz, delivered_at timestamptz,
  read_at timestamptz, deleted_by_sender boolean, edited_at timestamptz,
  original_content text, reply_to_id uuid, reply_content text, reply_sender_id uuid,
  is_pinned boolean, unsent_at timestamptz, has_edit_history boolean, reactions jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_admin uuid;
  v_count integer := 0;
  v_topic text;
BEGIN
  v_admin := public.get_admin_contact_id();
  IF v_admin IS NULL THEN RETURN; END IF;

  WITH updated AS (
    UPDATE public.messages m
       SET is_read = true,
           read_at = COALESCE(m.read_at, now()),
           delivered_at = COALESCE(m.delivered_at, now())
     WHERE m.sender_id = p_other_id
       AND m.receiver_id = v_admin
       AND NOT m.is_read
    RETURNING m.id
  )
  SELECT count(*) INTO v_count FROM updated;

  IF v_count > 0 THEN
    v_topic := 'msg:' || LEAST(v_admin::text, p_other_id::text) || ':' || GREATEST(v_admin::text, p_other_id::text);
    PERFORM realtime.send(
      jsonb_build_object('sender_id', p_other_id, 'receiver_id', v_admin, 'event', 'read'),
      'msg_update', v_topic, false
    );
  END IF;

  RETURN QUERY
    SELECT m.id, m.sender_id, m.receiver_id, m.content, m.image_url, m.is_read, m.created_at,
      m.delivered_at, m.read_at, m.deleted_by_sender, m.edited_at, m.original_content, m.reply_to_id,
      r.content AS reply_content, r.sender_id AS reply_sender_id, m.is_pinned, m.unsent_at,
      EXISTS(SELECT 1 FROM public.message_edit_history h WHERE h.message_id = m.id) AS has_edit_history,
      COALESCE((
        SELECT jsonb_agg(jsonb_build_object('emoji', mr.emoji, 'reactor_id', mr.reactor_id))
        FROM public.message_reactions mr WHERE mr.message_id = m.id
      ), '[]'::jsonb) AS reactions
    FROM public.messages m
    LEFT JOIN public.messages r
      ON r.id = m.reply_to_id
     AND ((r.sender_id = m.sender_id AND r.receiver_id = m.receiver_id)
       OR (r.sender_id = m.receiver_id AND r.receiver_id = m.sender_id))
    WHERE ((m.sender_id = v_admin AND m.receiver_id = p_other_id)
       OR (m.sender_id = p_other_id AND m.receiver_id = v_admin))
      AND NOT (v_admin = ANY(m.deleted_for))
    ORDER BY m.created_at ASC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_message_edit_history_admin(p_message_id uuid)
RETURNS TABLE(previous_content text, edited_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_admin uuid;
BEGIN
  v_admin := public.get_admin_contact_id();
  IF v_admin IS NULL THEN RETURN; END IF;

  RETURN QUERY
    SELECT h.previous_content, h.edited_at
      FROM public.message_edit_history h
      JOIN public.messages m ON m.id = h.message_id
     WHERE h.message_id = p_message_id
       AND (m.sender_id = v_admin OR m.receiver_id = v_admin)
     ORDER BY h.edited_at ASC;
END;
$function$;

DROP POLICY IF EXISTS "Admins can read messages" ON public.messages;
CREATE POLICY "Admins can read messages"
  ON public.messages FOR SELECT TO authenticated
  USING (
    sender_id = (SELECT public.get_admin_contact_id())
    OR receiver_id = (SELECT public.get_admin_contact_id())
  );

DROP POLICY IF EXISTS "Admins can read reactions" ON public.message_reactions;
CREATE POLICY "Admins can read reactions"
  ON public.message_reactions FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.messages m
     WHERE m.id = message_reactions.message_id
       AND (m.sender_id = (SELECT public.get_admin_contact_id())
         OR m.receiver_id = (SELECT public.get_admin_contact_id()))
  ));

DROP POLICY IF EXISTS "Admins can read edit history" ON public.message_edit_history;
CREATE POLICY "Admins can read edit history"
  ON public.message_edit_history FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.messages m
     WHERE m.id = message_edit_history.message_id
       AND (m.sender_id = (SELECT public.get_admin_contact_id())
         OR m.receiver_id = (SELECT public.get_admin_contact_id()))
  ));

CREATE OR REPLACE FUNCTION public.unsend_message(p_token text, p_message_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_me uuid;
  v_msg public.messages%ROWTYPE;
BEGIN
  v_me := public.validate_chat_session(p_token);
  IF v_me IS NULL THEN RAISE EXCEPTION 'Invalid session'; END IF;

  UPDATE public.messages
     SET unsent_at = now(), content = NULL, image_url = NULL
   WHERE id = p_message_id
     AND sender_id = v_me
     AND unsent_at IS NULL
  RETURNING * INTO v_msg;
  IF NOT FOUND THEN RETURN false; END IF;

  PERFORM public._broadcast_msg_update(p_message_id, v_msg.sender_id, v_msg.receiver_id, 'unsend');
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.unsend_message_admin(p_message_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_admin uuid;
  v_msg public.messages%ROWTYPE;
BEGIN
  v_admin := public.get_admin_contact_id();
  IF v_admin IS NULL THEN RAISE EXCEPTION 'Not admin'; END IF;

  UPDATE public.messages
     SET unsent_at = now(), content = NULL, image_url = NULL
   WHERE id = p_message_id
     AND sender_id = v_admin
     AND unsent_at IS NULL
  RETURNING * INTO v_msg;
  IF NOT FOUND THEN RETURN false; END IF;

  PERFORM public._broadcast_msg_update(p_message_id, v_msg.sender_id, v_msg.receiver_id, 'unsend');
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_admin_activity_logs(p_limit integer DEFAULT 50, p_offset integer DEFAULT 0, p_action_type text DEFAULT NULL::text)
RETURNS TABLE(id uuid, action_type text, description text, target_id text, target_type text, metadata jsonb, created_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF public.get_admin_contact_id() IS NULL THEN RAISE EXCEPTION 'Not admin'; END IF;

  RETURN QUERY
    SELECT l.id, l.action_type, l.description, l.target_id, l.target_type, l.metadata, l.created_at
      FROM public.admin_activity_logs l
     WHERE (p_action_type IS NULL OR l.action_type = p_action_type)
     ORDER BY l.created_at DESC
     LIMIT p_limit OFFSET p_offset;
END;
$function$;

CREATE OR REPLACE FUNCTION public.log_admin_activity(p_action_type text, p_description text, p_target_id text DEFAULT NULL::text, p_target_type text DEFAULT NULL::text, p_metadata jsonb DEFAULT '{}'::jsonb)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_log_id uuid;
BEGIN
  IF public.get_admin_contact_id() IS NULL THEN RAISE EXCEPTION 'Not admin'; END IF;

  INSERT INTO public.admin_activity_logs (admin_user_id, action_type, description, target_id, target_type, metadata)
  VALUES (auth.uid(), p_action_type, p_description, p_target_id, p_target_type, p_metadata)
  RETURNING id INTO v_log_id;

  RETURN v_log_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_user_presence(p_contact_ids uuid[])
RETURNS TABLE(contact_id uuid, last_seen_at timestamptz, is_online boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_actor uuid;
BEGIN
  v_actor := COALESCE(public.get_admin_contact_id(), public.current_chat_session_contact());
  IF v_actor IS NULL THEN RETURN; END IF;

  UPDATE public.user_presence
     SET is_online = false
   WHERE user_presence.last_seen_at < now() - interval '2 minutes'
     AND user_presence.is_online = true;

  RETURN QUERY
    SELECT p.contact_id, p.last_seen_at, p.is_online
      FROM public.user_presence p
     WHERE p.contact_id = ANY(COALESCE(p_contact_ids, ARRAY[]::uuid[]))
       AND EXISTS (
         SELECT 1 FROM public.messages m
          WHERE (m.sender_id = v_actor AND m.receiver_id = p.contact_id)
             OR (m.sender_id = p.contact_id AND m.receiver_id = v_actor)
       );
END;
$function$;

CREATE OR REPLACE FUNCTION public.start_email_verified_session()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_email text;
  v_email_hash text;
  v_contact public.contacts%ROWTYPE;
  v_token text;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'NO_SESSION');
  END IF;

  v_email := lower(btrim(coalesce(auth.jwt() ->> 'email', '')));
  IF v_email = '' THEN
    RETURN jsonb_build_object('success', false, 'error', 'NO_EMAIL');
  END IF;

  SELECT * INTO v_contact
    FROM public.contacts
   WHERE lower(btrim(email)) = v_email
     AND is_admin = false
   ORDER BY updated_at DESC
   LIMIT 1;

  IF v_contact.id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'NOT_FOUND');
  END IF;

  DELETE FROM public.otp_edit_sessions
   WHERE phone = v_contact.phone
     AND (used = true OR expires_at <= now());

  v_email_hash := encode(extensions.digest(v_email::bytea, 'sha256'), 'hex');
  v_token := encode(gen_random_bytes(24), 'hex');
  INSERT INTO public.otp_edit_sessions (phone, session_token, expires_at, verified_email_hash)
  VALUES (v_contact.phone, v_token, now() + interval '15 minutes', v_email_hash);

  RETURN jsonb_build_object(
    'success', true,
    'session_token', v_token,
    'contact', to_jsonb(v_contact) - 'secret_code_hash' - 'auth_user_id'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_contact_via_otp_session(
  p_session_token text,
  p_name text DEFAULT NULL,
  p_whatsapp text DEFAULT NULL,
  p_imo text DEFAULT NULL,
  p_telegram text DEFAULT NULL,
  p_facebook text DEFAULT NULL,
  p_email text DEFAULT NULL,
  p_category text DEFAULT NULL,
  p_custom_category text DEFAULT NULL,
  p_note text DEFAULT NULL,
  p_address text DEFAULT NULL,
  p_blood_group text DEFAULT NULL,
  p_birthday text DEFAULT NULL,
  p_photo_url text DEFAULT NULL,
  p_plain_phones text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_session public.otp_edit_sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_session
    FROM public.otp_edit_sessions
   WHERE session_token = p_session_token
     AND used = false
     AND expires_at > now()
   ORDER BY created_at DESC
   LIMIT 1
   FOR UPDATE;
  IF v_session.id IS NULL THEN RETURN false; END IF;

  UPDATE public.contacts SET
    name = COALESCE(p_name, name),
    whatsapp = COALESCE(p_whatsapp, whatsapp),
    imo = COALESCE(p_imo, imo),
    telegram = COALESCE(p_telegram, telegram),
    plain_phones = COALESCE(p_plain_phones, plain_phones),
    facebook = COALESCE(p_facebook, facebook),
    email = COALESCE(p_email, email),
    category = COALESCE(p_category, category),
    custom_category = COALESCE(p_custom_category, custom_category),
    note = COALESCE(p_note, note),
    address = COALESCE(p_address, address),
    blood_group = COALESCE(p_blood_group, blood_group),
    birthday = COALESCE(p_birthday, birthday),
    photo_url = CASE WHEN p_photo_url IS NULL THEN photo_url
                     WHEN p_photo_url = '' THEN NULL
                     ELSE p_photo_url END,
    updated_at = now()
   WHERE phone = v_session.phone
     AND is_admin = false
     AND (
       v_session.verified_email_hash IS NULL
       OR encode(extensions.digest(lower(btrim(coalesce(email, '')))::bytea, 'sha256'), 'hex') = v_session.verified_email_hash
     );

  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE public.otp_edit_sessions SET used = true WHERE id = v_session.id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.set_secret_via_otp_session(p_session_token text, p_new_secret text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_session public.otp_edit_sessions%ROWTYPE;
  v_hash text;
BEGIN
  IF p_new_secret IS NULL OR length(trim(p_new_secret)) < 4 THEN
    RAISE EXCEPTION 'SECRET_TOO_SHORT';
  END IF;

  SELECT * INTO v_session
    FROM public.otp_edit_sessions
   WHERE session_token = p_session_token
     AND used = false
     AND expires_at > now()
   ORDER BY created_at DESC
   LIMIT 1
   FOR UPDATE;
  IF v_session.id IS NULL THEN RETURN false; END IF;

  IF v_session.verified_email_hash IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.contacts c
     WHERE c.phone = v_session.phone
       AND c.is_admin = false
       AND encode(extensions.digest(lower(btrim(coalesce(c.email, '')))::bytea, 'sha256'), 'hex') = v_session.verified_email_hash
  ) THEN
    RETURN false;
  END IF;

  v_hash := encode(extensions.digest(p_new_secret::bytea, 'sha256'), 'hex');
  UPDATE public.contacts
     SET secret_code_hash = v_hash, updated_at = now()
   WHERE phone = v_session.phone
     AND is_admin = false
     AND (
       v_session.verified_email_hash IS NULL
       OR encode(extensions.digest(lower(btrim(coalesce(email, '')))::bytea, 'sha256'), 'hex') = v_session.verified_email_hash
     );
  IF NOT FOUND THEN RETURN false; END IF;

  UPDATE public.otp_edit_sessions SET used = true WHERE id = v_session.id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.generate_otp(p_phone text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_code text;
  v_contact_exists boolean;
BEGIN
  IF NOT public.check_rate_limit(p_phone, 'otp') THEN
    RETURN 'RATE_LIMITED';
  END IF;

  SELECT EXISTS(SELECT 1 FROM public.contacts WHERE phone = p_phone AND is_admin = false)
    INTO v_contact_exists;
  IF NOT v_contact_exists THEN
    RETURN 'SENT';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.otp_codes
     WHERE phone = p_phone
       AND created_at > now() - interval '24 hours'
       AND NOT used
  ) THEN
    RETURN 'SENT';
  END IF;

  v_code := lpad(floor(random() * 1000000)::text, 6, '0');
  UPDATE public.otp_codes SET used = true WHERE phone = p_phone AND NOT used;
  INSERT INTO public.otp_codes (phone, code)
  VALUES (p_phone, encode(extensions.digest(v_code::bytea, 'sha256'), 'hex'));

  RETURN 'SENT';
END;
$function$;

CREATE OR REPLACE FUNCTION public.verify_contact_by_phone(p_phone text)
RETURNS TABLE(id uuid, has_secret_code boolean, rate_limited boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NOT public.check_rate_limit(p_phone, 'verify_phone') THEN
    RETURN QUERY SELECT NULL::uuid, false, true;
    RETURN;
  END IF;
  RETURN QUERY SELECT NULL::uuid, false, false;
END;
$function$;

CREATE OR REPLACE FUNCTION public.start_otp_edit_session(p_phone text, p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_hash text;
  v_otp_id uuid;
  v_token text;
  v_contact public.contacts%ROWTYPE;
BEGIN
  SELECT * INTO v_contact
    FROM public.contacts
   WHERE phone = p_phone
     AND is_admin = false
   LIMIT 1;
  IF v_contact.id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'INVALID_OTP');
  END IF;

  v_hash := encode(extensions.digest(p_code::bytea, 'sha256'), 'hex');
  SELECT id INTO v_otp_id
    FROM public.otp_codes
   WHERE phone = p_phone
     AND code = v_hash
     AND used = false
     AND expires_at > now()
   ORDER BY created_at DESC
   LIMIT 1
   FOR UPDATE;
  IF v_otp_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'INVALID_OTP');
  END IF;

  UPDATE public.otp_codes SET used = true WHERE id = v_otp_id;
  PERFORM public.reset_rate_limit(p_phone, 'otp');
  DELETE FROM public.otp_edit_sessions
   WHERE phone = p_phone
     AND (used = true OR expires_at <= now());

  v_token := encode(gen_random_bytes(24), 'hex');
  INSERT INTO public.otp_edit_sessions (phone, session_token, expires_at)
  VALUES (p_phone, v_token, now() + interval '15 minutes');

  RETURN jsonb_build_object(
    'success', true,
    'session_token', v_token,
    'contact', jsonb_build_object(
      'id', v_contact.id,
      'name', v_contact.name,
      'phone', v_contact.phone,
      'whatsapp', v_contact.whatsapp,
      'imo', v_contact.imo,
      'telegram', v_contact.telegram,
      'plain_phones', v_contact.plain_phones,
      'facebook', v_contact.facebook,
      'email', v_contact.email,
      'category', v_contact.category,
      'custom_category', v_contact.custom_category,
      'note', v_contact.note,
      'address', v_contact.address,
      'blood_group', v_contact.blood_group,
      'birthday', v_contact.birthday,
      'photo_url', v_contact.photo_url,
      'created_at', v_contact.created_at,
      'updated_at', v_contact.updated_at
    )
  );
END;
$function$;

DROP POLICY IF EXISTS "Allow public uploads" ON storage.objects;
DROP POLICY IF EXISTS "contact-photos scoped upload" ON storage.objects;
CREATE POLICY "contact-photos scoped upload"
  ON storage.objects
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (
    bucket_id = 'contact-photos'
    AND lower(storage.extension(name)) = 'webp'
    AND (storage.foldername(name))[1] = 'intake'
  );