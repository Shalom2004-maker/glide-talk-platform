-- Harden authorization boundaries for profiles, conversations, messages and storage.
-- Apply after the existing 2026-03 migrations.

-- A signed-in user may edit only their public profile fields. Privileged flags
-- are changed exclusively through the admin-only SECURITY DEFINER RPC below.
REVOKE UPDATE ON TABLE public.profiles FROM PUBLIC, anon, authenticated;
GRANT UPDATE (display_name, avatar_url, bio, status_message)
  ON TABLE public.profiles TO authenticated;

-- Read receipts are the only client-writable message field.
REVOKE UPDATE ON TABLE public.messages FROM PUBLIC, anon, authenticated;
GRANT UPDATE (read_at) ON TABLE public.messages TO authenticated;

DROP POLICY IF EXISTS "Users can update read_at on messages in their conversations"
  ON public.messages;
CREATE POLICY "Participants can mark incoming messages as read"
  ON public.messages FOR UPDATE TO authenticated
  USING (
    sender_id <> auth.uid()
    AND public.is_conversation_participant(conversation_id)
  )
  WITH CHECK (
    sender_id <> auth.uid()
    AND public.is_conversation_participant(conversation_id)
  );

-- Conversation membership must be managed by the trusted RPC, not arbitrary
-- client INSERTs. The RPC creates the conversation and both participants.
DROP POLICY IF EXISTS "Users can add participants to conversations"
  ON public.conversation_participants;
REVOKE INSERT ON TABLE public.conversation_participants
  FROM PUBLIC, anon, authenticated;
REVOKE INSERT ON TABLE public.conversations
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.find_or_create_conversation(other_user_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conv_id UUID;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF other_user_id IS NULL OR other_user_id = auth.uid() THEN
    RAISE EXCEPTION 'A different conversation participant is required';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.user_blocks b
    WHERE (b.blocker_id = auth.uid() AND b.blocked_id = other_user_id)
       OR (b.blocker_id = other_user_id AND b.blocked_id = auth.uid())
  ) THEN
    RAISE EXCEPTION 'Conversation unavailable';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.user_id = other_user_id
      AND p.is_banned = false
      AND p.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Conversation participant unavailable';
  END IF;

  SELECT cp1.conversation_id INTO conv_id
  FROM public.conversation_participants cp1
  JOIN public.conversation_participants cp2
    ON cp1.conversation_id = cp2.conversation_id
  WHERE cp1.user_id = auth.uid()
    AND cp2.user_id = other_user_id
    AND (
      SELECT COUNT(*)
      FROM public.conversation_participants cp
      WHERE cp.conversation_id = cp1.conversation_id
    ) = 2
  LIMIT 1;

  IF conv_id IS NULL THEN
    INSERT INTO public.conversations DEFAULT VALUES
    RETURNING id INTO conv_id;

    INSERT INTO public.conversation_participants (conversation_id, user_id)
    VALUES (conv_id, auth.uid()), (conv_id, other_user_id);
  END IF;

  RETURN conv_id;
END;
$$;

REVOKE ALL ON FUNCTION public.find_or_create_conversation(UUID)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.find_or_create_conversation(UUID)
  TO authenticated;

-- Admin-only moderation and role changes. User-controlled profile updates
-- cannot set is_admin, is_banned, is_verified or deleted_at.
CREATE OR REPLACE FUNCTION public.admin_update_profile_flags(
  target_user_id UUID,
  new_is_admin BOOLEAN DEFAULT NULL,
  new_is_banned BOOLEAN DEFAULT NULL,
  new_is_verified BOOLEAN DEFAULT NULL,
  new_deleted_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Administrator access required';
  END IF;

  UPDATE public.profiles
  SET is_admin = COALESCE(new_is_admin, is_admin),
      is_banned = COALESCE(new_is_banned, is_banned),
      is_verified = COALESCE(new_is_verified, is_verified),
      deleted_at = COALESCE(new_deleted_at, deleted_at)
  WHERE user_id = target_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'User profile not found';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_profile_flags(UUID, BOOLEAN, BOOLEAN, BOOLEAN, TIMESTAMPTZ)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_profile_flags(UUID, BOOLEAN, BOOLEAN, BOOLEAN, TIMESTAMPTZ)
  TO authenticated;

-- Restrict uploads to a folder named for the authenticated user's own ID.
DROP POLICY IF EXISTS "Authenticated users can upload attachments" ON storage.objects;
CREATE POLICY "Users can upload attachments to their own folder"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'chat-attachments'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "Authenticated users can upload avatars" ON storage.objects;
CREATE POLICY "Users can upload avatars to their own folder"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );
