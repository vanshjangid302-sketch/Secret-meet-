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
