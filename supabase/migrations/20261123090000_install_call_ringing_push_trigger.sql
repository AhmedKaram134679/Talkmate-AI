-- Migration: 20261123090000_install_call_ringing_push_trigger.sql
-- Description: Installs authoritative call ringing push trigger to dispatch FCM via push-handler Edge Function
-- Applicable when a new call row is created with status = 'ringing'

CREATE OR REPLACE FUNCTION public.notify_call_ringing_push()
RETURNS trigger AS $$
DECLARE
  service_role_key TEXT;
BEGIN
  -- Read key securely from Vault or database settings if available
  SELECT decrypted_secret INTO service_role_key 
  FROM vault.decrypted_secrets 
  WHERE name = 'service_role_key' 
  LIMIT 1;

  IF service_role_key IS NULL THEN
    service_role_key := current_setting('app.settings.service_role_key', true);
  END IF;

  -- Only trigger for NEW calls with ringing status
  IF (NEW.status = 'ringing') THEN
    PERFORM
      net.http_post(
        url := 'https://icdbbfsjbslzctshxytd.supabase.co/functions/v1/push-handler',
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'Authorization', 'Bearer ' || COALESCE(service_role_key, '')
        ),
        body := jsonb_build_object(
          'type', 'call_ringing',
          'call_id', NEW.id,
          'sender_id', COALESCE(NEW.sender_id, NEW.caller_id),
          'receiver_id', COALESCE(NEW.receiver_id, NEW.callee_id),
          'is_video', COALESCE(NEW.is_video, (NEW.type = 'video')),
          'timestamp', EXTRACT(EPOCH FROM NEW.created_at)::TEXT
        )
      );
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Drop trigger if exists to prevent duplicate definitions
DROP TRIGGER IF EXISTS on_call_inserted_ringing ON public.calls;

CREATE TRIGGER on_call_inserted_ringing
AFTER INSERT ON public.calls
FOR EACH ROW EXECUTE FUNCTION public.notify_call_ringing_push();
