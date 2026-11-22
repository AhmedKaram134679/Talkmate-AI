-- Phase 02.1.12: Server-Authoritative Image Mutation Ordering & Revisions
-- Local uncommitted migration to support atomic image updates with monotonically increasing revisions

-- 1. Ensure revision columns exist on profiles and conversations
ALTER TABLE public.profiles
ADD COLUMN IF NOT EXISTS avatar_revision BIGINT NOT NULL DEFAULT 0;

ALTER TABLE public.conversations
ADD COLUMN IF NOT EXISTS group_photo_revision BIGINT NOT NULL DEFAULT 0;

-- 2. Atomic RPC for Profile Avatar Mutation
CREATE OR REPLACE FUNCTION public.update_profile_avatar_atomic(
    p_user_id UUID,
    p_photo_url TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_updated_revision BIGINT;
    v_result JSONB;
BEGIN
    -- Authenticate caller
    IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
        RAISE EXCEPTION 'Unauthorized: Cannot update avatar of another user'
            USING ERRCODE = '42501';
    END IF;

    -- Update atomically with monotonically increasing revision
    UPDATE public.profiles
    SET avatar_url = TRIM(p_photo_url),
        avatar_revision = COALESCE(avatar_revision, 0) + 1
    WHERE id = p_user_id
    RETURNING avatar_revision INTO v_updated_revision;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Profile record not found for id %', p_user_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT jsonb_build_object(
        'id', id,
        'avatar_url', avatar_url,
        'avatar_revision', avatar_revision
    ) INTO v_result
    FROM public.profiles
    WHERE id = p_user_id;

    RETURN v_result;
END;
$$;

-- 3. Atomic RPC for Group Avatar Mutation
CREATE OR REPLACE FUNCTION public.update_group_avatar_atomic(
    p_chat_id UUID,
    p_photo_url TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_caller_id UUID := auth.uid();
    v_updated_revision BIGINT;
    v_result JSONB;
BEGIN
    IF v_caller_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required'
            USING ERRCODE = '42501';
    END IF;

    -- Enforce caller is participant or creator
    IF NOT EXISTS (
        SELECT 1 FROM public.conversation_participants
        WHERE conversation_id = p_chat_id AND user_id = v_caller_id
    ) AND NOT EXISTS (
        SELECT 1 FROM public.conversations
        WHERE id = p_chat_id AND creator_id = v_caller_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: Caller is not a participant of this conversation'
            USING ERRCODE = '42501';
    END IF;

    -- Update atomically with incremented revision
    UPDATE public.conversations
    SET group_photo_url = TRIM(p_photo_url),
        group_photo_revision = COALESCE(group_photo_revision, 0) + 1
    WHERE id = p_chat_id
    RETURNING group_photo_revision INTO v_updated_revision;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Conversation record not found for id %', p_chat_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT jsonb_build_object(
        'id', id,
        'group_photo_url', group_photo_url,
        'group_photo_revision', group_photo_revision
    ) INTO v_result
    FROM public.conversations
    WHERE id = p_chat_id;

    RETURN v_result;
END;
$$;

-- Revoke all from public, grant to authenticated and service_role
REVOKE ALL ON FUNCTION public.update_profile_avatar_atomic(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_profile_avatar_atomic(UUID, TEXT) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_group_avatar_atomic(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_group_avatar_atomic(UUID, TEXT) TO authenticated, service_role;
