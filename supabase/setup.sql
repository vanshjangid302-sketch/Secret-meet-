-- Secret Meet: public signup + privacy-safe nearby discovery
-- Run once in Supabase SQL Editor. Does not delete or reset existing data.

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS latitude double precision,
  ADD COLUMN IF NOT EXISTS longitude double precision;

CREATE INDEX IF NOT EXISTS profiles_location_idx
  ON public.profiles (latitude, longitude)
  WHERE latitude IS NOT NULL AND longitude IS NOT NULL;

-- Automatically create a basic profile for every new Auth signup.
CREATE OR REPLACE FUNCTION public.handle_new_secret_meet_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles (id, display_name, role, status, is_visible)
  VALUES (
    NEW.id,
    COALESCE(NULLIF(NEW.raw_user_meta_data->>'display_name', ''), ''),
    'user',
    'active',
    true
  )
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created_secret_meet ON auth.users;
CREATE TRIGGER on_auth_user_created_secret_meet
AFTER INSERT ON auth.users
FOR EACH ROW EXECUTE FUNCTION public.handle_new_secret_meet_user();

-- Return approximate distance only; never expose another member's exact coordinates.
CREATE OR REPLACE FUNCTION public.discover_secret_meet_nearby(
  user_lat double precision,
  user_lon double precision,
  radius_km integer DEFAULT 100
)
RETURNS TABLE (
  id uuid,
  display_name text,
  age integer,
  area text,
  bio text,
  photo_url text,
  interests text,
  distance_km numeric
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    p.id,
    p.display_name,
    p.age,
    p.area,
    p.bio,
    p.photo_url,
    p.interests,
    ROUND((
      6371 * ACOS(LEAST(1.0, GREATEST(-1.0,
        COS(RADIANS(user_lat)) * COS(RADIANS(p.latitude)) *
        COS(RADIANS(p.longitude) - RADIANS(user_lon)) +
        SIN(RADIANS(user_lat)) * SIN(RADIANS(p.latitude))
      )))
    )::numeric, 1) AS distance_km
  FROM public.profiles p
  WHERE auth.uid() IS NOT NULL
    AND p.id <> auth.uid()
    AND p.status = 'active'
    AND p.is_visible = true
    AND p.age >= 18
    AND p.latitude IS NOT NULL
    AND p.longitude IS NOT NULL
    AND 6371 * ACOS(LEAST(1.0, GREATEST(-1.0,
      COS(RADIANS(user_lat)) * COS(RADIANS(p.latitude)) *
      COS(RADIANS(p.longitude) - RADIANS(user_lon)) +
      SIN(RADIANS(user_lat)) * SIN(RADIANS(p.latitude))
    ))) <= GREATEST(1, LEAST(COALESCE(radius_km, 100), 500))
    AND NOT EXISTS (
      SELECT 1 FROM public.blocks b
      WHERE (b.blocker_id = auth.uid() AND b.blocked_id = p.id)
         OR (b.blocker_id = p.id AND b.blocked_id = auth.uid())
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.likes l
      WHERE l.from_user = auth.uid() AND l.to_user = p.id AND l.liked = true
    )
  ORDER BY distance_km ASC
  LIMIT 100;
$$;

REVOKE ALL ON FUNCTION public.discover_secret_meet_nearby(double precision, double precision, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.discover_secret_meet_nearby(double precision, double precision, integer) TO authenticated;

-- Public profile photos. Uploads are restricted to each authenticated user's own folder.
INSERT INTO storage.buckets (id, name, public)
VALUES ('profile-photos', 'profile-photos', true)
ON CONFLICT (id) DO UPDATE SET public = true;

DROP POLICY IF EXISTS "Profile photos are publicly readable" ON storage.objects;
CREATE POLICY "Profile photos are publicly readable"
ON storage.objects FOR SELECT
TO public
USING (bucket_id = 'profile-photos');

DROP POLICY IF EXISTS "Users upload own profile photos" ON storage.objects;
CREATE POLICY "Users upload own profile photos"
ON storage.objects FOR INSERT
TO authenticated
WITH CHECK (
  bucket_id = 'profile-photos'
  AND (storage.foldername(name))[1] = auth.uid()::text
);

DROP POLICY IF EXISTS "Users update own profile photos" ON storage.objects;
CREATE POLICY "Users update own profile photos"
ON storage.objects FOR UPDATE
TO authenticated
USING (
  bucket_id = 'profile-photos'
  AND (storage.foldername(name))[1] = auth.uid()::text
)
WITH CHECK (
  bucket_id = 'profile-photos'
  AND (storage.foldername(name))[1] = auth.uid()::text
);

DROP POLICY IF EXISTS "Users delete own profile photos" ON storage.objects;
CREATE POLICY "Users delete own profile photos"
ON storage.objects FOR DELETE
TO authenticated
USING (
  bucket_id = 'profile-photos'
  AND (storage.foldername(name))[1] = auth.uid()::text
);


-- Give Admin access only to the owner's confirmed account.
UPDATE public.profiles
SET role = 'admin', status = 'active'
WHERE id = 'dde621b6-1fbb-465a-81ef-03fa754b9817';


-- 8. Search by exact public profile UUID.
-- Uses caller permissions/RLS; only visible, active 18+ profiles are returned.
CREATE OR REPLACE FUNCTION public.discover_secret_meet_by_profile_id(
  search_profile_id uuid
)
RETURNS TABLE (
  id uuid,
  display_name text,
  age integer,
  area text,
  bio text,
  photo_url text,
  interests text
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT
    p.id,
    p.display_name,
    p.age,
    p.area,
    p.bio,
    p.photo_url,
    p.interests
  FROM public.profiles AS p
  WHERE auth.uid() IS NOT NULL
    AND search_profile_id IS NOT NULL
    AND p.id = search_profile_id
    AND p.id <> auth.uid()
    AND p.status = 'active'
    AND p.is_visible = true
    AND p.age >= 18
    AND NOT EXISTS (
      SELECT 1
      FROM public.blocks AS b
      WHERE (b.blocker_id = auth.uid() AND b.blocked_id = p.id)
         OR (b.blocker_id = p.id AND b.blocked_id = auth.uid())
    )
    AND NOT EXISTS (
      SELECT 1
      FROM public.likes AS l
      WHERE l.from_user = auth.uid()
        AND l.to_user = p.id
        AND l.liked = true
    )
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.discover_secret_meet_by_profile_id(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.discover_secret_meet_by_profile_id(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.discover_secret_meet_by_profile_id(uuid) TO authenticated;

-- Tighten discovery RPCs: caller's RLS policies apply to every returned profile.
CREATE OR REPLACE FUNCTION public.discover_secret_meet_nearby(
  user_lat double precision,
  user_lon double precision,
  radius_km integer DEFAULT 50
)
RETURNS TABLE (
  id uuid,
  display_name text,
  age integer,
  area text,
  bio text,
  photo_url text,
  interests text,
  distance_km numeric
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT
    p.id,
    p.display_name,
    p.age,
    p.area,
    p.bio,
    p.photo_url,
    p.interests,
    ROUND((
      6371 * ACOS(LEAST(1.0, GREATEST(-1.0,
        COS(RADIANS(user_lat)) * COS(RADIANS(p.latitude)) *
        COS(RADIANS(p.longitude) - RADIANS(user_lon)) +
        SIN(RADIANS(user_lat)) * SIN(RADIANS(p.latitude))
      )))
    )::numeric, 1) AS distance_km
  FROM public.profiles AS p
  WHERE auth.uid() IS NOT NULL
    AND user_lat BETWEEN -90 AND 90
    AND user_lon BETWEEN -180 AND 180
    AND radius_km BETWEEN 1 AND 250
    AND p.id <> auth.uid()
    AND p.status = 'active'
    AND p.is_visible = true
    AND p.age >= 18
    AND p.latitude IS NOT NULL
    AND p.longitude IS NOT NULL
    AND 6371 * ACOS(LEAST(1.0, GREATEST(-1.0,
      COS(RADIANS(user_lat)) * COS(RADIANS(p.latitude)) *
      COS(RADIANS(p.longitude) - RADIANS(user_lon)) +
      SIN(RADIANS(user_lat)) * SIN(RADIANS(p.latitude))
    ))) <= radius_km
    AND NOT EXISTS (
      SELECT 1 FROM public.blocks AS b
      WHERE (b.blocker_id = auth.uid() AND b.blocked_id = p.id)
         OR (b.blocker_id = p.id AND b.blocked_id = auth.uid())
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.likes AS l
      WHERE l.from_user = auth.uid()
        AND l.to_user = p.id
        AND l.liked = true
    )
  ORDER BY distance_km ASC
  LIMIT 100;
$$;

REVOKE ALL ON FUNCTION public.discover_secret_meet_nearby(double precision, double precision, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.discover_secret_meet_nearby(double precision, double precision, integer) FROM anon;
GRANT EXECUTE ON FUNCTION public.discover_secret_meet_nearby(double precision, double precision, integer) TO authenticated;

-- Add the PIN-code column used by the PIN search RPC.
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS postal_code text;

-- PIN-code search also runs under the caller's RLS permissions.
CREATE OR REPLACE FUNCTION public.discover_secret_meet_by_pincode(search_pin text)
RETURNS TABLE (
  id uuid,
  display_name text,
  age integer,
  area text,
  bio text,
  photo_url text,
  interests text
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT p.id, p.display_name, p.age, p.area, p.bio, p.photo_url, p.interests
  FROM public.profiles AS p
  WHERE auth.uid() IS NOT NULL
    AND search_pin ~ '^[1-9][0-9]{5}$'
    AND p.postal_code = search_pin
    AND p.id <> auth.uid()
    AND p.status = 'active'
    AND p.is_visible = true
    AND p.age >= 18
    AND NOT EXISTS (
      SELECT 1 FROM public.blocks AS b
      WHERE (b.blocker_id = auth.uid() AND b.blocked_id = p.id)
         OR (b.blocker_id = p.id AND b.blocked_id = auth.uid())
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.likes AS l
      WHERE l.from_user = auth.uid()
        AND l.to_user = p.id
        AND l.liked = true
    )
  LIMIT 100;
$$;

REVOKE ALL ON FUNCTION public.discover_secret_meet_by_pincode(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.discover_secret_meet_by_pincode(text) FROM anon;
GRANT EXECUTE ON FUNCTION public.discover_secret_meet_by_pincode(text) TO authenticated;


-- Optional LGBTQ+ identity and discovery preference fields.
-- These are voluntary profile details; users may leave them blank.
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS gender_identity text,
  ADD COLUMN IF NOT EXISTS pronouns text,
  ADD COLUMN IF NOT EXISTS interested_in text;


-- Friend requests: pending/accepted/rejected connections.
CREATE TABLE IF NOT EXISTS public.friend_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  receiver_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted','rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT friend_requests_not_self CHECK (sender_id <> receiver_id),
  CONSTRAINT friend_requests_pair_unique UNIQUE (sender_id, receiver_id)
);
ALTER TABLE public.friend_requests ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE ON public.friend_requests TO authenticated;
DROP POLICY IF EXISTS "Users view own friend requests" ON public.friend_requests;
CREATE POLICY "Users view own friend requests" ON public.friend_requests
  FOR SELECT TO authenticated USING (auth.uid() = sender_id OR auth.uid() = receiver_id);
DROP POLICY IF EXISTS "Users send own friend requests" ON public.friend_requests;
CREATE POLICY "Users send own friend requests" ON public.friend_requests
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = sender_id AND status = 'pending');
DROP POLICY IF EXISTS "Recipients respond to friend requests" ON public.friend_requests;
CREATE POLICY "Recipients respond to friend requests" ON public.friend_requests
  FOR UPDATE TO authenticated
  USING (auth.uid() = receiver_id AND status = 'pending')
  WITH CHECK (auth.uid() = receiver_id AND status IN ('accepted','rejected'));

-- Private chat photo attachments. The path format is match_id/user_id/filename.
ALTER TABLE public.messages
  ADD COLUMN IF NOT EXISTS message_type text NOT NULL DEFAULT 'text',
  ADD COLUMN IF NOT EXISTS attachment_path text;
DO $$ BEGIN
  ALTER TABLE public.messages ADD CONSTRAINT messages_type_check
    CHECK (message_type IN ('text','image'));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('chat-photos','chat-photos',false,5242880,ARRAY['image/jpeg','image/png','image/webp'])
ON CONFLICT (id) DO UPDATE SET public=false, file_size_limit=5242880, allowed_mime_types=ARRAY['image/jpeg','image/png','image/webp'];

DROP POLICY IF EXISTS "Chat participants upload chat photos" ON storage.objects;
CREATE POLICY "Chat participants upload chat photos" ON storage.objects
FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'chat-photos'
  AND (storage.foldername(name))[2] = auth.uid()::text
  AND EXISTS (
    SELECT 1 FROM public.matches m
    WHERE m.id::text = (storage.foldername(name))[1]
      AND (m.user_a = auth.uid() OR m.user_b = auth.uid())
  )
);
DROP POLICY IF EXISTS "Chat participants read chat photos" ON storage.objects;
CREATE POLICY "Chat participants read chat photos" ON storage.objects
FOR SELECT TO authenticated
USING (
  bucket_id = 'chat-photos'
  AND EXISTS (
    SELECT 1 FROM public.messages msg
    JOIN public.matches m ON m.id = msg.match_id
    WHERE msg.attachment_path = name
      AND (m.user_a = auth.uid() OR m.user_b = auth.uid())
  )
);
DROP POLICY IF EXISTS "Chat owners delete own chat photos" ON storage.objects;
CREATE POLICY "Chat owners delete own chat photos" ON storage.objects
FOR DELETE TO authenticated
USING (
  bucket_id = 'chat-photos'
  AND (storage.foldername(name))[2] = auth.uid()::text
  AND EXISTS (
    SELECT 1 FROM public.matches m
    WHERE m.id::text = (storage.foldername(name))[1]
      AND (m.user_a = auth.uid() OR m.user_b = auth.uid())
  )
);


-- Accepted friend requests become chat-enabled connections in matches.
CREATE OR REPLACE FUNCTION public.create_match_for_accepted_friend_request()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status = 'accepted' AND OLD.status IS DISTINCT FROM 'accepted' THEN
    INSERT INTO public.matches (user_a, user_b)
    VALUES (LEAST(NEW.sender_id, NEW.receiver_id), GREATEST(NEW.sender_id, NEW.receiver_id))
    ON CONFLICT (user_a, user_b) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS friend_request_accept_creates_match ON public.friend_requests;
CREATE TRIGGER friend_request_accept_creates_match
AFTER UPDATE OF status ON public.friend_requests
FOR EACH ROW EXECUTE FUNCTION public.create_match_for_accepted_friend_request();
