-- CSL Reading Coach: database setup. Run once in Supabase > SQL Editor.
-- Students sign up with a class join code; each student sees only their own rows,
-- and a teacher sees the students in their own classes.

-- ---------- tables ----------
create table if not exists public.classes (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  join_code text not null unique,
  teacher_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '' check (char_length(display_name) <= 60),
  role text not null default 'student' check (role in ('student','teacher')),
  class_id uuid references public.classes(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.progress (
  user_id uuid primary key references auth.users(id) on delete cascade,
  data jsonb not null default '{}'::jsonb check (pg_column_size(data) < 400000),
  updated_at timestamptz not null default now()
);

create table if not exists public.assignments (
  id uuid primary key default gen_random_uuid(),
  class_id uuid not null references public.classes(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 120),
  band int not null default 2 check (band between 1 and 7),
  topic text not null default '' check (char_length(topic) <= 80),
  goal text not null default '' check (char_length(goal) <= 40),
  strategy text not null default '' check (char_length(strategy) <= 40),
  note text not null default '' check (char_length(note) <= 300),
  due date,
  created_at timestamptz not null default now()
);

create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references auth.users(id) on delete cascade,
  session_date text not null check (char_length(session_date) <= 40),
  body text not null check (char_length(body) between 1 and 600),
  author_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (student_id, session_date)
);

-- texts written by Claude (and the built-in samples); the tutor only works on these
create table if not exists public.texts (
  id text primary key,
  band int not null,
  topic text not null default '',
  data jsonb not null,
  created_by uuid references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

-- daily Claude use per student, for the limits in the coach function
create table if not exists public.usage (
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null default current_date,
  kind text not null,
  count int not null default 0,
  primary key (user_id, day, kind)
);

-- ---------- helpers ----------
create or replace function public.is_teacher() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'teacher');
$$;

create or replace function public.teaches_class(c uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from classes where id = c and teacher_id = auth.uid());
$$;

create or replace function public.teaches_student(s uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from profiles p join classes c on c.id = p.class_id
    where p.id = s and c.teacher_id = auth.uid());
$$;

create or replace function public.my_class() returns uuid
language sql stable security definer set search_path = public as $$
  select class_id from profiles where id = auth.uid();
$$;

-- new sign-ups get a profile; a valid join code puts them in that class
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare cid uuid;
begin
  select id into cid from classes
   where upper(join_code) = upper(trim(coalesce(new.raw_user_meta_data->>'join_code','')));
  insert into profiles (id, display_name, class_id)
  values (new.id, left(trim(coalesce(new.raw_user_meta_data->>'display_name','')), 60), cid)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- the sign-up page checks a code before creating the account
create or replace function public.check_join_code(code text) returns text
language sql stable security definer set search_path = public as $$
  select name from classes where upper(join_code) = upper(trim(code)) limit 1;
$$;

-- a signed-in student joins (or changes) class with a code
create or replace function public.join_class(code text) returns text
language plpgsql security definer set search_path = public as $$
declare c record;
begin
  select id, name into c from classes where upper(join_code) = upper(trim(code));
  if c.id is null then raise exception 'No class has that code'; end if;
  update profiles set class_id = c.id where id = auth.uid();
  return c.name;
end $$;

-- a teacher makes a class and gets its join code
create or replace function public.create_class(class_name text) returns public.classes
language plpgsql security definer set search_path = public as $$
declare r public.classes; code text; tries int := 0;
begin
  if not is_teacher() then raise exception 'Only teachers can create classes'; end if;
  loop
    code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
    exit when char_length(code) = 6 and not exists (select 1 from classes where join_code = code);
    tries := tries + 1;
    if tries > 20 then raise exception 'Could not make a code, try again'; end if;
  end loop;
  insert into classes (name, join_code, teacher_id)
  values (left(trim(class_name), 80), code, auth.uid()) returning * into r;
  return r;
end $$;

-- the teacher can take a student out of a class
create or replace function public.remove_from_class(s uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not teaches_student(s) then raise exception 'Not your student'; end if;
  update profiles set class_id = null where id = s;
end $$;

-- used only by the coach function (service role) to count and cap Claude use
create or replace function public.bump_usage(uid uuid, k text, cap int) returns boolean
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into usage (user_id, day, kind, count) values (uid, current_date, k, 1)
  on conflict (user_id, day, kind) do update set count = usage.count + 1
  returning count into n;
  return n <= cap;
end $$;

revoke all on function public.bump_usage(uuid, text, int) from public, anon, authenticated;
grant execute on function public.bump_usage(uuid, text, int) to service_role;
revoke all on function public.handle_new_user() from public, anon, authenticated;
revoke all on function public.join_class(text), public.create_class(text),
  public.remove_from_class(uuid) from public, anon;
grant execute on function public.check_join_code(text) to anon, authenticated;
grant execute on function public.join_class(text), public.create_class(text),
  public.remove_from_class(uuid) to authenticated;

-- ---------- row level security ----------
alter table public.classes enable row level security;
alter table public.profiles enable row level security;
alter table public.progress enable row level security;
alter table public.assignments enable row level security;
alter table public.comments enable row level security;
alter table public.texts enable row level security;
alter table public.usage enable row level security;

-- classes: the teacher sees and renames their classes; a student sees their own class
drop policy if exists classes_read on public.classes;
create policy classes_read on public.classes for select to authenticated
  using (teacher_id = auth.uid() or id = public.my_class());
drop policy if exists classes_update on public.classes;
create policy classes_update on public.classes for update to authenticated
  using (teacher_id = auth.uid()) with check (teacher_id = auth.uid());

-- profiles: you see yourself, the teacher sees their students; you can change only your name
drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated
  using (id = auth.uid() or public.teaches_student(id));
drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
-- role and class can only change through the functions above (or the SQL Editor)
revoke update on public.profiles from authenticated;
grant update (display_name) on public.profiles to authenticated;

-- progress: your own row; the teacher can read their students' rows
drop policy if exists progress_read on public.progress;
create policy progress_read on public.progress for select to authenticated
  using (user_id = auth.uid() or public.teaches_student(user_id));
drop policy if exists progress_write on public.progress;
create policy progress_write on public.progress for insert to authenticated
  with check (user_id = auth.uid());
drop policy if exists progress_update on public.progress;
create policy progress_update on public.progress for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- assignments: the class reads them, the teacher writes them
drop policy if exists asg_read on public.assignments;
create policy asg_read on public.assignments for select to authenticated
  using (class_id = public.my_class() or public.teaches_class(class_id));
drop policy if exists asg_write on public.assignments;
create policy asg_write on public.assignments for all to authenticated
  using (public.teaches_class(class_id)) with check (public.teaches_class(class_id));

-- comments: the student reads theirs, the teacher writes them
drop policy if exists com_read on public.comments;
create policy com_read on public.comments for select to authenticated
  using (student_id = auth.uid() or public.teaches_student(student_id));
drop policy if exists com_write on public.comments;
create policy com_write on public.comments for all to authenticated
  using (public.teaches_student(student_id))
  with check (public.teaches_student(student_id) and author_id = auth.uid());

-- texts: samples for everyone signed in, your own generated texts; writes only by the coach function
drop policy if exists texts_read on public.texts;
create policy texts_read on public.texts for select to authenticated
  using (created_by is null or created_by = auth.uid());

-- usage: you can see your own counts
drop policy if exists usage_read on public.usage;
create policy usage_read on public.usage for select to authenticated
  using (user_id = auth.uid());

-- table access for signed-in users (row level security above still applies)
grant usage on schema public to anon, authenticated;
grant select on public.classes, public.profiles, public.progress, public.assignments,
  public.comments, public.texts, public.usage to authenticated;
grant update (name) on public.classes to authenticated;
grant insert, update on public.progress to authenticated;
grant insert, update, delete on public.assignments to authenticated;
grant insert, update, delete on public.comments to authenticated;
grant all on all tables in schema public to service_role;

-- Built-in sample texts (the tutor and feedback work on these too). Safe to run again.
insert into public.texts (id, band, topic, data) values ($csl$sample-b1-day$csl$, 1, $csl$日常生活 Daily life$csl$, $csl${"id":"b1-day","band":1,"topic":"日常生活 Daily life","title":"我的一天","genre":"short narrative","nw":["起床","晚上","学校"],"paras":["我/wǒ/I 叫/jiào/to_be_called 大卫/Dàwèi/David ， 我/wǒ/I 是/shì/to_be 美国人/Měiguórén/American 。 我/wǒ/I 是/shì/to_be 学生/xuésheng/student ， 在/zài/at;_in 北京/Běijīng/Beijing 学习/xuéxí/to_study 汉语/Hànyǔ/Chinese_(language) 。","我/wǒ/I 每天/měitiān/every_day 早上/zǎoshang/morning 七/qī/seven 点/diǎn/o'clock 起床/qǐchuáng/to_get_up 。 八/bā/eight 点/diǎn/o'clock 我/wǒ/I 去/qù/to_go 学校/xuéxiào/school 。 中午/zhōngwǔ/noon 我/wǒ/I 和/hé/and;_with 朋友/péngyou/friend 一起/yìqǐ/together 吃饭/chīfàn/to_eat_a_meal 。","下午/xiàwǔ/afternoon 我/wǒ/I 在/zài/at 家/jiā/home 看书/kànshū/to_read_(books) 。 晚上/wǎnshang/evening 我/wǒ/I 和/hé/with 妈妈/māma/mum 打电话/dǎ_diànhuà/to_make_a_phone_call 。 我/wǒ/I 很/hěn/very 喜欢/xǐhuan/to_like 北京/Běijīng/Beijing ！"],"q":[{"type":"Gist","q":"这篇短文主要说什么？","o":["大卫的一天","大卫的家","北京的天气"],"a":0,"s":"predict","p":0,"ex":"The title 《我的一天》 and the time words in every paragraph (早上, 中午, 下午, 晚上) show it is about David’s day."},{"type":"Detail","q":"大卫早上几点起床？","o":["七点","八点","十二点"],"a":0,"s":"scan","p":1,"quote":"七点起床","ex":"Scan for numbers + 点: “早上七点起床”."},{"type":"Detail","q":"中午大卫做什么？","o":["和朋友一起吃饭","在家看书","和妈妈打电话"],"a":0,"s":"scan","p":1,"quote":"朋友一起吃饭","ex":"Find the time word 中午, then read what follows it."},{"type":"Vocabulary in context","q":"“学校”最可能是什么意思？","o":["school","hospital","shop"],"a":0,"s":"context","p":1,"quote":"学校","ex":"David is a student (学生) and goes there at eight: a school."},{"type":"Character","q":"“妈”的部首是“女”。“女”和什么有关？","o":["woman / female","water","speech"],"a":0,"s":"radical","p":2,"quote":"妈妈","ex":"女 means woman: 妈 (mum), 姐 (older sister), 她 (she)."}],"model":"David is an American student studying Chinese in Beijing. The text describes his day: he gets up at seven, goes to school, eats lunch with friends, reads at home and phones his mum in the evening."}$csl$::jsonb)
  on conflict (id) do update set band = excluded.band, topic = excluded.topic, data = excluded.data;
insert into public.texts (id, band, topic, data) values ($csl$sample-b2-food$csl$, 2, $csl$饮食 Food$csl$, $csl${"id":"b2-food","band":2,"topic":"饮食 Food","title":"我爱吃中国菜","genre":"personal narrative","nw":["习惯","饺子","包","教","辣","周末","刚"],"paras":["我/wǒ/I 来/lái/to_come 中国/Zhōngguó/China 已经/yǐjīng/already 三/sān/three 个/gè/(measure_word) 月/yuè/month 了/le/(change_or_completion) 。 刚/gāng/just 来/lái/to_come 的/de/(particle) 时候/shíhou/time;_when ， 我/wǒ/I 觉得/juéde/to_feel;_think 中国菜/Zhōngguó_cài/Chinese_food 太/tài/too 辣/là/spicy 了/le/(particle) ， 不/bú/not 太/tài/very 习惯/xíguàn/to_be_used_to 。","可是/kěshì/but 现在/xiànzài/now 我/wǒ/I 每天/měitiān/every_day 都/dōu/all;_always 吃/chī/to_eat 中国菜/Zhōngguó_cài/Chinese_food 。 我/wǒ/I 最/zuì/most 喜欢/xǐhuan/to_like 吃/chī/to_eat 饺子/jiǎozi/dumplings ， 因为/yīnwèi/because 饺子/jiǎozi/dumplings 很/hěn/very 好吃/hǎochī/tasty ， 也/yě/also 不/bú/not 贵/guì/expensive 。","上/shàng/last 个/gè/(measure_word) 周末/zhōumò/weekend ， 我/wǒ/my 的/de/(possessive) 中国/Zhōngguó/Chinese 朋友/péngyou/friend 小王/Xiǎo_Wáng/Xiao_Wang 教/jiāo/to_teach 我/wǒ/me 包/bāo/to_wrap 饺子/jiǎozi/dumplings 。 我们/wǒmen/we 包/bāo/to_wrap 了/le/(completed) 五十/wǔshí/fifty 多/duō/more_than 个/gè/(measure_word) ！ 虽然/suīrán/although 我/wǒ/I 包/bāo/to_wrap 得/de/(complement_particle) 不/bú/not 太/tài/very 好看/hǎokàn/good-looking ， 但是/dànshì/but 大家/dàjiā/everyone 都/dōu/all 说/shuō/to_say 很/hěn/very 好吃/hǎochī/tasty 。"],"q":[{"type":"Gist","q":"这篇文章主要说什么？","o":["作者现在很喜欢中国菜","作者不喜欢中国","小王是一个厨师"],"a":0,"s":"skim","p":1,"ex":"Paragraph 2 starts with 可是现在…每天都吃: the writer now loves Chinese food."},{"type":"Detail","q":"作者来中国多长时间了？","o":["三个月","三年","五十天"],"a":0,"s":"scan","p":0,"quote":"三个月","ex":"Scan for numbers: “已经三个月了”."},{"type":"Inference","q":"刚来的时候和现在，作者对中国菜的感觉一样吗？","o":["不一样：以前觉得太辣，现在每天都吃","一样：一直觉得太辣","一样：一直很喜欢"],"a":0,"s":"structure","p":1,"quote":"可是现在","ex":"可是 (but) signals a change: 刚来的时候…不太习惯 → 可是现在…每天都吃."},{"type":"Vocabulary in context","q":"“包饺子”的“包”是什么意思？","o":["to wrap / make","a bag","to buy"],"a":0,"s":"context","p":2,"quote":"包饺子","ex":"Xiao Wang teaches the writer to 包 dumplings, and they 包 fifty: an action, so “to wrap”."},{"type":"Connectives","q":"“虽然…但是…”在最后一句表示什么？","o":["contrast: not good-looking, yet tasty","cause: because they were tasty","time: first … then …"],"a":0,"s":"structure","p":2,"quote":"虽然","ex":"虽然…但是 = although … (still): the dumplings looked bad but tasted good."},{"type":"Character","q":"“饺”的部首“饣”和什么有关？","o":["food","water","hand"],"a":0,"s":"radical","p":1,"quote":"饺子","ex":"饣 is the food radical: 饭 (meal), 饺 (dumpling), 饿 (hungry)."}],"model":"When the writer arrived in China three months ago, Chinese food felt too spicy, but now they eat it every day. Their favourite is dumplings, and last weekend a friend taught them to make some."}$csl$::jsonb)
  on conflict (id) do update set band = excluded.band, topic = excluded.topic, data = excluded.data;
insert into public.texts (id, band, topic, data) values ($csl$sample-b3-trip$csl$, 3, $csl$旅游 Travel$csl$, $csl${"id":"b3-trip","band":3,"topic":"旅游 Travel","title":"我的第一次中国旅行","genre":"travel blog","nw":["参观","故宫","兵马俑","羊肉泡馍","外滩","热闹","进步","风景","极了","高楼","小吃","打算"],"paras":["去年/qùnián/last_year 夏天/xiàtiān/summer ， 我/wǒ/I 和/hé/and 两/liǎng/two 个/gè/(measure_word) 同学/tóngxué/classmate 第一次/dì-yī_cì/the_first_time 去/qù/to_go 中国/Zhōngguó/China 旅行/lǚxíng/to_travel 。 我们/wǒmen/we 先/xiān/first 去/qù/to_go 了/le/(completed) 北京/Běijīng/Beijing ， 然后/ránhòu/then 去/qù/to_go 了/le/(completed) 西安/Xī'ān/Xi'an ， 最后/zuìhòu/finally 去/qù/to_go 了/le/(completed) 上海/Shànghǎi/Shanghai 。","在/zài/in 北京/Běijīng/Beijing ， 我们/wǒmen/we 参观/cānguān/to_visit_(a_place) 了/le/(completed) 故宫/Gùgōng/the_Forbidden_City ， 还/hái/also 爬/pá/to_climb 了/le/(completed) 长城/Chángchéng/the_Great_Wall 。 长城/Chángchéng/the_Great_Wall 比/bǐ/than 我/wǒ/I 想/xiǎng/to_think 的/de/(particle) 还/hái/even 长/cháng/long 。 爬/pá/to_climb 到/dào/to;_up_to 上面/shàngmian/the_top 的/de/(particle) 时候/shíhou/when ， 我们/wǒmen/we 都/dōu/all 累/lèi/tired 极了/jí_le/extremely ， 可是/kěshì/but 那里/nàli/there 的/de/(possessive) 风景/fēngjǐng/scenery 非常/fēicháng/very 漂亮/piàoliang/beautiful 。","在/zài/in 西安/Xī'ān/Xi'an ， 我们/wǒmen/we 看/kàn/to_see 了/le/(completed) 兵马俑/Bīngmǎyǒng/the_Terracotta_Warriors ， 还/hái/also 吃/chī/to_eat 了/le/(completed) 很多/hěn_duō/many 好吃/hǎochī/tasty 的/de/(particle) 小吃/xiǎochī/snacks 。 我/wǒ/I 最/zuì/most 喜欢/xǐhuan/to_like 的/de/(particle) 是/shì/to_be 羊肉泡馍/yángròu_pàomó/lamb_soup_with_bread 。","上海/Shànghǎi/Shanghai 和/hé/and 北京/Běijīng/Beijing 很/hěn/very 不/bù/not 一样/yíyàng/the_same ， 那里/nàli/there 的/de/(possessive) 高楼/gāolóu/tall_buildings 特别/tèbié/especially 多/duō/many 。 晚上/wǎnshang/evening 的/de/(possessive) 外滩/Wàitān/the_Bund 非常/fēicháng/very 热闹/rènao/lively;_bustling 。","这次/zhè_cì/this_time 旅行/lǚxíng/trip 虽然/suīrán/although 有点儿/yǒudiǎnr/a_bit 累/lèi/tiring ， 但是/dànshì/but 我/wǒ/I 学到/xuédào/to_learn 了/le/(completed) 很多/hěn_duō/many 东西/dōngxi/things ， 我/wǒ/my 的/de/(possessive) 汉语/Hànyǔ/Chinese 也/yě/also 进步/jìnbù/to_improve 了/le/(change) 。 我/wǒ/I 打算/dǎsuan/to_plan 明年/míngnián/next_year 再/zài/again 去/qù/to_go 中国/Zhōngguó/China 。"],"q":[{"type":"Gist","q":"这篇文章主要讲什么？","o":["作者第一次去中国旅行的经历","怎么学好汉语","上海的历史"],"a":0,"s":"skim","p":0,"ex":"Paragraphs 2-4 each open with one city of the trip, and paragraph 5 sums it up: the text is about the writer’s first trip to China."},{"type":"Sequencing","q":"作者先去了哪儿？最后去了哪儿？","o":["先去北京，最后去上海","先去上海，最后去西安","先去西安，最后去北京"],"a":0,"s":"structure","p":0,"quote":"先去了北京","ex":"Signal words 先…然后…最后 give the order: 北京 → 西安 → 上海."},{"type":"Detail","q":"作者在西安做了什么？","o":["看兵马俑，吃小吃","爬长城","看外滩"],"a":0,"s":"scan","p":2,"quote":"兵马俑","ex":"Scan for 西安: paragraph 3 says they saw the Terracotta Warriors and ate snacks."},{"type":"Inference","q":"作者觉得这次旅行怎么样？","o":["有点儿累，但是学到了很多","太累了，不想再去","没有意思"],"a":0,"s":"structure","p":4,"quote":"打算明年再去","ex":"虽然有点儿累，但是学到了很多, and they plan to go again next year (打算明年再去)."},{"type":"Vocabulary in context","q":"“风景”最可能是什么意思？","o":["scenery","food","weather"],"a":0,"s":"context","p":1,"quote":"风景","ex":"At the top of the Great Wall, something there is very beautiful: the scenery. 风 (wind) + 景 (view)."},{"type":"Reference","q":"第四段的“那里”指的是哪里？","o":["上海","北京","西安"],"a":0,"s":"monitor","p":3,"quote":"那里的高楼","ex":"Paragraph 4 opens with 上海, so 那里 (there) refers back to Shanghai."}],"model":"Last summer the writer and two classmates took their first trip to China: Beijing (Forbidden City, Great Wall), Xi’an (Terracotta Warriors, snacks) and Shanghai (tall buildings, the Bund). It was tiring but they learned a lot and plan to go back."}$csl$::jsonb)
  on conflict (id) do update set band = excluded.band, topic = excluded.topic, data = excluded.data;
insert into public.texts (id, band, topic, data) values ($csl$sample-b4-phone$csl$, 4, $csl$科技 Technology$csl$, $csl${"id":"b4-phone","band":4,"topic":"科技 Technology","title":"手机改变了我们的生活","genre":"short essay","nw":["智能手机","购物","付款","二维码","精神","专家","本身","合理","工具","交流","低头","关键","好坏","离不开"],"paras":["现在/xiànzài/now ， 几乎/jīhū/almost 每/měi/every 个/gè/(measure_word) 人/rén/person 都/dōu/all 有/yǒu/to_have 智能手机/zhìnéng_shǒujī/smartphone 。 手机/shǒujī/mobile_phone 不只是/bù_zhǐ_shì/not_only 用来/yònglái/to_be_used_for 打电话/dǎ_diànhuà/making_calls 的/de/(particle) ， 我们/wǒmen/we 还/hái/also 可以/kěyǐ/can 用/yòng/to_use 它/tā/it 购物/gòuwù/to_shop 、 付款/fùkuǎn/to_pay 、 看/kàn/to_read 新闻/xīnwén/news 、 学/xué/to_learn 外语/wàiyǔ/foreign_languages 。","在/zài/in 中国/Zhōngguó/China ， 很多/hěn_duō/many 人/rén/people 出门/chūmén/to_go_out 不/bú/not 带/dài/to_bring 钱包/qiánbāo/wallet ， 只/zhǐ/only 带/dài/to_bring 手机/shǒujī/phone 。 不管/bùguǎn/no_matter 是/shì/to_be 在/zài/at 超市/chāoshì/supermarket 买/mǎi/to_buy 东西/dōngxi/things ， 还是/háishi/or 在/zài/at 路边/lùbiān/roadside 买/mǎi/to_buy 早饭/zǎofàn/breakfast ， 扫/sǎo/to_scan 一下/yíxià/once;_briefly 二维码/èrwéimǎ/QR_code 就/jiù/then 能/néng/can 付钱/fùqián/to_pay ， 非常/fēicháng/very 方便/fāngbiàn/convenient 。","但是/dànshì/but ， 手机/shǒujī/phones 也/yě/also 带来/dàilái/to_bring_about 了/le/(completed) 一些/yìxiē/some 问题/wèntí/problems 。 有的/yǒude/some 人/rén/people 每天/měitiān/every_day 花/huā/to_spend 好几/hǎo_jǐ/quite_a_few 个/gè/(measure_word) 小时/xiǎoshí/hours 看/kàn/to_look_at 手机/shǒujī/phone ， 晚上/wǎnshang/at_night 睡/shuì/to_sleep 得/de/(complement_particle) 很/hěn/very 晚/wǎn/late ， 第二天/dì-èr_tiān/the_next_day 上课/shàngkè/to_attend_class 或者/huòzhě/or 上班/shàngbān/to_go_to_work 的/de/(particle) 时候/shíhou/when 没有/méiyǒu/to_not_have 精神/jīngshen/energy 。 还/hái/also 有的/yǒude/some 人/rén/people 和/hé/with 朋友/péngyou/friends 一起/yìqǐ/together 吃饭/chīfàn/to_eat 时/shí/when ， 也/yě/also 一直/yìzhí/all_the_time 低头/dītóu/to_lower_one's_head 看/kàn/to_look_at 手机/shǒujī/phone ， 很/hěn/very 少/shǎo/little;_rarely 交流/jiāoliú/to_communicate 。","专家/zhuānjiā/experts 认为/rènwéi/to_believe ， 手机/shǒujī/phone 本身/běnshēn/itself 没有/méiyǒu/has_no 好坏/hǎohuài/good_or_bad ， 关键/guānjiàn/the_key 是/shì/is 怎么/zěnme/how 使用/shǐyòng/to_use 。 我们/wǒmen/we 应该/yīnggāi/should 合理/hélǐ/reasonably 安排/ānpái/to_arrange 时间/shíjiān/time ， 让/ràng/to_let;_make 手机/shǒujī/phone 成为/chéngwéi/to_become 帮助/bāngzhù/to_help 我们/wǒmen/us 的/de/(particle) 工具/gōngjù/tool ， 而不是/ér_bú_shì/rather_than 让/ràng/to_make 我们/wǒmen/us 离不开/lí_bu_kāi/can't_do_without 它/tā/it 。"],"q":[{"type":"Gist","q":"这篇文章的主要观点是什么？","o":["手机很方便，但是要合理使用","手机对人没有好处","中国人都不用钱包"],"a":0,"s":"skim","p":3,"ex":"The last paragraph states the view: phones are neither good nor bad; what matters is using them sensibly (合理安排时间)."},{"type":"Detail","q":"根据第二段，在中国很多人怎么付钱？","o":["扫二维码","用现金","用信用卡"],"a":0,"s":"scan","p":1,"quote":"二维码","ex":"“扫一下二维码就能付钱”."},{"type":"Inference","q":"有的人第二天“没有精神”，是因为什么？","o":["前一天晚上睡得太晚","没吃早饭","工作太多"],"a":0,"s":"chunk","p":2,"quote":"睡得很晚","ex":"Chunk the sentence: 花好几个小时看手机 → 睡得很晚 → 第二天没有精神: a chain of causes."},{"type":"Vocabulary in context","q":"“低头”最可能是什么意思？","o":["to look down (lower one’s head)","to stand up","to talk loudly"],"a":0,"s":"context","p":2,"quote":"低头","ex":"低 = low, 头 = head, and they are looking at their phones at dinner: to look down."},{"type":"Connectives","q":"最后一句的“而不是”表示什么？","o":["“X, rather than Y”: choose X, reject Y","a reason","a time order"],"a":0,"s":"structure","p":3,"quote":"而不是","ex":"而不是 contrasts the good use (a helpful tool) with the bad one (not being able to do without it)."},{"type":"Reference","q":"第一段的“它”指的是什么？","o":["手机","电话","新闻"],"a":0,"s":"monitor","p":0,"quote":"用它购物","ex":"它 (it) refers back to the subject of the sentence, 手机."}],"model":"智能手机让生活很方便，比如可以用手机付钱，但是也带来了问题，比如睡得晚、少交流。作者认为关键是合理使用手机。"}$csl$::jsonb)
  on conflict (id) do update set band = excluded.band, topic = excluded.topic, data = excluded.data;
