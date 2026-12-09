-- 뉴스레터 구독 상태 변경 이력 (2026-12-09)
--
-- 구독이 저절로 풀린다는 문제가 있었는데, Supabase 요청 로그는 하루치만 남아서 누가 바꿨는지 알 수 없었다.
-- profiles.newsletter_subscribed / newsletter_paused 와 newsletter_guest_subscribers.status 가 바뀔 때마다
-- 누가(사이트 본인·관리자·n8n) 언제 바꿨는지 한 줄씩 남긴다.
--
-- 읽는 법
-- - actor_role = 'service_role' → n8n(메일의 구독 해지 링크 등). 'authenticated' → 리서치허브 사이트.
-- - 사이트에서 바꾼 경우 actor_uid가 subscriber_id와 같으면 본인, 다르면 관리자 화면에서 바꾼 것.
-- - user_agent / client_ip 는 요청 헤더 값. SQL Editor처럼 DB에 직접 접속해 바꾸면 비어 있다.
-- - 트리거 안에서 오류가 나도 원래 변경은 그대로 성공하도록 예외를 삼킨다.

create table if not exists public.newsletter_subscription_log (
  id bigserial primary key,
  changed_at timestamptz not null default now(),
  subscriber_kind text not null,   -- profile | guest
  subscriber_id uuid not null,
  email text,
  field text not null,             -- newsletter_subscribed | newsletter_paused | status
  old_value text,
  new_value text,
  actor_role text,
  actor_uid uuid,
  actor_email text,
  user_agent text,
  client_ip text
);

create index if not exists newsletter_subscription_log_subscriber_idx
  on public.newsletter_subscription_log (subscriber_id, changed_at desc);
create index if not exists newsletter_subscription_log_changed_idx
  on public.newsletter_subscription_log (changed_at desc);

alter table public.newsletter_subscription_log enable row level security;

-- 읽기는 관리자만. 쓰기는 아래 security definer 트리거만 한다.
drop policy if exists nsl_admin_select on public.newsletter_subscription_log;
create policy nsl_admin_select on public.newsletter_subscription_log for select
  using (public.is_admin());

revoke all on public.newsletter_subscription_log from anon;
grant select on public.newsletter_subscription_log to authenticated;
grant select, insert, update, delete on public.newsletter_subscription_log to service_role;
grant usage, select on sequence public.newsletter_subscription_log_id_seq to service_role;

create or replace function public.log_newsletter_subscription_change()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  claims jsonb;
  headers jsonb;
  v_role text;
  v_uid uuid;
  v_email text;
  v_ua text;
  v_ip text;
begin
  begin
    claims := nullif(current_setting('request.jwt.claims', true), '')::jsonb;
    headers := nullif(current_setting('request.headers', true), '')::jsonb;
    v_role := coalesce(claims->>'role', session_user);  -- security definer 안이라 current_user는 소유자가 됨
    v_uid := case when claims->>'sub' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                  then (claims->>'sub')::uuid end;
    v_email := claims->>'email';
    v_ua := headers->>'user-agent';
    v_ip := coalesce(headers->>'cf-connecting-ip', headers->>'x-real-ip',
                     nullif(split_part(coalesce(headers->>'x-forwarded-for', ''), ',', 1), ''));

    if tg_table_name = 'profiles' then
      if new.newsletter_subscribed is distinct from old.newsletter_subscribed then
        insert into public.newsletter_subscription_log
          (subscriber_kind, subscriber_id, email, field, old_value, new_value, actor_role, actor_uid, actor_email, user_agent, client_ip)
        values
          ('profile', new.id, coalesce(new.newsletter_email, new.email), 'newsletter_subscribed',
           old.newsletter_subscribed::text, new.newsletter_subscribed::text, v_role, v_uid, v_email, v_ua, v_ip);
      end if;
      if new.newsletter_paused is distinct from old.newsletter_paused then
        insert into public.newsletter_subscription_log
          (subscriber_kind, subscriber_id, email, field, old_value, new_value, actor_role, actor_uid, actor_email, user_agent, client_ip)
        values
          ('profile', new.id, coalesce(new.newsletter_email, new.email), 'newsletter_paused',
           old.newsletter_paused::text, new.newsletter_paused::text, v_role, v_uid, v_email, v_ua, v_ip);
      end if;
    elsif tg_op = 'INSERT' then
      insert into public.newsletter_subscription_log
        (subscriber_kind, subscriber_id, email, field, old_value, new_value, actor_role, actor_uid, actor_email, user_agent, client_ip)
      values
        ('guest', new.id, new.email, 'status', null, new.status, v_role, v_uid, v_email, v_ua, v_ip);
    elsif new.status is distinct from old.status then
      insert into public.newsletter_subscription_log
        (subscriber_kind, subscriber_id, email, field, old_value, new_value, actor_role, actor_uid, actor_email, user_agent, client_ip)
      values
        ('guest', new.id, new.email, 'status', old.status, new.status, v_role, v_uid, v_email, v_ua, v_ip);
    end if;
  exception when others then
    raise warning 'log_newsletter_subscription_change 실패(구독 변경은 계속 진행): %', sqlerrm;
  end;
  return new;
end;
$$;

revoke all on function public.log_newsletter_subscription_change() from public, anon, authenticated;

drop trigger if exists trg_log_profile_subscription on public.profiles;
create trigger trg_log_profile_subscription
  after update of newsletter_subscribed, newsletter_paused on public.profiles
  for each row execute function public.log_newsletter_subscription_change();

drop trigger if exists trg_log_guest_subscription on public.newsletter_guest_subscribers;
create trigger trg_log_guest_subscription
  after insert or update of status on public.newsletter_guest_subscribers
  for each row execute function public.log_newsletter_subscription_change();
