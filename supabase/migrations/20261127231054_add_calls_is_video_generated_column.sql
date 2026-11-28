ALTER TABLE public.calls
ADD COLUMN is_video BOOLEAN
GENERATED ALWAYS AS (type = 'video') STORED;
