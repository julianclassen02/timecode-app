-- Every hour: send plan emails that are due. The call needs no secret, as it can only send what is due, once.
create extension if not exists pg_cron;
create extension if not exists pg_net;
select cron.schedule('plan-mails', '17 * * * *', $$select net.http_post(url := 'https://tifqvavdozuvhzhmodpo.supabase.co/functions/v1/plans', body := '{"action":"mail"}'::jsonb)$$);
