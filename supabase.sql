-- «السؤال الشاطح» — نسخة خارجية مستقلة
-- الصق هذا الملف كاملًا في Supabase ← SQL Editor ← Run (مرة واحدة)
-- الجداول مسبوقة بـ shateh_ حتى لا تتعارض مع جداول «أصدقاء المخبأ» في نفس المشروع.
-- الأمان: لا وصول مباشر للجداول من المتصفح (RLS بلا سياسات + سحب الصلاحيات).
-- كل العمليات عبر دوال RPC بـ security definer تتحقق من رمز اللاعب السري (token)،
-- فلا يتسرب سؤال الشاطح ولا هويته قبل الكشف حتى لو فُحصت طلبات الشبكة.

create table if not exists public.shateh_rooms (
  code text primary key,
  phase text not null default 'lobby'
    check (phase in ('lobby','answer','discuss','vote','reveal','restart','box','final','ended')),
  category text not null default 'mixed'
    check (category in ('daily','food','travel','memories','mixed')),
  total_rounds int not null default 5 check (total_rounds in (3,5,8,10)),
  bonus boolean not null default true,
  round_no int not null default 0,
  host_id uuid,
  odd_id uuid,
  normal_q text,
  odd_q text,
  used jsonb not null default '[]'::jsonb,
  round_result jsonb,
  box_value int,
  box_winner_id uuid,
  box_applied boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.shateh_players (
  id uuid primary key default gen_random_uuid(),
  room_code text not null references public.shateh_rooms(code) on delete cascade,
  name text not null,
  token text not null,
  join_key text not null,
  is_host boolean not null default false,
  active boolean not null default true,
  score int not null default 0,
  created_at timestamptz not null default now(),
  unique (room_code, join_key)
);

create table if not exists public.shateh_answers (
  room_code text not null references public.shateh_rooms(code) on delete cascade,
  round_no int not null,
  player_id uuid not null,
  answer text not null default '',
  skipped boolean not null default false,
  primary key (room_code, round_no, player_id)
);

create table if not exists public.shateh_votes (
  room_code text not null references public.shateh_rooms(code) on delete cascade,
  round_no int not null,
  voter_id uuid not null,
  target_id uuid,
  skipped boolean not null default false,
  primary key (room_code, round_no, voter_id)
);

create table if not exists public.shateh_box_opens (
  room_code text not null references public.shateh_rooms(code) on delete cascade,
  player_id uuid not null,
  primary key (room_code, player_id)
);

-- ترحيل آمن لقاعدة قائمة: عمود الصندوق + توسيع خيارات الجولات إلى ٣/٥/٨/١٠
alter table public.shateh_rooms
  add column if not exists bonus boolean not null default true;
do $$
declare r record;
begin
  for r in
    select conname from pg_constraint
     where conrelid = 'public.shateh_rooms'::regclass
       and pg_get_constraintdef(oid) like '%total_rounds%'
  loop
    execute format('alter table public.shateh_rooms drop constraint %I', r.conname);
  end loop;
  alter table public.shateh_rooms
    add constraint shateh_rooms_total_rounds_check check (total_rounds in (3,5,8,10));
end $$;

alter table public.shateh_rooms enable row level security;
alter table public.shateh_players enable row level security;
alter table public.shateh_answers enable row level security;
alter table public.shateh_votes enable row level security;
alter table public.shateh_box_opens enable row level security;

revoke all on public.shateh_rooms, public.shateh_players, public.shateh_answers,
  public.shateh_votes, public.shateh_box_opens from anon, authenticated, public;

-- ===== دوال داخلية (لا تُستدعى من المتصفح مباشرة) =====

create or replace function public.shateh__auth(p_code text, p_token text)
returns public.shateh_players
language plpgsql security definer set search_path = public as $$
declare v_player public.shateh_players;
begin
  select * into v_player from shateh_players
   where room_code = upper(p_code) and token = p_token;
  if not found then
    raise exception 'انتهت جلستك أو الرمز غير صحيح، ادخل الغرفة من جديد';
  end if;
  return v_player;
end $$;

create or replace function public.shateh__reveal(p_code text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_room shateh_rooms;
  v_counts jsonb := '{}'::jsonb;
  v_gained jsonb := '{}'::jsonb;
  v_odd_votes int := 0;
  v_max_other int := 0;
  v_caught boolean;
  r record;
begin
  select * into v_room from shateh_rooms where code = p_code for update;
  if v_room.phase <> 'vote' then return; end if;

  for r in
    select target_id, count(*)::int as c from shateh_votes
     where room_code = p_code and round_no = v_room.round_no and target_id is not null
     group by target_id
  loop
    v_counts := v_counts || jsonb_build_object(r.target_id::text, r.c);
    if r.target_id = v_room.odd_id then v_odd_votes := r.c;
    else v_max_other := greatest(v_max_other, r.c); end if;
  end loop;

  -- قاعدة صارمة (قرار عبدالله): الشاطح ينكشف فقط إذا أخذ أعلى الأصوات منفردًا.
  -- التعادل على القمة أو عدم تصدّره = فلت وأخذ نقطة.
  v_caught := v_odd_votes > v_max_other and v_odd_votes > 0;

  for r in
    select voter_id from shateh_votes
     where room_code = p_code and round_no = v_room.round_no and target_id = v_room.odd_id
  loop
    update shateh_players set score = score + 1 where id = r.voter_id;
    v_gained := v_gained || jsonb_build_object(r.voter_id::text, 1);
  end loop;

  if not v_caught then
    update shateh_players set score = score + 1 where id = v_room.odd_id;
    v_gained := v_gained || jsonb_build_object(v_room.odd_id::text,
      coalesce((v_gained ->> v_room.odd_id::text)::int, 0) + 1);
  end if;

  update shateh_rooms
     set phase = 'reveal',
         round_result = jsonb_build_object(
           'odd_id', v_room.odd_id, 'caught', v_caught,
           'counts', v_counts, 'gained', v_gained),
         updated_at = now()
   where code = p_code;
end $$;

create or replace function public.shateh__finalize_box(p_code text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_room shateh_rooms;
begin
  select * into v_room from shateh_rooms where code = p_code for update;
  if v_room.phase <> 'box' or v_room.box_applied then return; end if;
  if v_room.box_winner_id is not null and v_room.box_value is not null then
    update shateh_players set score = score + v_room.box_value
     where id = v_room.box_winner_id;
  end if;
  update shateh_rooms set phase = 'final', box_applied = true, updated_at = now()
   where code = p_code;
end $$;

create or replace function public.shateh__maybe_advance(p_code text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_room shateh_rooms; v_active int; v_done int;
begin
  select * into v_room from shateh_rooms where code = p_code;
  select count(*) into v_active from shateh_players
   where room_code = p_code and active;
  if v_active = 0 then return; end if;

  if v_room.phase = 'answer' then
    select count(*) into v_done from shateh_answers a
      join shateh_players p on p.id = a.player_id and p.active
     where a.room_code = p_code and a.round_no = v_room.round_no;
    if v_done >= v_active then
      update shateh_rooms set phase = 'discuss', updated_at = now() where code = p_code;
    end if;
  elsif v_room.phase = 'vote' then
    select count(*) into v_done from shateh_votes v
      join shateh_players p on p.id = v.voter_id and p.active
     where v.room_code = p_code and v.round_no = v_room.round_no;
    if v_done >= v_active then
      perform shateh__reveal(p_code);
    end if;
  elsif v_room.phase = 'box' then
    select count(*) into v_done from shateh_box_opens b
      join shateh_players p on p.id = b.player_id and p.active
     where b.room_code = p_code;
    if v_done >= v_active then
      perform shateh__finalize_box(p_code);
    end if;
  end if;
end $$;

create or replace function public.shateh__player_left(p_code text, p_player_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_room shateh_rooms; v_active int; v_new_host uuid; v_new_winner uuid;
begin
  update shateh_players set active = false, is_host = false where id = p_player_id;
  select * into v_room from shateh_rooms where code = p_code for update;

  if v_room.host_id = p_player_id then
    select id into v_new_host from shateh_players
     where room_code = p_code and active order by created_at limit 1;
    update shateh_rooms set host_id = v_new_host where code = p_code;
    if v_new_host is not null then
      update shateh_players set is_host = true where id = v_new_host;
    end if;
    select * into v_room from shateh_rooms where code = p_code;
  end if;

  select count(*) into v_active from shateh_players
   where room_code = p_code and active;

  if v_active < 3 and v_room.phase in ('answer','discuss','vote','restart','box') then
    update shateh_rooms set phase = 'ended', updated_at = now() where code = p_code;
    return;
  end if;

  if v_room.odd_id = p_player_id and v_room.phase in ('answer','discuss','vote') then
    delete from shateh_answers where room_code = p_code and round_no = v_room.round_no;
    delete from shateh_votes where room_code = p_code and round_no = v_room.round_no;
    update shateh_rooms set phase = 'restart', updated_at = now() where code = p_code;
    return;
  end if;

  if v_room.phase = 'box' and v_room.box_winner_id = p_player_id
     and not exists (select 1 from shateh_box_opens
                      where room_code = p_code and player_id = p_player_id) then
    select p.id into v_new_winner from shateh_players p
     where p.room_code = p_code and p.active
       and not exists (select 1 from shateh_box_opens b
                        where b.room_code = p_code and b.player_id = p.id)
     order by random() limit 1;
    if v_new_winner is null then
      perform shateh__finalize_box(p_code);
      return;
    end if;
    update shateh_rooms set box_winner_id = v_new_winner where code = p_code;
  end if;

  perform shateh__maybe_advance(p_code);
end $$;

-- ===== دوال المتصفح (RPC) =====

create or replace function public.shateh_create_room(
  p_name text, p_join_key text, p_token text, p_category text, p_rounds int, p_bonus boolean)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_code text; v_player_id uuid; v_chars text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; i int;
begin
  if length(trim(coalesce(p_name,''))) = 0 then raise exception 'اكتب اسمك أولًا'; end if;
  if p_category not in ('daily','food','travel','memories','mixed') then p_category := 'mixed'; end if;
  if p_rounds not in (3,5,8,10) then p_rounds := 5; end if;
  p_bonus := coalesce(p_bonus, false) and p_rounds in (5,10);
  delete from shateh_rooms where created_at < now() - interval '2 days';
  for i in 1..20 loop
    v_code := '';
    for j in 1..4 loop
      v_code := v_code || substr(v_chars, 1 + floor(random() * length(v_chars))::int, 1);
    end loop;
    begin
      insert into shateh_rooms(code, category, total_rounds, bonus) values (v_code, p_category, p_rounds, p_bonus);
      insert into shateh_players(room_code, name, token, join_key, is_host)
        values (v_code, left(trim(p_name), 20), p_token, p_join_key, true)
        returning id into v_player_id;
      update shateh_rooms set host_id = v_player_id where code = v_code;
      return jsonb_build_object('code', v_code, 'player_id', v_player_id);
    exception when unique_violation then
      -- رمز مكرر، جرّب غيره
    end;
  end loop;
  raise exception 'تعذّر إنشاء الغرفة، حاول مرة ثانية';
end $$;

create or replace function public.shateh_join_room(
  p_code text, p_name text, p_join_key text, p_token text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_room shateh_rooms; v_player shateh_players; v_active int;
begin
  if length(trim(coalesce(p_name,''))) = 0 then raise exception 'اكتب اسمك أولًا'; end if;
  select * into v_room from shateh_rooms where code = upper(trim(p_code));
  if not found then raise exception 'الغرفة غير موجودة، تأكد من الرمز'; end if;

  select * into v_player from shateh_players
   where room_code = v_room.code and join_key = p_join_key;
  if found then
    -- نفس الجهاز يعيد المحاولة/الدخول: نفس المقعد، بدون تكرار
    update shateh_players
       set token = p_token, name = left(trim(p_name), 20),
           active = case when v_room.phase in ('lobby','final','ended') then true else active end
     where id = v_player.id;
    return jsonb_build_object('code', v_room.code, 'player_id', v_player.id);
  end if;

  if v_room.phase <> 'lobby' then
    raise exception 'بدأت المباراة في هذه الغرفة، انتظر مباراة جديدة أو اطلب رمزًا آخر';
  end if;
  select count(*) into v_active from shateh_players
   where room_code = v_room.code and active;
  if v_active >= 12 then raise exception 'الغرفة ممتلئة (١٢ لاعبًا كحد أقصى)'; end if;

  insert into shateh_players(room_code, name, token, join_key)
    values (v_room.code, left(trim(p_name), 20), p_token, p_join_key)
    returning id into v_player.id;
  return jsonb_build_object('code', v_room.code, 'player_id', v_player.id);
end $$;

create or replace function public.shateh_state(p_code text, p_token text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms; v_players jsonb; v_answers jsonb;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;

  select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'name', p.name, 'score', p.score,
      'is_host', p.is_host, 'active', p.active,
      'answered', exists (select 1 from shateh_answers a
        where a.room_code = p.room_code and a.round_no = v_room.round_no and a.player_id = p.id),
      'voted', exists (select 1 from shateh_votes v
        where v.room_code = p.room_code and v.round_no = v_room.round_no and v.voter_id = p.id),
      'box_opened', exists (select 1 from shateh_box_opens b
        where b.room_code = p.room_code and b.player_id = p.id)
    ) order by p.created_at), '[]'::jsonb)
    into v_players
    from shateh_players p where p.room_code = v_room.code;

  if v_room.phase in ('discuss','vote') then
    select coalesce(jsonb_agg(a.answer order by md5(a.room_code || a.round_no || a.player_id::text)), '[]'::jsonb)
      into v_answers
      from shateh_answers a
      join shateh_players p on p.id = a.player_id and p.active
     where a.room_code = v_room.code and a.round_no = v_room.round_no
       and not a.skipped and length(trim(a.answer)) > 0;
  elsif v_room.phase in ('reveal','final','ended','box') then
    select coalesce(jsonb_agg(jsonb_build_object(
        'player_id', p.id, 'name', p.name, 'answer', a.answer, 'skipped', a.skipped,
        'is_odd', p.id = v_room.odd_id)
        order by md5(a.room_code || a.round_no || a.player_id::text)), '[]'::jsonb)
      into v_answers
      from shateh_answers a
      join shateh_players p on p.id = a.player_id
     where a.room_code = v_room.code and a.round_no = v_room.round_no;
  else
    v_answers := '[]'::jsonb;
  end if;

  return jsonb_build_object(
    'code', v_room.code,
    'phase', v_room.phase,
    'category', v_room.category,
    'total_rounds', v_room.total_rounds,
    'bonus', v_room.bonus,
    'round_no', v_room.round_no,
    'host_id', v_room.host_id,
    'players', v_players,
    'me', jsonb_build_object('id', v_me.id, 'name', v_me.name,
                             'is_host', v_me.is_host, 'active', v_me.active),
    'my_question', case when v_room.phase = 'answer'
                        then case when v_me.id = v_room.odd_id then v_room.odd_q else v_room.normal_q end
                        else null end,
    'normal_question', case when v_room.phase in ('discuss','vote','reveal','box','final')
                            then v_room.normal_q else null end,
    'odd_question', case when v_room.phase in ('reveal','box','final')
                         then v_room.odd_q else null end,
    'answers', v_answers,
    'my_answer', (select a.answer from shateh_answers a
                   where a.room_code = v_room.code and a.round_no = v_room.round_no
                     and a.player_id = v_me.id and not a.skipped),
    'my_vote', (select v.target_id from shateh_votes v
                 where v.room_code = v_room.code and v.round_no = v_room.round_no
                   and v.voter_id = v_me.id),
    'round_result', case when v_room.phase in ('reveal','box','final')
                         then v_room.round_result else null end,
    'box_value', v_room.box_value,
    'box_my_result', case
        when exists (select 1 from shateh_box_opens b
                      where b.room_code = v_room.code and b.player_id = v_me.id)
        then case when v_room.box_winner_id = v_me.id then v_room.box_value else 0 end
        else null end,
    'box_winner_id', case when v_room.phase = 'final' then v_room.box_winner_id else null end,
    'used', case when v_me.is_host then v_room.used else null end
  );
end $$;

create or replace function public.shateh_update_settings(
  p_code text, p_token text, p_category text, p_rounds int, p_bonus boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يغيّر الإعدادات'; end if;
  if v_room.phase <> 'lobby' then raise exception 'الإعدادات تتغير قبل بدء المباراة فقط'; end if;
  if p_category not in ('daily','food','travel','memories','mixed') then p_category := v_room.category; end if;
  if p_rounds not in (3,5,8,10) then p_rounds := v_room.total_rounds; end if;
  p_bonus := coalesce(p_bonus, false) and p_rounds in (5,10);
  update shateh_rooms set category = p_category, total_rounds = p_rounds, bonus = p_bonus, updated_at = now()
   where code = v_room.code;
  return jsonb_build_object('ok', true);
end $$;

-- بدء جولة / الجولة التالية / إعادة جولة بعد انسحاب الشاطح / الانتقال لصندوق الحظ
-- المضيف يرسل زوج الأسئلة من بنك اللعبة، والخادم يختار الشاطح سرًا
create or replace function public.shateh_start_round(
  p_code text, p_token text, p_normal_q text, p_odd_q text,
  p_used_key text, p_reset_used boolean default false, p_reset_prefix text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms; v_active int; v_odd uuid; v_winner uuid;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code for update;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يبدأ الجولة'; end if;
  select count(*) into v_active from shateh_players
   where room_code = v_room.code and active;
  if v_active < 3 then raise exception 'تحتاجون ٣ لاعبين على الأقل لبدء اللعب'; end if;

  if v_room.phase = 'reveal' and v_room.round_no >= v_room.total_rounds then
    if not v_room.bonus then
      update shateh_rooms
         set phase = 'final', box_value = null, box_winner_id = null,
             box_applied = false, updated_at = now()
       where code = v_room.code;
      return jsonb_build_object('ok', true, 'phase', 'final');
    end if;
    select id into v_winner from shateh_players
     where room_code = v_room.code and active order by random() limit 1;
    delete from shateh_box_opens where room_code = v_room.code;
    update shateh_rooms
       set phase = 'box',
           box_value = case when v_room.total_rounds = 5 then 2 else 1 end,
           box_winner_id = v_winner, box_applied = false, updated_at = now()
     where code = v_room.code;
    return jsonb_build_object('ok', true, 'phase', 'box');
  end if;

  if v_room.phase not in ('lobby','reveal','restart') then
    raise exception 'ما تقدر تبدأ جولة في هذه المرحلة';
  end if;

  if v_room.phase = 'lobby' then
    v_room.round_no := 1;
  elsif v_room.phase = 'reveal' then
    v_room.round_no := v_room.round_no + 1;
  end if;

  select id into v_odd from shateh_players
   where room_code = v_room.code and active order by random() limit 1;

  delete from shateh_answers where room_code = v_room.code and round_no = v_room.round_no;
  delete from shateh_votes where room_code = v_room.code and round_no = v_room.round_no;

  update shateh_rooms
     set phase = 'answer', round_no = v_room.round_no, odd_id = v_odd,
         normal_q = p_normal_q, odd_q = p_odd_q, round_result = null,
         used = case
           when p_reset_used and coalesce(p_reset_prefix,'') = '' then jsonb_build_array(p_used_key)
           when p_reset_used then
             coalesce((select jsonb_agg(x) from jsonb_array_elements_text(used) x
                        where x not like p_reset_prefix || ':%'), '[]'::jsonb)
             || jsonb_build_array(p_used_key)
           when used @> jsonb_build_array(p_used_key) then used
           else used || jsonb_build_array(p_used_key) end,
         updated_at = now()
   where code = v_room.code;
  return jsonb_build_object('ok', true, 'phase', 'answer', 'round_no', v_room.round_no);
end $$;

create or replace function public.shateh_answer(p_code text, p_token text, p_answer text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if v_room.phase <> 'answer' then raise exception 'انتهى وقت الإجابة'; end if;
  if not v_me.active then raise exception 'أنت خارج هذه المباراة'; end if;
  if length(trim(coalesce(p_answer,''))) = 0 then raise exception 'اكتب إجابتك أولًا'; end if;
  insert into shateh_answers(room_code, round_no, player_id, answer, skipped)
    values (v_room.code, v_room.round_no, v_me.id, left(trim(p_answer), 200), false)
    on conflict (room_code, round_no, player_id)
    do update set answer = excluded.answer, skipped = false;
  perform shateh__maybe_advance(v_room.code);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.shateh_to_vote(p_code text, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يبدأ التصويت'; end if;
  if v_room.phase <> 'discuss' then raise exception 'التصويت يبدأ بعد النقاش'; end if;
  update shateh_rooms set phase = 'vote', updated_at = now() where code = v_room.code;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.shateh_vote(p_code text, p_token text, p_target uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if v_room.phase <> 'vote' then raise exception 'انتهى وقت التصويت'; end if;
  if not v_me.active then raise exception 'أنت خارج هذه المباراة'; end if;
  if p_target = v_me.id then raise exception 'ما تقدر تصوّت على نفسك'; end if;
  if not exists (select 1 from shateh_players
                  where id = p_target and room_code = v_room.code and active) then
    raise exception 'هذا اللاعب مو موجود في الغرفة';
  end if;
  insert into shateh_votes(room_code, round_no, voter_id, target_id, skipped)
    values (v_room.code, v_room.round_no, v_me.id, p_target, false)
    on conflict (room_code, round_no, voter_id)
    do update set target_id = excluded.target_id, skipped = false;
  perform shateh__maybe_advance(v_room.code);
  return jsonb_build_object('ok', true);
end $$;

-- المضيف يتخطى لاعبًا متوقفًا في الإجابة أو التصويت حتى لا تعلق المباراة
create or replace function public.shateh_skip_player(p_code text, p_token text, p_target uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يتخطى لاعبًا'; end if;
  if not exists (select 1 from shateh_players
                  where id = p_target and room_code = v_room.code and active) then
    raise exception 'هذا اللاعب مو موجود في الغرفة';
  end if;
  if v_room.phase = 'answer' then
    insert into shateh_answers(room_code, round_no, player_id, answer, skipped)
      values (v_room.code, v_room.round_no, p_target, '', true)
      on conflict (room_code, round_no, player_id) do nothing;
  elsif v_room.phase = 'vote' then
    insert into shateh_votes(room_code, round_no, voter_id, target_id, skipped)
      values (v_room.code, v_room.round_no, p_target, null, true)
      on conflict (room_code, round_no, voter_id) do nothing;
  else
    raise exception 'التخطي متاح في مرحلتي الإجابة والتصويت فقط';
  end if;
  perform shateh__maybe_advance(v_room.code);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.shateh_remove_player(p_code text, p_token text, p_target uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players;
begin
  v_me := shateh__auth(p_code, p_token);
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يزيل لاعبًا'; end if;
  if p_target = v_me.id then raise exception 'للانسحاب استخدم زر الخروج'; end if;
  if not exists (select 1 from shateh_players
                  where id = p_target and room_code = v_me.room_code and active) then
    raise exception 'هذا اللاعب مو موجود في الغرفة';
  end if;
  perform shateh__player_left(v_me.room_code, p_target);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.shateh_leave(p_code text, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players;
begin
  v_me := shateh__auth(p_code, p_token);
  perform shateh__player_left(v_me.room_code, v_me.id);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.shateh_open_box(p_code text, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if v_room.phase <> 'box' then raise exception 'الصندوق يفتح بعد آخر جولة'; end if;
  if not v_me.active then raise exception 'أنت خارج هذه المباراة'; end if;
  insert into shateh_box_opens(room_code, player_id)
    values (v_room.code, v_me.id) on conflict do nothing;
  perform shateh__maybe_advance(v_room.code);
  return jsonb_build_object('ok', true,
    'result', case when v_room.box_winner_id = v_me.id then v_room.box_value else 0 end);
end $$;

create or replace function public.shateh_close_box(p_code text, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يغلق الصناديق'; end if;
  if v_room.phase <> 'box' then raise exception 'الصناديق مو مفتوحة الحين'; end if;
  perform shateh__finalize_box(v_room.code);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.shateh_rematch(p_code text, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يبدأ مباراة جديدة'; end if;
  if v_room.phase not in ('final','ended') then
    raise exception 'المباراة الجديدة تبدأ بعد نهاية الحالية';
  end if;
  delete from shateh_answers where room_code = v_room.code;
  delete from shateh_votes where room_code = v_room.code;
  delete from shateh_box_opens where room_code = v_room.code;
  update shateh_players set score = 0 where room_code = v_room.code;
  -- ملاحظة: used لا تُصفّر، حتى لا تتكرر الأسئلة في نفس الجلسة عند إعادة المباراة
  update shateh_rooms
     set phase = 'lobby', round_no = 0, odd_id = null, normal_q = null, odd_q = null,
         round_result = null, box_value = null, box_winner_id = null,
         box_applied = false, updated_at = now()
   where code = v_room.code;
  return jsonb_build_object('ok', true);
end $$;

-- الصلاحيات: الدوال الداخلية ممنوعة من المتصفح، ودوال RPC مسموحة للمفتاح العام
revoke all on function public.shateh__auth(text,text) from public, anon, authenticated;
revoke all on function public.shateh__reveal(text) from public, anon, authenticated;
revoke all on function public.shateh__finalize_box(text) from public, anon, authenticated;
revoke all on function public.shateh__maybe_advance(text) from public, anon, authenticated;
revoke all on function public.shateh__player_left(text,uuid) from public, anon, authenticated;

grant execute on function public.shateh_create_room(text,text,text,text,int,boolean) to anon, authenticated;
grant execute on function public.shateh_join_room(text,text,text,text) to anon, authenticated;
grant execute on function public.shateh_state(text,text) to anon, authenticated;
grant execute on function public.shateh_update_settings(text,text,text,int,boolean) to anon, authenticated;
grant execute on function public.shateh_start_round(text,text,text,text,text,boolean,text) to anon, authenticated;
grant execute on function public.shateh_answer(text,text,text) to anon, authenticated;
grant execute on function public.shateh_to_vote(text,text) to anon, authenticated;
grant execute on function public.shateh_vote(text,text,uuid) to anon, authenticated;
grant execute on function public.shateh_skip_player(text,text,uuid) to anon, authenticated;
grant execute on function public.shateh_remove_player(text,text,uuid) to anon, authenticated;
grant execute on function public.shateh_leave(text,text) to anon, authenticated;
grant execute on function public.shateh_open_box(text,text) to anon, authenticated;
grant execute on function public.shateh_close_box(text,text) to anon, authenticated;
grant execute on function public.shateh_rematch(text,text) to anon, authenticated;
