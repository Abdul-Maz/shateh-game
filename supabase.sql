-- «السؤال الشاطح» — نسخة خارجية مستقلة
-- الصق هذا الملف كاملًا في Supabase ← SQL Editor ← Run (مرة واحدة)
-- الجداول مسبوقة بـ shateh_ حتى لا تتعارض مع جداول «أصدقاء المخبأ» في نفس المشروع.
-- الأمان: لا وصول مباشر للجداول من المتصفح (RLS بلا سياسات + سحب الصلاحيات).
-- كل العمليات عبر دوال RPC بـ security definer تتحقق من رمز اللاعب السري (token)،
-- فلا يتسرب سؤال الشاطح ولا هويته قبل الكشف حتى لو فُحصت طلبات الشبكة.
-- بنك الأسئلة خادمي (shateh_questions): الخادم يقترن سؤالين عشوائيًا من نفس
-- المجموعة الموضوعية ويسند الدورين عشوائيًا؛ المضيف لا يعرف السؤالين، وكل عميل
-- يستلم سؤاله فقط. ترتيب عرض الإجابات عشوائي سري مخزّن لكل جولة
-- (shateh_answer_order) لا يُشتق من أي مدخلات علنية.
-- التصويت على الإجابة لا على الاسم: كل إجابة لها مفتاح غامض (answer_key)
-- يولّده الخادم ويربطه بصاحبها داخليًا فقط؛ العميل يصوّت بالمفتاح ولا يعرف
-- صاحب أي إجابة قبل الكشف، وترتيب الإجابات ثابت لكل مصوّت ومختلف بينهم.
-- هذا الملف قابل لإعادة التشغيل (idempotent) ومتوافق مع التثبيت الحالي:
-- شغّله أولًا ثم انشر index.html الجديد؛ العميل القديم يبقى يعمل مؤقتًا
-- عبر نسخة توافق من shateh_start_round تتجاهل الأسئلة المرسلة منه.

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

-- بنك الأسئلة الخادمي: مجموعات موضوعية، الاقتران والدور عشوائيان خادميًا
create table if not exists public.shateh_questions (
  id text primary key,
  category text not null check (category in ('daily','food','travel','memories')),
  group_no int not null,
  pair_no int not null,
  question text not null
);
create index if not exists shateh_questions_cat_group_idx
  on public.shateh_questions(category, group_no);

-- ترتيب عرض الإجابات: مفتاح عشوائي سري لكل لاعب في كل جولة، يولّده الخادم
-- ولا يُرسل للعميل أبدًا، فلا يمكن اشتقاق صاحب إجابة من ترتيبها قبل الكشف
create table if not exists public.shateh_answer_order (
  room_code text not null references public.shateh_rooms(code) on delete cascade,
  round_no int not null,
  player_id uuid not null,
  sort_key double precision not null,
  answer_key uuid not null default gen_random_uuid(),
  primary key (room_code, round_no, player_id)
);
-- ترحيل قاعدة قائمة: مفتاح غامض لكل إجابة (التصويت على الإجابة لا الاسم)
alter table public.shateh_answer_order
  add column if not exists answer_key uuid not null default gen_random_uuid();
create unique index if not exists shateh_answer_order_key_idx
  on public.shateh_answer_order(answer_key);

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

-- ترحيل مفاتيح الأسئلة المستخدمة القديمة "cat:idx" إلى مفاتيح أسئلة "cat:idx:side"
update public.shateh_rooms r
   set used = coalesce((
     select jsonb_agg(y) from (
       select x || ':0' as y from jsonb_array_elements_text(r.used) x
        where x ~ '^(daily|food|travel|memories):[0-9]+$'
       union all
       select x || ':1' from jsonb_array_elements_text(r.used) x
        where x ~ '^(daily|food|travel|memories):[0-9]+$'
       union all
       select x from jsonb_array_elements_text(r.used) x
        where x !~ '^(daily|food|travel|memories):[0-9]+$'
     ) t), '[]'::jsonb)
 where exists (select 1 from jsonb_array_elements_text(r.used) x
                where x ~ '^(daily|food|travel|memories):[0-9]+$');

alter table public.shateh_rooms enable row level security;
alter table public.shateh_players enable row level security;
alter table public.shateh_answers enable row level security;
alter table public.shateh_votes enable row level security;
alter table public.shateh_box_opens enable row level security;
alter table public.shateh_questions enable row level security;
alter table public.shateh_answer_order enable row level security;

revoke all on public.shateh_rooms, public.shateh_players, public.shateh_answers,
  public.shateh_votes, public.shateh_box_opens, public.shateh_questions,
  public.shateh_answer_order from anon, authenticated, public;

-- بذرة بنك الأسئلة (٢٠٨ أسئلة): إعادة التشغيل تحدّث النصوص دون حذف بيانات الغرف
insert into public.shateh_questions(id, category, group_no, pair_no, question) values
  ('daily:0:0', 'daily', 0, 0, 'وش أول شي تسويه إذا صحيت من النوم؟'),
  ('daily:0:1', 'daily', 0, 0, 'وش آخر شي تسويه قبل ما تنام؟'),
  ('daily:7:0', 'daily', 0, 7, 'كم ساعة تنام بالليل عادة؟'),
  ('daily:7:1', 'daily', 0, 7, 'كم ساعة تقضيها على جوالك باليوم؟'),
  ('daily:17:0', 'daily', 0, 17, 'إذا صحيت بدري عن موعدك وش تسوي؟'),
  ('daily:17:1', 'daily', 0, 17, 'إذا نمت عن موعدك وش تسوي؟'),
  ('daily:21:0', 'daily', 0, 21, 'كم منبه تحط عشان تصحى؟'),
  ('daily:21:1', 'daily', 0, 21, 'كم مرة تأجل المنبه عادة؟'),
  ('daily:2:0', 'daily', 1, 2, 'وش تسوي إذا علّق جوالك؟'),
  ('daily:2:1', 'daily', 1, 2, 'وش تسوي إذا خلص شحن جوالك؟'),
  ('daily:4:0', 'daily', 1, 4, 'وش أكثر تطبيق تفتحه بجوالك؟'),
  ('daily:4:1', 'daily', 1, 4, 'وش آخر تطبيق فتحته بجوالك؟'),
  ('daily:10:0', 'daily', 1, 10, 'وش تسوي إذا جاك اتصال من رقم غريب؟'),
  ('daily:10:1', 'daily', 1, 10, 'وش تسوي إذا جاك اتصال وأنت مشغول؟'),
  ('daily:13:0', 'daily', 1, 13, 'إذا انقطعت الكهرباء بالبيت وش تسوي؟'),
  ('daily:13:1', 'daily', 1, 13, 'إذا انقطع النت بالبيت وش تسوي؟'),
  ('daily:22:0', 'daily', 1, 22, 'وش أول شي تفتحه إذا مسكت جوالك؟'),
  ('daily:22:1', 'daily', 1, 22, 'وش آخر شي تشيّك عليه بجوالك قبل تنام؟'),
  ('daily:8:0', 'daily', 2, 8, 'وش أول شي تشيّك عليه إذا ركبت سيارتك؟'),
  ('daily:8:1', 'daily', 2, 8, 'وش أول شي تسويه إذا وصلت وجهتك؟'),
  ('daily:11:0', 'daily', 2, 11, 'متى آخر مرة غسلت سيارتك؟'),
  ('daily:11:1', 'daily', 2, 11, 'متى آخر مرة سوّيت صيانة لسيارتك؟'),
  ('daily:25:0', 'daily', 2, 25, 'إذا تعطلت سيارتك بالطريق وش أول خطوة؟'),
  ('daily:25:1', 'daily', 2, 25, 'إذا بنشر كفر سيارتك وش أول خطوة؟'),
  ('daily:3:0', 'daily', 3, 3, 'متى تطلع من البيت للدوام عادة؟'),
  ('daily:3:1', 'daily', 3, 3, 'متى ترجع البيت من الدوام عادة؟'),
  ('daily:5:0', 'daily', 3, 5, 'إذا تأخر عليك أحد بالموعد وش تسوي؟'),
  ('daily:5:1', 'daily', 3, 5, 'إذا تأخرت أنت على موعد وش تقول؟'),
  ('daily:12:0', 'daily', 3, 12, 'وش أكثر شي يزعجك بالزحمة؟'),
  ('daily:12:1', 'daily', 3, 12, 'وش أكثر شي يزعجك بالدوام؟'),
  ('daily:9:0', 'daily', 4, 9, 'إذا نسيت مفتاحك برا البيت وش تسوي؟'),
  ('daily:9:1', 'daily', 4, 9, 'إذا نسيت جوالك بالبيت وش تسوي؟'),
  ('daily:18:0', 'daily', 4, 18, 'وش أكثر غرض تضيّعه دايمًا؟'),
  ('daily:18:1', 'daily', 4, 18, 'وش أكثر غرض تنساه إذا سافرت؟'),
  ('daily:24:0', 'daily', 4, 24, 'وش أكثر شي تنساه إذا طلعت من البيت؟'),
  ('daily:24:1', 'daily', 4, 24, 'وش أكثر شي ترجع للبيت عشانه؟'),
  ('daily:1:0', 'daily', 5, 1, 'كم مرة تشرب قهوة باليوم؟'),
  ('daily:1:1', 'daily', 5, 1, 'كم مرة تشرب شاهي باليوم؟'),
  ('daily:6:0', 'daily', 5, 6, 'وش تلبس عادة إذا طلعت مشوار سريع؟'),
  ('daily:6:1', 'daily', 5, 6, 'وش تلبس عادة إذا رحت عزيمة؟'),
  ('daily:14:0', 'daily', 5, 14, 'وش تشتري عادة من البقالة إذا مريتها؟'),
  ('daily:14:1', 'daily', 5, 14, 'وش تشتري عادة من الصيدلية إذا مريتها؟'),
  ('daily:19:0', 'daily', 5, 19, 'متى تشرب أول قهوة بيومك؟'),
  ('daily:19:1', 'daily', 5, 19, 'متى تشرب آخر قهوة بيومك؟'),
  ('daily:23:0', 'daily', 5, 23, 'إذا جاك ضيف فجأة وش تقدم له؟'),
  ('daily:23:1', 'daily', 5, 23, 'إذا رحت ضيف عند أحد وش تاخذ معك؟'),
  ('daily:15:0', 'daily', 6, 15, 'كم مرة تتمرن بالأسبوع؟'),
  ('daily:15:1', 'daily', 6, 15, 'كم مرة تطلع تتمشى بالأسبوع؟'),
  ('daily:16:0', 'daily', 6, 16, 'وش تسوي بأول يوم إجازة؟'),
  ('daily:16:1', 'daily', 6, 16, 'وش تسوي بآخر يوم إجازة؟'),
  ('daily:20:0', 'daily', 6, 20, 'وش تسوي إذا ملّيت بالبيت؟'),
  ('daily:20:1', 'daily', 6, 20, 'وش تسوي إذا ملّيت بالدوام؟')
on conflict (id) do update set category=excluded.category, group_no=excluded.group_no, pair_no=excluded.pair_no, question=excluded.question;

insert into public.shateh_questions(id, category, group_no, pair_no, question) values
  ('food:0:0', 'food', 0, 0, 'وش فطورك المفضل؟'),
  ('food:0:1', 'food', 0, 0, 'وش عشاك المفضل؟'),
  ('food:6:0', 'food', 0, 6, 'وش الحلى اللي ما تقاومه؟'),
  ('food:6:1', 'food', 0, 6, 'وش الأكلة المالحة اللي ما تقاومها؟'),
  ('food:8:0', 'food', 0, 8, 'وش تاكل إذا جعت نص الليل؟'),
  ('food:8:1', 'food', 0, 8, 'وش تاكل إذا صحيت جوعان؟'),
  ('food:15:0', 'food', 0, 15, 'وش أحلى فاكهة عندك؟'),
  ('food:15:1', 'food', 0, 15, 'وش أحلى خضار عندك؟'),
  ('food:18:0', 'food', 0, 18, 'وش أكلة طفولتك المفضلة؟'),
  ('food:18:1', 'food', 0, 18, 'وش حلى طفولتك المفضل؟'),
  ('food:4:0', 'food', 1, 4, 'وش مشروبك المفضل مع الكبسة؟'),
  ('food:4:1', 'food', 1, 4, 'وش مشروبك المفضل مع الشاورما؟'),
  ('food:12:0', 'food', 1, 12, 'إذا رحت كوفي وش تطلب عادة؟'),
  ('food:12:1', 'food', 1, 12, 'إذا رحت محل عصير وش تطلب عادة؟'),
  ('food:20:0', 'food', 1, 20, 'وش مشروبك إذا كنت تعبان؟'),
  ('food:20:1', 'food', 1, 20, 'وش مشروبك إذا كنت مبسوط؟'),
  ('food:25:0', 'food', 1, 25, 'تحب القهوة العربية ولا المختصة؟ وش طلبك؟'),
  ('food:25:1', 'food', 1, 25, 'تحب الشاهي الأحمر ولا الأخضر؟ وش طلبك؟'),
  ('food:1:0', 'food', 2, 1, 'كم ملعقة سكر تحط بالشاهي؟'),
  ('food:1:1', 'food', 2, 1, 'كم ملعقة سكر تحط بالقهوة؟'),
  ('food:9:0', 'food', 2, 9, 'كم تحب الشطة بأكلك من ١٠؟'),
  ('food:9:1', 'food', 2, 9, 'كم تحب الحلى بعد الأكل من ١٠؟'),
  ('food:14:0', 'food', 2, 14, 'كم كوب ماء تشرب باليوم؟'),
  ('food:14:1', 'food', 2, 14, 'كم كوب قهوة تشرب باليوم؟'),
  ('food:21:0', 'food', 2, 21, 'كم مرة تاكل تمر باليوم؟'),
  ('food:21:1', 'food', 2, 21, 'كم حبة تمر تاكل مع القهوة؟'),
  ('food:2:0', 'food', 3, 2, 'وش أحلى أكلة تسويها أمك؟'),
  ('food:2:1', 'food', 3, 2, 'وش أحلى أكلة تعرف تسويها أنت؟'),
  ('food:11:0', 'food', 3, 11, 'وش أكلة تتمنى تتعلم طبخها؟'),
  ('food:11:1', 'food', 3, 11, 'وش أكلة تتمنى ما تاكلها أبدًا؟'),
  ('food:13:0', 'food', 3, 13, 'وش مكون ما تستغني عنه بالمطبخ؟'),
  ('food:13:1', 'food', 3, 13, 'وش بهار ما تستغني عنه بالطبخ؟'),
  ('food:23:0', 'food', 3, 23, 'إذا طبخت بيض وش تسوي معه؟'),
  ('food:23:1', 'food', 3, 23, 'إذا طبخت فول وش تسوي معه؟'),
  ('food:3:0', 'food', 4, 3, 'إذا طلبت برجر وش تطلب معه؟'),
  ('food:3:1', 'food', 4, 3, 'إذا طلبت بيتزا وش تطلب معها؟'),
  ('food:5:0', 'food', 4, 5, 'كم مرة تاكل من مطعم بالأسبوع؟'),
  ('food:5:1', 'food', 4, 5, 'كم مرة تطبخ بالبيت بالأسبوع؟'),
  ('food:7:0', 'food', 4, 7, 'إذا عزمت الشلة وش تطلب لهم؟'),
  ('food:7:1', 'food', 4, 7, 'إذا عزمت أهلك وش تطبخ لهم؟'),
  ('food:10:0', 'food', 4, 10, 'وش أول شي تاكله بالبوفيه المفتوح؟'),
  ('food:10:1', 'food', 4, 10, 'وش آخر شي تاكله بالبوفيه المفتوح؟'),
  ('food:22:0', 'food', 4, 22, 'وش أحلى مطعم جربته مؤخرًا؟'),
  ('food:22:1', 'food', 4, 22, 'وش أسوأ مطعم جربته مؤخرًا؟'),
  ('food:24:0', 'food', 4, 24, 'وش الأكلة اللي تطلبها إذا ما عرفت وش تاكل؟'),
  ('food:24:1', 'food', 4, 24, 'وش الأكلة اللي تطبخها إذا ما عرفت وش تطبخ؟'),
  ('food:16:0', 'food', 5, 16, 'إذا سويت شوي بالكشتة وش أول شي تشويه؟'),
  ('food:16:1', 'food', 5, 16, 'إذا سويت فطور بالكشتة وش أول شي تسويه؟'),
  ('food:17:0', 'food', 5, 17, 'تفضل كبسة لحم ولا دجاج؟ وليش باختصار'),
  ('food:17:1', 'food', 5, 17, 'تفضل مندي لحم ولا دجاج؟ وليش باختصار'),
  ('food:19:0', 'food', 5, 19, 'إذا دخلت سوبرماركت جوعان وش تشتري؟'),
  ('food:19:1', 'food', 5, 19, 'إذا دخلت مخبز وش أول شي تاخذه؟')
on conflict (id) do update set category=excluded.category, group_no=excluded.group_no, pair_no=excluded.pair_no, question=excluded.question;

insert into public.shateh_questions(id, category, group_no, pair_no, question) values
  ('travel:0:0', 'travel', 0, 0, 'وش أول مدينة ودك تزورها؟'),
  ('travel:0:1', 'travel', 0, 0, 'وش آخر مدينة زرتها؟'),
  ('travel:6:0', 'travel', 0, 6, 'وش أجمل مكان زرته بحياتك؟'),
  ('travel:6:1', 'travel', 0, 6, 'وش مكان ودك ترجع له مرة ثانية؟'),
  ('travel:13:0', 'travel', 0, 13, 'وش وجهة أحلامك اللي ما رحت لها؟'),
  ('travel:13:1', 'travel', 0, 13, 'وش وجهة رحت لها وما عاد تكررها؟'),
  ('travel:17:0', 'travel', 0, 17, 'إذا رحت الطائف وش تسوي؟'),
  ('travel:17:1', 'travel', 0, 17, 'إذا رحت أبها وش تسوي؟'),
  ('travel:21:0', 'travel', 0, 21, 'إذا معك يوم واحد بدبي وش تسوي؟'),
  ('travel:21:1', 'travel', 0, 21, 'إذا معك يوم واحد بالرياض وش تسوي؟'),
  ('travel:1:0', 'travel', 1, 1, 'كم يوم تكفيك الإجازة عادة؟'),
  ('travel:1:1', 'travel', 1, 1, 'كم يوم أطول إجازة أخذتها؟'),
  ('travel:7:0', 'travel', 1, 7, 'كم ساعة أطول رحلة طيران ركبتها؟'),
  ('travel:7:1', 'travel', 1, 7, 'كم ساعة أطول مشوار سيارة سقته؟'),
  ('travel:15:0', 'travel', 1, 15, 'كم مرة سافرت برا المملكة؟'),
  ('travel:15:1', 'travel', 1, 15, 'كم مرة سافرت داخل المملكة سياحة؟'),
  ('travel:22:0', 'travel', 1, 22, 'كم صورة تصور بالسفرة عادة؟'),
  ('travel:22:1', 'travel', 1, 22, 'كم مرة تنشر صور سفرتك؟'),
  ('travel:2:0', 'travel', 2, 2, 'وش أول شي تسويه إذا وصلت فندقك؟'),
  ('travel:2:1', 'travel', 2, 2, 'وش آخر شي تسويه قبل تطلع من الفندق؟'),
  ('travel:4:0', 'travel', 2, 4, 'وش أهم شي تحطه بشنطتك؟'),
  ('travel:4:1', 'travel', 2, 4, 'وش شي دايمًا تنساه بشنطتك؟'),
  ('travel:10:0', 'travel', 2, 10, 'تفضل الفندق ولا الشقة إذا سافرت؟'),
  ('travel:10:1', 'travel', 2, 10, 'تفضل تسكن وسط المدينة ولا على البحر؟'),
  ('travel:12:0', 'travel', 2, 12, 'متى تحجز تذاكرك عادة قبل السفر؟'),
  ('travel:12:1', 'travel', 2, 12, 'متى تحزم شنطتك عادة قبل السفر؟'),
  ('travel:3:0', 'travel', 3, 3, 'تفضل تسافر بالطيارة ولا السيارة؟ وليش'),
  ('travel:3:1', 'travel', 3, 3, 'تفضل تسافر لحالك ولا مع الشلة؟ وليش'),
  ('travel:16:0', 'travel', 3, 16, 'وش نشاط تحبه بالسفر أكثر شي؟'),
  ('travel:16:1', 'travel', 3, 16, 'وش نشاط تتجنبه بالسفر؟'),
  ('travel:19:0', 'travel', 3, 19, 'تفضل السفر بالشتاء ولا الصيف؟ وليش'),
  ('travel:19:1', 'travel', 3, 19, 'تفضل السفر بالإجازات ولا أيام الدوام؟ وليش'),
  ('travel:23:0', 'travel', 3, 23, 'وش وسيلة تنقلك المفضلة داخل مدينة غريبة؟'),
  ('travel:23:1', 'travel', 3, 23, 'وش وسيلة تنقلك المفضلة داخل مدينتك؟'),
  ('travel:24:0', 'travel', 3, 24, 'إذا سافرت مع الشلة من اللي يسوق عادة؟'),
  ('travel:24:1', 'travel', 3, 24, 'إذا سافرت مع الشلة من اللي يخطط عادة؟'),
  ('travel:5:0', 'travel', 4, 5, 'إذا رحت البحر وش أول نشاط تسويه؟'),
  ('travel:5:1', 'travel', 4, 5, 'إذا رحت البر وش أول نشاط تسويه؟'),
  ('travel:8:0', 'travel', 4, 8, 'وش تشتري هدايا إذا سافرت؟'),
  ('travel:8:1', 'travel', 4, 8, 'وش تشتري لنفسك إذا سافرت؟'),
  ('travel:11:0', 'travel', 4, 11, 'وش أول أكلة تجربها إذا سافرت بلد جديد؟'),
  ('travel:11:1', 'travel', 4, 11, 'وش أول مكان تزوره إذا سافرت بلد جديد؟'),
  ('travel:18:0', 'travel', 4, 18, 'وش تاخذ معك إذا رحت كشتة برية؟'),
  ('travel:18:1', 'travel', 4, 18, 'وش تاخذ معك إذا رحت طلعة بحر؟'),
  ('travel:9:0', 'travel', 5, 9, 'إذا ضيعت الطريق بمدينة غريبة وش تسوي؟'),
  ('travel:9:1', 'travel', 5, 9, 'إذا ضيعت جوالك بمدينة غريبة وش تسوي؟'),
  ('travel:14:0', 'travel', 5, 14, 'إذا تأخرت طيارتك وش تسوي بالمطار؟'),
  ('travel:14:1', 'travel', 5, 14, 'إذا وصلت المطار بدري وش تسوي؟'),
  ('travel:20:0', 'travel', 5, 20, 'وش أغرب شي شفته بسفرة؟'),
  ('travel:20:1', 'travel', 5, 20, 'وش أضحك موقف صار لك بسفرة؟'),
  ('travel:25:0', 'travel', 5, 25, 'وش ذكرى سفر ما تنساها؟'),
  ('travel:25:1', 'travel', 5, 25, 'وش سفرة تتمنى تعيدها مثل ما هي؟')
on conflict (id) do update set category=excluded.category, group_no=excluded.group_no, pair_no=excluded.pair_no, question=excluded.question;

insert into public.shateh_questions(id, category, group_no, pair_no, question) values
  ('memories:1:0', 'memories', 0, 1, 'من كان أقرب صديق لك بالمدرسة؟'),
  ('memories:1:1', 'memories', 0, 1, 'من كان معلمك المفضل بالمدرسة؟'),
  ('memories:5:0', 'memories', 0, 5, 'وش مادة كنت تحبها بالمدرسة؟'),
  ('memories:5:1', 'memories', 0, 5, 'وش مادة كنت تكرهها بالمدرسة؟'),
  ('memories:7:0', 'memories', 0, 7, 'من علمك السواقة؟'),
  ('memories:7:1', 'memories', 0, 7, 'من علمك السباحة؟'),
  ('memories:16:0', 'memories', 0, 16, 'من كان يوصلك للمدرسة زمان؟'),
  ('memories:16:1', 'memories', 0, 16, 'من كان يذاكر لك زمان؟'),
  ('memories:21:0', 'memories', 0, 21, 'من أكثر شخص أثر فيك وأنت صغير؟'),
  ('memories:21:1', 'memories', 0, 21, 'من أكثر شخص تعلمت منه بالحياة؟'),
  ('memories:11:0', 'memories', 1, 11, 'متى آخر مرة شفت صديق طفولة؟'),
  ('memories:11:1', 'memories', 1, 11, 'متى آخر مرة زرت مدرستك القديمة؟'),
  ('memories:14:0', 'memories', 1, 14, 'كم كان مصروفك بالمدرسة؟'),
  ('memories:14:1', 'memories', 1, 14, 'كم كنت تجمع من العيدية عادة؟'),
  ('memories:20:0', 'memories', 1, 20, 'وش أكلة كنت تشتريها من مقصف المدرسة؟'),
  ('memories:20:1', 'memories', 1, 20, 'وش مشروب كنت تشتريه من مقصف المدرسة؟'),
  ('memories:24:0', 'memories', 1, 24, 'وش موقف محرج بالمدرسة ما تنساه؟'),
  ('memories:24:1', 'memories', 1, 24, 'وش موقف مضحك بالدوام ما تنساه؟'),
  ('memories:0:0', 'memories', 2, 0, 'وش لعبتك المفضلة وأنت صغير؟'),
  ('memories:0:1', 'memories', 2, 0, 'وش كرتونك المفضل وأنت صغير؟'),
  ('memories:10:0', 'memories', 2, 10, 'وش لعبة الحارة اللي كنتوا تلعبونها؟'),
  ('memories:10:1', 'memories', 2, 10, 'وش مكان تجمعكم بالحارة زمان؟'),
  ('memories:17:0', 'memories', 2, 17, 'وش شي كنت تخاف منه وأنت صغير؟'),
  ('memories:17:1', 'memories', 2, 17, 'وش شي كنت تحبه وأنت صغير والحين لا؟'),
  ('memories:19:0', 'memories', 2, 19, 'وش اسم أول فريق لعبت معه بالحارة؟'),
  ('memories:19:1', 'memories', 2, 19, 'وش مركزك إذا لعبت كورة بالحارة؟'),
  ('memories:2:0', 'memories', 3, 2, 'وش أول جوال امتلكته؟'),
  ('memories:2:1', 'memories', 3, 2, 'وش أول سيارة سقتها؟'),
  ('memories:4:0', 'memories', 3, 4, 'كم كان عمرك أول مرة سافرت؟'),
  ('memories:4:1', 'memories', 3, 4, 'كم كان عمرك أول مرة سقت سيارة؟'),
  ('memories:6:0', 'memories', 3, 6, 'وش أول وظيفة اشتغلتها؟'),
  ('memories:6:1', 'memories', 3, 6, 'أول راتب استلمته كم كان تقريبًا؟'),
  ('memories:18:0', 'memories', 3, 18, 'أول مرة ركبت طيارة وين رحت؟'),
  ('memories:18:1', 'memories', 3, 18, 'أول مرة رحت البحر وين كان؟'),
  ('memories:23:0', 'memories', 3, 23, 'كم عمرك يوم تعلمت ركوب الدراجة؟'),
  ('memories:23:1', 'memories', 3, 23, 'كم عمرك يوم تعلمت السباحة؟'),
  ('memories:3:0', 'memories', 4, 3, 'وش أكلة كانت تسويها جدتك وما تنساها؟'),
  ('memories:3:1', 'memories', 4, 3, 'وش ريحة تذكرك ببيت جدك؟'),
  ('memories:8:0', 'memories', 4, 8, 'وش أقدم ذكرى تتذكرها؟'),
  ('memories:8:1', 'memories', 4, 8, 'وش ذكرى تتمنى ترجع تعيشها؟'),
  ('memories:22:0', 'memories', 4, 22, 'وش صورة قديمة عندك تتمنى ترجع لها؟'),
  ('memories:22:1', 'memories', 4, 22, 'وش مكان قديم تتمنى يرجع مثل ما كان؟'),
  ('memories:25:0', 'memories', 4, 25, 'وش شي من زمان تتمنى يرجع؟'),
  ('memories:25:1', 'memories', 4, 25, 'وش شي من اليوم تتمنى كان موجود زمان؟'),
  ('memories:9:0', 'memories', 5, 9, 'وش كنت تتمنى تصير إذا كبرت؟'),
  ('memories:9:1', 'memories', 5, 9, 'وش صرت فعليًا إذا كبرت؟'),
  ('memories:12:0', 'memories', 5, 12, 'وش هدية ما تنساها من صغرك؟'),
  ('memories:12:1', 'memories', 5, 12, 'وش هدية ودك تجيك الحين؟'),
  ('memories:13:0', 'memories', 5, 13, 'وش أول فيلم شفته بالسينما؟'),
  ('memories:13:1', 'memories', 5, 13, 'وش أول مباراة حضرتها بالملعب؟'),
  ('memories:15:0', 'memories', 5, 15, 'وش أغنية تذكرك بأيام المدرسة؟'),
  ('memories:15:1', 'memories', 5, 15, 'وش أغنية تذكرك بسفرة معينة؟')
on conflict (id) do update set category=excluded.category, group_no=excluded.group_no, pair_no=excluded.pair_no, question=excluded.question;

-- ===== دوال داخلية (لا تُستدعى من المتصفح مباشرة) =====

-- غرفة بلا مضيف صالح (انسحب/أُزيل/بيانات قديمة): ترقية أقدم لاعب نشط مضيفًا.
-- العائد للغرفة يُرقّى إذا كان هو أقدم نشط. القفل على صف الغرفة يمنع سباقات الترقية.
create or replace function public.shateh__ensure_host(p_code text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare v_room shateh_rooms; v_host uuid;
begin
  select host_id into v_host from shateh_rooms where code = p_code;
  if v_host is not null and exists (
       select 1 from shateh_players
        where id = v_host and room_code = p_code and active and is_host) then
    return v_host;
  end if;
  select * into v_room from shateh_rooms where code = p_code for update;
  if not found then return null; end if;
  if v_room.host_id is not null and exists (
       select 1 from shateh_players
        where id = v_room.host_id and room_code = p_code and active) then
    update shateh_players set is_host = (id = v_room.host_id)
     where room_code = p_code and is_host is distinct from (id = v_room.host_id);
    return v_room.host_id;
  end if;
  select id into v_host from shateh_players
   where room_code = p_code and active order by created_at, id limit 1;
  update shateh_players set is_host = false
   where room_code = p_code and is_host and id is distinct from v_host;
  if v_host is not null then
    update shateh_players set is_host = true where id = v_host;
  end if;
  update shateh_rooms set host_id = v_host, updated_at = now() where code = p_code;
  return v_host;
end $$;

-- توليد ترتيب الإجابات السري للجولة إن لم يوجد (يشمل غرفًا بدأت قبل هذا الترحيل)
create or replace function public.shateh__assign_answer_order(p_code text, p_round int)
returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into shateh_answer_order(room_code, round_no, player_id, sort_key, answer_key)
  select p_code, p_round, p.id, random(), gen_random_uuid() from shateh_players p
   where p.room_code = p_code and p.active
   order by p.id
  on conflict (room_code, round_no, player_id) do nothing;
  insert into shateh_answer_order(room_code, round_no, player_id, sort_key, answer_key)
  select a.room_code, a.round_no, a.player_id, random(), gen_random_uuid() from shateh_answers a
   where a.room_code = p_code and a.round_no = p_round
   order by a.player_id
  on conflict (room_code, round_no, player_id) do nothing;
end $$;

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
  perform shateh__ensure_host(v_player.room_code);
  select * into v_player from shateh_players where id = v_player.id;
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
  v_odd_active boolean;
  r record;
begin
  select * into v_room from shateh_rooms where code = p_code for update;
  if v_room.phase <> 'vote' then return; end if;

  select exists (select 1 from shateh_players
                  where id = v_room.odd_id and room_code = p_code and active)
    into v_odd_active;

  -- أصوات المنسحبين لا تُحسب، ولا تُحسب أصوات على لاعب منسحب
  for r in
    select v.target_id, count(*)::int as c from shateh_votes v
      join shateh_players voter on voter.id = v.voter_id and voter.active
      join shateh_players target on target.id = v.target_id and target.active
     where v.room_code = p_code and v.round_no = v_room.round_no and v.target_id is not null
     group by v.target_id
  loop
    v_counts := v_counts || jsonb_build_object(r.target_id::text, r.c);
    if r.target_id = v_room.odd_id then v_odd_votes := r.c;
    else v_max_other := greatest(v_max_other, r.c); end if;
  end loop;

  -- قاعدة صارمة (قرار عبدالله): الشاطح ينكشف فقط إذا أخذ أعلى الأصوات منفردًا.
  -- التعادل على القمة أو عدم تصدّره = فلت وأخذ نقطة.
  v_caught := v_odd_votes > v_max_other and v_odd_votes > 0;

  for r in
    select v.voter_id from shateh_votes v
      join shateh_players voter on voter.id = v.voter_id and voter.active
     where v.room_code = p_code and v.round_no = v_room.round_no
       and v.target_id = v_room.odd_id and v_odd_active
  loop
    update shateh_players set score = score + 1 where id = r.voter_id;
    v_gained := v_gained || jsonb_build_object(r.voter_id::text, 1);
  end loop;

  if not v_caught and v_odd_active then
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
declare v_room shateh_rooms; v_award boolean := false;
begin
  select * into v_room from shateh_rooms where code = p_code for update;
  if v_room.phase <> 'box' or v_room.box_applied then return; end if;
  -- الفائز المنسحب قبل فتح صندوقه لا يأخذ النقاط؛ من فتح صندوقه ورأى نتيجته
  -- ثم انسحب تبقى نقطته كما وُعد. عند الإلغاء يُصفّر الفائز فلا يُعرض اسمًا بلا نقاط.
  if v_room.box_winner_id is not null and v_room.box_value is not null then
    select exists (
      select 1 from shateh_players p
       where p.id = v_room.box_winner_id
         and (p.active or exists (select 1 from shateh_box_opens b
                                   where b.room_code = p_code and b.player_id = p.id)))
      into v_award;
  end if;
  if v_award then
    update shateh_players set score = score + v_room.box_value
     where id = v_room.box_winner_id;
  end if;
  update shateh_rooms
     set phase = 'final', box_applied = true,
         box_winner_id = case when v_award then box_winner_id else null end,
         updated_at = now()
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
declare v_room shateh_rooms; v_active int; v_new_winner uuid;
begin
  -- قفل الغرفة أولًا: ترتيب أقفال موحّد مع الانضمام يمنع الجمود (deadlock)
  select * into v_room from shateh_rooms where code = p_code for update;
  update shateh_players set active = false, is_host = false where id = p_player_id;
  perform shateh__ensure_host(p_code);
  select * into v_room from shateh_rooms where code = p_code;

  select count(*) into v_active from shateh_players
   where room_code = p_code and active;

  -- أقل من ٣ نشطين في أي مرحلة لعب (ومنها الكشف) = إنهاء لطيف بدل تعليق
  if v_active < 3 and v_room.phase in ('answer','discuss','vote','reveal','restart','box') then
    update shateh_rooms set phase = 'ended', updated_at = now() where code = p_code;
    return;
  end if;

  if v_room.odd_id = p_player_id and v_room.phase in ('answer','discuss','vote') then
    delete from shateh_answers where room_code = p_code and round_no = v_room.round_no;
    delete from shateh_votes where room_code = p_code and round_no = v_room.round_no;
    delete from shateh_answer_order where room_code = p_code and round_no = v_room.round_no;
    update shateh_rooms set phase = 'restart', updated_at = now() where code = p_code;
    return;
  end if;

  -- فائز الصندوق انسحب قبل الفتح: إعادة اختيار من النشطين الذين لم يفتحوا بعد؛
  -- إن كان كل الباقين فتحوا ورأوا صفرًا، تُلغى الجائزة بدل منحها للمنسحب
  -- أو قلب نتيجة من رأى صندوقه.
  if v_room.phase = 'box' and v_room.box_winner_id = p_player_id
     and not exists (select 1 from shateh_box_opens
                      where room_code = p_code and player_id = p_player_id) then
    select p.id into v_new_winner from shateh_players p
     where p.room_code = p_code and p.active
       and not exists (select 1 from shateh_box_opens b
                        where b.room_code = p_code and b.player_id = p.id)
     order by random() limit 1;
    if v_new_winner is null then
      update shateh_rooms set box_winner_id = null where code = p_code;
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
  -- قفل صف الغرفة يسرّي عمليات الانضمام المتزامنة فلا يتجاوز العدد ١٢ أبدًا
  select * into v_room from shateh_rooms where code = upper(trim(p_code)) for update;
  if not found then raise exception 'الغرفة غير موجودة، تأكد من الرمز'; end if;

  select * into v_player from shateh_players
   where room_code = v_room.code and join_key = p_join_key;
  if found then
    -- إعادة دخول لاعب غير نشط تخضع لحد السعة أيضًا
    if not v_player.active and v_room.phase in ('lobby','final','ended') then
      select count(*) into v_active from shateh_players
       where room_code = v_room.code and active;
      if v_active >= 12 then raise exception 'الغرفة ممتلئة (١٢ لاعبًا كحد أقصى)'; end if;
    end if;
    -- نفس الجهاز يعيد المحاولة/الدخول: نفس المقعد، بدون تكرار
    update shateh_players
       set token = p_token, name = left(trim(p_name), 20),
           active = case when v_room.phase in ('lobby','final','ended') then true else active end
     where id = v_player.id;
    perform shateh__ensure_host(v_room.code);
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
  perform shateh__ensure_host(v_room.code);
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

  if v_room.phase in ('discuss','vote','reveal','final','ended','box') then
    perform shateh__assign_answer_order(v_room.code, v_room.round_no);
  end if;

  if v_room.phase = 'discuss' then
    -- إجابات فقط بلا أصحاب، بترتيب عشوائي سري مخزّن خادميًا
    select coalesce(jsonb_agg(a.answer order by o.sort_key), '[]'::jsonb)
      into v_answers
      from shateh_answers a
      join shateh_players p on p.id = a.player_id and p.active
      join shateh_answer_order o
        on o.room_code = a.room_code and o.round_no = a.round_no and o.player_id = a.player_id
     where a.room_code = v_room.code and a.round_no = v_room.round_no
       and not a.skipped and length(trim(a.answer)) > 0;
  elsif v_room.phase = 'vote' then
    -- التصويت على الإجابة: مفتاح غامض + نص + علامة «إجابتك» لصاحبها فقط،
    -- بترتيب عشوائي ثابت لهذا المصوّت (مشتق من المفتاح السري وهويته خادميًا)
    -- ومختلف بين المصوّتين، ولا يُكشف صاحب أي إجابة أخرى قبل الكشف
    select coalesce(jsonb_agg(jsonb_build_object(
        'key', o.answer_key, 'text', a.answer, 'mine', a.player_id = v_me.id)
        order by md5(o.sort_key::text || ':' || v_me.id::text)), '[]'::jsonb)
      into v_answers
      from shateh_answers a
      join shateh_players p on p.id = a.player_id and p.active
      join shateh_answer_order o
        on o.room_code = a.room_code and o.round_no = a.round_no and o.player_id = a.player_id
     where a.room_code = v_room.code and a.round_no = v_room.round_no
       and not a.skipped and length(trim(a.answer)) > 0;
  elsif v_room.phase in ('reveal','final','ended','box') then
    select coalesce(jsonb_agg(jsonb_build_object(
        'player_id', p.id, 'name', p.name, 'answer', a.answer, 'skipped', a.skipped,
        'is_odd', p.id = v_room.odd_id,
        'vote_count', (select count(*)::int from shateh_votes v
                        join shateh_players voter on voter.id = v.voter_id and voter.active
                       where v.room_code = a.room_code and v.round_no = a.round_no
                         and v.target_id = a.player_id),
        'voters', coalesce((select jsonb_agg(voter.name order by voter.created_at)
                        from shateh_votes v
                        join shateh_players voter on voter.id = v.voter_id and voter.active
                       where v.room_code = a.room_code and v.round_no = a.round_no
                         and v.target_id = a.player_id), '[]'::jsonb))
        order by o.sort_key), '[]'::jsonb)
      into v_answers
      from shateh_answers a
      join shateh_players p on p.id = a.player_id
      join shateh_answer_order o
        on o.room_code = a.room_code and o.round_no = a.round_no and o.player_id = a.player_id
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
    'my_vote', (select o.answer_key from shateh_votes v
                 join shateh_answer_order o
                   on o.room_code = v.room_code and o.round_no = v.round_no
                  and o.player_id = v.target_id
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
    'used', null  -- لا تُرسل مفاتيح الأسئلة المستخدمة لأي عميل (تكشف سؤالي الجولة)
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
-- الأسئلة يختارها الخادم سرًا من بنكه: سؤالان عشوائيان من نفس المجموعة الموضوعية
-- (من زوجين أصليين مختلفين، فلا اقتران ثابت قابل للبحث) والدوران عشوائيان،
-- والشاطح يُختار سرًا. المضيف لا يعرف السؤالين، وكل عميل يستلم سؤاله فقط.
create or replace function public.shateh_start_round(p_code text, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me shateh_players; v_room shateh_rooms; v_active int; v_odd uuid; v_winner uuid;
  v_q1 shateh_questions; v_q2 shateh_questions; v_reset boolean := false; v_used jsonb;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code for update;
  if not v_me.is_host then raise exception 'المضيف فقط يقدر يبدأ الجولة'; end if;
  select count(*) into v_active from shateh_players
   where room_code = v_room.code and active;
  if v_active < 3 then
    if v_room.phase in ('reveal','restart') then
      -- العدد قلّ عن ٣ بعد الكشف: إنهاء لطيف بدل تعليق أو خطأ
      update shateh_rooms set phase = 'ended', updated_at = now() where code = v_room.code;
      return jsonb_build_object('ok', true, 'phase', 'ended');
    end if;
    raise exception 'تحتاجون ٣ لاعبين على الأقل لبدء اللعب';
  end if;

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

  -- سؤال أول عشوائي غير مستخدم في الجلسة وله رفيق متاح في مجموعته
  select q.* into v_q1 from shateh_questions q
   where (v_room.category = 'mixed' or q.category = v_room.category)
     and not (v_room.used @> jsonb_build_array(q.id))
     and exists (select 1 from shateh_questions m
                  where m.category = q.category and m.group_no = q.group_no
                    and m.pair_no <> q.pair_no
                    and not (v_room.used @> jsonb_build_array(m.id)))
   order by random() limit 1;
  if not found then
    v_reset := true;
    select q.* into v_q1 from shateh_questions q
     where (v_room.category = 'mixed' or q.category = v_room.category)
       and exists (select 1 from shateh_questions m
                    where m.category = q.category and m.group_no = q.group_no
                      and m.pair_no <> q.pair_no)
     order by random() limit 1;
  end if;
  if not found then
    raise exception 'بنك الأسئلة غير مهيأ على الخادم، شغّل ملف supabase.sql من جديد';
  end if;
  select m.* into v_q2 from shateh_questions m
   where m.category = v_q1.category and m.group_no = v_q1.group_no
     and m.pair_no <> v_q1.pair_no
     and (v_reset or not (v_room.used @> jsonb_build_array(m.id)))
   order by random() limit 1;

  v_used := case
    when v_reset and v_room.category = 'mixed' then '[]'::jsonb
    when v_reset then coalesce(
      (select jsonb_agg(x) from jsonb_array_elements_text(v_room.used) x
        where x not like v_room.category || ':%'), '[]'::jsonb)
    else v_room.used end;
  v_used := v_used || jsonb_build_array(v_q1.id, v_q2.id);

  select id into v_odd from shateh_players
   where room_code = v_room.code and active order by random() limit 1;

  delete from shateh_answers where room_code = v_room.code and round_no = v_room.round_no;
  delete from shateh_votes where room_code = v_room.code and round_no = v_room.round_no;
  delete from shateh_answer_order where room_code = v_room.code and round_no = v_room.round_no;

  -- ترتيب السحب عشوائي، فالأول سؤال الكل والثاني سؤال الشاطح دون دور ثابت لأي سؤال
  update shateh_rooms
     set phase = 'answer', round_no = v_room.round_no, odd_id = v_odd,
         normal_q = v_q1.question, odd_q = v_q2.question, round_result = null,
         used = v_used, updated_at = now()
   where code = v_room.code;
  perform shateh__assign_answer_order(v_room.code, v_room.round_no);
  return jsonb_build_object('ok', true, 'phase', 'answer', 'round_no', v_room.round_no);
end $$;

-- نسخة توافق للعميل القديم: تتجاهل الأسئلة المرسلة منه وتفوّض الاختيار للخادم،
-- حتى لا تنكسر اللعبة بين تشغيل SQL ونشر العميل الجديد
create or replace function public.shateh_start_round(
  p_code text, p_token text, p_normal_q text, p_odd_q text,
  p_used_key text, p_reset_used boolean default false, p_reset_prefix text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  return shateh_start_round(p_code, p_token);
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

-- التصويت على الإجابة بمفتاحها الغامض؛ الخادم وحده يربط المفتاح بصاحب
-- الإجابة داخليًا، فلا يعرف المصوّت صاحب أي إجابة قبل الكشف
drop function if exists public.shateh_vote(text, text, uuid);
create or replace function public.shateh_vote(p_code text, p_token text, p_answer_key text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me shateh_players; v_room shateh_rooms; v_target uuid;
begin
  v_me := shateh__auth(p_code, p_token);
  select * into v_room from shateh_rooms where code = v_me.room_code;
  if v_room.phase <> 'vote' then raise exception 'انتهى وقت التصويت'; end if;
  if not v_me.active then raise exception 'أنت خارج هذه المباراة'; end if;
  select o.player_id into v_target
    from shateh_answer_order o
    join shateh_answers a
      on a.room_code = o.room_code and a.round_no = o.round_no
     and a.player_id = o.player_id and not a.skipped and length(trim(a.answer)) > 0
    join shateh_players owner on owner.id = o.player_id and owner.active
   where o.room_code = v_room.code and o.round_no = v_room.round_no
     and o.answer_key::text = p_answer_key;
  if v_target is null then raise exception 'هذي الإجابة مو موجودة'; end if;
  if v_target = v_me.id then raise exception 'ما تقدر تصوّت على إجابتك'; end if;
  insert into shateh_votes(room_code, round_no, voter_id, target_id, skipped)
    values (v_room.code, v_room.round_no, v_me.id, v_target, false)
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
  delete from shateh_answer_order where room_code = v_room.code;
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
revoke all on function public.shateh__ensure_host(text) from public, anon, authenticated;
revoke all on function public.shateh__assign_answer_order(text,int) from public, anon, authenticated;
revoke all on function public.shateh__auth(text,text) from public, anon, authenticated;
revoke all on function public.shateh__reveal(text) from public, anon, authenticated;
revoke all on function public.shateh__finalize_box(text) from public, anon, authenticated;
revoke all on function public.shateh__maybe_advance(text) from public, anon, authenticated;
revoke all on function public.shateh__player_left(text,uuid) from public, anon, authenticated;

grant execute on function public.shateh_create_room(text,text,text,text,int,boolean) to anon, authenticated;
grant execute on function public.shateh_join_room(text,text,text,text) to anon, authenticated;
grant execute on function public.shateh_state(text,text) to anon, authenticated;
grant execute on function public.shateh_update_settings(text,text,text,int,boolean) to anon, authenticated;
grant execute on function public.shateh_start_round(text,text) to anon, authenticated;
grant execute on function public.shateh_start_round(text,text,text,text,text,boolean,text) to anon, authenticated;
grant execute on function public.shateh_answer(text,text,text) to anon, authenticated;
grant execute on function public.shateh_to_vote(text,text) to anon, authenticated;
grant execute on function public.shateh_vote(text,text,text) to anon, authenticated;
grant execute on function public.shateh_skip_player(text,text,uuid) to anon, authenticated;
grant execute on function public.shateh_remove_player(text,text,uuid) to anon, authenticated;
grant execute on function public.shateh_leave(text,text) to anon, authenticated;
grant execute on function public.shateh_open_box(text,text) to anon, authenticated;
grant execute on function public.shateh_close_box(text,text) to anon, authenticated;
grant execute on function public.shateh_rematch(text,text) to anon, authenticated;
