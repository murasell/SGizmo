begin;

alter table public.room_players
  add column if not exists is_spectator boolean not null default false;
update public.room_players set is_spectator=false where is_spectator is null;
alter table public.room_players alter column is_spectator set default false;
alter table public.room_players alter column is_spectator set not null;

alter table public.room_players drop constraint if exists room_players_color_check;
alter table public.room_players add constraint room_players_color_check
  check (color is null or color in ('#ef5350','#42a5f5','#66bb6a','#ffca28','#ab47bc','#ec407a','#8d6e63','#f5f5f5','#777782'));
drop index if exists public.room_players_room_color_unique;
create unique index room_players_room_color_unique
  on public.room_players(room_id,color)
  where color is not null and color<>'#777782';

drop trigger if exists room_players_assign_color on public.room_players;
create or replace function public._assign_room_player_color() returns trigger
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_color text;
begin
  if new.is_spectator then
    new.color:='#777782';
    return new;
  end if;
  if new.color is null then
    select palette.color into v_color
    from (values
      ('#ef5350',1),('#42a5f5',2),('#66bb6a',3),('#ffca28',4),
      ('#ab47bc',5),('#ec407a',6),('#8d6e63',7),('#f5f5f5',8)
    ) as palette(color,sort_order)
    where not exists(select 1 from public.room_players existing where existing.room_id=new.room_id and existing.color=palette.color)
    order by palette.sort_order limit 1;
    if v_color is null then raise exception 'No available player colors in room %',new.room_id; end if;
    new.color:=v_color;
  end if;
  return new;
end $$;
create trigger room_players_assign_color before insert on public.room_players
for each row execute function public._assign_room_player_color();

create or replace function public.update_room_player_count() returns trigger
language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if tg_op='INSERT' then
    if not new.is_spectator then update public.rooms set player_count=player_count+1 where id=new.room_id; end if;
    return new;
  elsif tg_op='DELETE' then
    if not old.is_spectator then update public.rooms set player_count=greatest(0,player_count-1) where id=old.room_id; end if;
    return old;
  elsif old.is_spectator is distinct from new.is_spectator then
    update public.rooms set player_count=greatest(0,player_count+case when new.is_spectator then -1 else 1 end) where id=new.room_id;
  end if;
  return new;
end $$;
drop trigger if exists room_player_count_spectator_update on public.room_players;
create trigger room_player_count_spectator_update after update of is_spectator on public.room_players for each row execute function public.update_room_player_count();
drop trigger if exists room_player_count_insert on public.room_players;
create trigger room_player_count_insert after insert on public.room_players for each row execute function public.update_room_player_count();
drop trigger if exists room_player_count_delete on public.room_players;
create trigger room_player_count_delete after delete on public.room_players for each row execute function public.update_room_player_count();
update public.rooms r set player_count=(select count(*) from public.room_players p where p.room_id=r.id and not p.is_spectator);

create or replace function public.join_room(p_code text,p_name text,p_avatar text default null) returns uuid
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; v_player uuid; v_name text:=left(trim(p_name),18); v_color text;
begin
  if auth.uid() is null or p_code !~ '^[0-9]{5}$' or char_length(v_name)<1 then raise exception 'Invalid code or nickname'; end if;
  if p_avatar is not null and (char_length(p_avatar)>40000 or p_avatar not like 'data:image/webp;base64,%') then raise exception 'Invalid avatar'; end if;
  select * into r from public.rooms where code=p_code for update;
  if not found or r.status not in ('lobby','playing') then raise exception 'Room not found or already finished'; end if;
  select * into s from public.room_settings where room_id=r.id;
  select id into v_player from public.room_players where room_id=r.id and user_id=auth.uid();
  if v_player is not null then
    v_name:=public._unique_room_nickname(r.id,v_name,v_player);
    if r.status='lobby' and exists(select 1 from public.room_players where id=v_player and is_spectator) then
      select palette.color into v_color from (values
        ('#ef5350',1),('#42a5f5',2),('#66bb6a',3),('#ffca28',4),
        ('#ab47bc',5),('#ec407a',6),('#8d6e63',7),('#f5f5f5',8)
      ) as palette(color,sort_order)
      where not exists(select 1 from public.room_players p where p.room_id=r.id and p.id<>v_player and not p.is_spectator and p.color=palette.color)
      order by palette.sort_order limit 1;
      if v_color is not null then
        update public.room_players set nickname=v_name,avatar=p_avatar,is_spectator=false,is_eliminated=false,is_ready=false,color=v_color where id=v_player;
      else
        update public.room_players set nickname=v_name,avatar=p_avatar where id=v_player;
      end if;
    else
      update public.room_players set nickname=v_name,avatar=p_avatar where id=v_player;
    end if;
    insert into public.room_presence(player_id,room_id,user_id,last_seen_at) values(v_player,r.id,auth.uid(),now())
    on conflict(player_id) do update set room_id=excluded.room_id,user_id=excluded.user_id,last_seen_at=excluded.last_seen_at;
    delete from public.room_exit_notices where room_id=r.id and user_id=auth.uid();
    if r.owner_uid=auth.uid() then update public.rooms set owner_name=v_name where id=r.id; end if;
    return r.id;
  end if;
  v_name:=public._unique_room_nickname(r.id,v_name);
  if r.status='lobby' then
    if r.player_count>=s.max_players then raise exception 'Room is full'; end if;
    insert into public.room_players(room_id,user_id,nickname,avatar,is_moderator,is_spectator,is_eliminated)
    values(r.id,auth.uid(),v_name,p_avatar,false,false,false) returning id into v_player;
  else
    insert into public.room_players(room_id,user_id,nickname,avatar,color,is_moderator,is_spectator,is_eliminated)
    values(r.id,auth.uid(),v_name,p_avatar,'#777782',false,true,true) returning id into v_player;
  end if;
  insert into public.room_presence(player_id,room_id,user_id,last_seen_at) values(v_player,r.id,auth.uid(),now());
  delete from public.room_exit_notices where room_id=r.id and user_id=auth.uid();
  return r.id;
end $$;

create or replace function public.update_room_settings(p_room uuid,p_max integer,p_host text,p_moderator uuid,p_mode text,p_seconds integer,p_vote_rounds integer,p_vote_seconds integer) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_humans integer; v_total integer; v_all_ready boolean; v_old_moderator uuid;
begin
  perform 1 from public.rooms where id=p_room and owner_uid=auth.uid() and status='lobby' for update;
  if not found then raise exception 'Only the room owner can change settings in a lobby'; end if;
  if p_max not between 4 and 8 or p_host not in ('player','bot','random') or p_mode not in ('chat','live') or p_seconds not between 15 and 60 or p_vote_rounds not between 1 and 4 or p_vote_seconds not between 15 and 30 then raise exception 'Invalid settings'; end if;
  if (select player_count from public.rooms where id=p_room)>p_max then raise exception 'Remove players before lowering the limit'; end if;
  select count(*),count(*) filter(where not is_bot) into v_total,v_humans from public.room_players where room_id=p_room and not is_spectator;
  select moderator_player_id into v_old_moderator from public.room_settings where room_id=p_room;
  if v_total<4 or v_humans<2 then p_host:='bot'; p_moderator:=null;
  elsif p_host='player' and not exists(select 1 from public.room_players where id=p_moderator and room_id=p_room and not is_bot and not is_spectator) then raise exception 'Choose a player to lead the game';
  elsif p_host='random' then
    if not exists(select 1 from public.room_players where id=v_old_moderator and room_id=p_room and not is_bot and not is_spectator) or (select host_mode from public.room_settings where room_id=p_room)<>'random' then
      select id into p_moderator from public.room_players where room_id=p_room and not is_bot and not is_spectator order by random() limit 1;
    else p_moderator:=v_old_moderator; end if;
  elsif p_host='bot' then p_moderator:=null;
  end if;
  update public.room_settings set max_players=p_max,host_mode=p_host,moderator_player_id=p_moderator,game_mode=p_mode,turn_seconds=p_seconds,vote_after_rounds=p_vote_rounds,vote_seconds=p_vote_seconds where room_id=p_room;
  update public.room_players set is_moderator=coalesce(id=p_moderator,false) where room_id=p_room and not is_spectator;
  if v_old_moderator is distinct from p_moderator then delete from public.room_game_words where room_id=p_room; end if;
  select not exists(select 1 from public.room_players where room_id=p_room and not is_bot and not is_spectator and not is_ready) into v_all_ready;
  if v_all_ready then perform public._start_game(p_room); end if;
end $$;

create or replace function public.set_ready(p_room uuid,p_ready boolean) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_all_ready boolean;
begin
  perform 1 from public.rooms where id=p_room and status='lobby' for update;
  if not found then raise exception 'Room is not accepting ready status'; end if;
  update public.room_players set is_ready=p_ready where room_id=p_room and user_id=auth.uid() and not is_spectator and exists(select 1 from public.rooms r where r.id=p_room and r.status='lobby');
  if not found then raise exception 'Cannot update ready status'; end if;
  select not exists(select 1 from public.room_players where room_id=p_room and not is_bot and not is_spectator and not is_ready) into v_all_ready;
  if v_all_ready then perform public._start_game(p_room); end if;
end $$;

create or replace function public._remove_room_player(p_room uuid,p_player uuid,p_reason text) returns boolean
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; p public.room_players%rowtype; v_new_owner uuid; v_new_owner_name text; v_new_owner_player uuid;
  v_order uuid[]; v_position integer; v_active integer; v_humans integer; v_live_humans integer; v_current_exists boolean; v_new_moderator uuid; v_turn_seconds integer;
begin
  if p_reason not in ('owner','offline','leave') then raise exception 'Invalid removal reason'; end if;
  select * into r from public.rooms where id=p_room for update;
  if not found then return false; end if;
  select * into p from public.room_players where id=p_player and room_id=p_room for update;
  if not found then return false; end if;
  if p_reason in ('owner','offline') and p.user_id is not null then
    insert into public.room_exit_notices(room_id,user_id,reason) values(p_room,p.user_id,p_reason)
    on conflict(room_id,user_id) do update set reason=excluded.reason,created_at=now();
  end if;
  if r.status='playing' and r.phase='clue' and r.current_player_id=p_player and not p.is_bot then
    insert into public.room_messages(room_id,player_id,user_id,nickname,body,kind,round_no)
    values(p_room,p.id,p.user_id,p.nickname,'Я пожалуй промолчу','clue',r.current_round);
  end if;
  delete from public.room_players where id=p_player;
  if r.moderator_uid=p.user_id then update public.rooms set moderator_uid=null where id=p_room; end if;
  if r.owner_uid=p.user_id then
    select id,user_id,nickname into v_new_owner_player,v_new_owner,v_new_owner_name
    from public.room_players where room_id=p_room and user_id is not null and not is_bot and not is_spectator
    order by joined_at,id limit 1;
    if v_new_owner is null then delete from public.rooms where id=p_room; return true; end if;
    update public.rooms set owner_uid=v_new_owner,owner_name=v_new_owner_name where id=p_room;
  else
    select owner_uid into v_new_owner from public.rooms where id=p_room;
    select id into v_new_owner_player from public.room_players where room_id=p_room and user_id=v_new_owner;
  end if;
  if r.status='lobby' then
    select count(*),count(*) filter(where not is_bot) into v_active,v_live_humans from public.room_players where room_id=p_room and not is_spectator;
    update public.room_settings s set host_mode=case when v_active>=4 and v_live_humans>=2 then 'random' else 'bot' end,moderator_player_id=null
    where s.room_id=p_room and s.moderator_player_id=p_player;
    if found then
      if v_active>=4 and v_live_humans>=2 then
        select id into v_new_moderator from public.room_players where room_id=p_room and not is_bot and not is_spectator order by random() limit 1;
        update public.room_settings set moderator_player_id=v_new_moderator where room_id=p_room;
      end if;
      update public.room_players set is_moderator=coalesce(id=v_new_moderator,false) where room_id=p_room and not is_spectator;
      delete from public.room_game_words where room_id=p_room;
    end if;
  end if;
  if r.status<>'playing' then return true; end if;
  if r.moderator_uid=p.user_id then
    update public.rooms set status='finished',phase='results',winner=null,current_player_id=null,turn_ends_at=null where id=p_room;
    insert into public.room_messages(room_id,nickname,body,kind) values(p_room,'Gizmo','Игра окончена — ведущий покинул комнату','system');
    return true;
  end if;
  select count(*) into v_active from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_spectator;
  select count(*) into v_humans from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_bot and not is_spectator;
  if v_active<3 or v_humans<1 then
    update public.rooms set status='finished',phase='results',winner=null,current_player_id=null,turn_ends_at=null where id=p_room;
    insert into public.room_messages(room_id,nickname,body,kind) values(p_room,'Gizmo','Игра окончена — не хватает игроков','system');
    return true;
  end if;
  if r.phase='moderator_setup' then
    select array_agg(id order by joined_at,id) into v_order from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_spectator;
    update public.rooms set turn_order=v_order,current_player_id=null,turn_pos=0 where id=p_room;
    return true;
  end if;
  if r.phase in ('countdown','clue') then
    select array_agg(id order by joined_at,id) into v_order from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_spectator;
    select exists(select 1 from public.room_players where id=r.current_player_id and room_id=p_room) into v_current_exists;
    v_position:=array_position(v_order,r.current_player_id);
    if v_position is null then v_position:=least(greatest(r.turn_pos,1),coalesce(array_length(v_order,1),1)); end if;
    select turn_seconds into v_turn_seconds from public.room_settings where room_id=p_room;
    update public.rooms set turn_order=v_order,turn_pos=v_position,current_player_id=v_order[v_position],
      phase=case when r.phase='countdown' or v_current_exists then r.phase else 'clue' end,
      turn_ends_at=case when r.phase='countdown' or v_current_exists then r.turn_ends_at else now()+make_interval(secs=>v_turn_seconds) end
    where id=p_room;
  end if;
  return true;
end $$;

create or replace function public._start_game(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; v_humans integer; v_total integer; v_active integer; v_active_humans integer; v_moderator_player uuid; v_moderator uuid; v_order uuid[]; v_spy uuid; v_pair text[]; p record;
begin
  select * into r from public.rooms where id=p_room for update;
  if not found or r.status<>'lobby' then return; end if;
  select * into s from public.room_settings where room_id=p_room;
  select count(*),count(*) filter(where not is_bot) into v_total,v_humans from public.room_players where room_id=p_room and not is_spectator;
  if exists(select 1 from public.room_players where room_id=p_room and not is_bot and not is_spectator and not is_ready) then return; end if;
  if v_total<4 or v_humans<2 or s.host_mode='bot' then
    s.host_mode:='bot'; s.moderator_player_id:=null; v_moderator:=null;
  elsif s.host_mode='random' then
    if exists(select 1 from public.room_players where id=s.moderator_player_id and room_id=p_room and not is_bot and not is_spectator) then
      select id,user_id into v_moderator_player,v_moderator from public.room_players where id=s.moderator_player_id;
    else
      select id,user_id into v_moderator_player,v_moderator from public.room_players where room_id=p_room and not is_bot and not is_spectator order by random() limit 1;
    end if;
    s.moderator_player_id:=v_moderator_player;
  else
    if s.host_mode<>'player' or s.moderator_player_id is null or not exists(select 1 from public.room_players where id=s.moderator_player_id and room_id=p_room and not is_bot and not is_spectator) then return; end if;
    select user_id into v_moderator from public.room_players where id=s.moderator_player_id;
  end if;
  v_moderator_player:=s.moderator_player_id;
  update public.room_settings set host_mode=s.host_mode,moderator_player_id=v_moderator_player where room_id=p_room;
  update public.room_players set is_moderator=coalesce(id=v_moderator_player,false),is_eliminated=false where room_id=p_room and not is_spectator;
  select count(*),count(*) filter (where not is_bot) into v_active,v_active_humans
  from public.room_players where room_id=p_room and not is_spectator and id is distinct from s.moderator_player_id;
  if v_active<3 or v_active_humans<1 then return; end if;
  if v_moderator_player is null then
    select pair into v_pair from (values
      (array['кофе','чай']::text[]),(array['кинотеатр','театр']::text[]),(array['самолёт','вертолёт']::text[]),
      (array['пицца','пирог']::text[]),(array['море','бассейн']::text[]),(array['лифт','эскалатор']::text[]),
      (array['зубная щётка','расчёска']::text[]),(array['поезд','метро']::text[]),(array['арбуз','дыня']::text[]),
      (array['библиотека','книжный магазин']::text[]),(array['снеговик','снежная баба']::text[]),(array['пингвин','тюлень']::text[])
    ) as word_pairs(pair) order by random() limit 1;
    select id into v_spy from public.room_players where room_id=p_room and not is_spectator and id is distinct from v_moderator_player order by random() limit 1;
  end if;
  select array_agg(id order by joined_at) into v_order from public.room_players where room_id=p_room and not is_moderator and not is_spectator;
  if coalesce(array_length(v_order,1),0)<3 then return; end if;
  delete from public.room_messages where room_id=p_room;
  if v_moderator_player is not null then
    delete from public.room_game_words where room_id=p_room;
    insert into public.room_messages(room_id,nickname,body,kind) values(p_room,'Gizmo','Игра началась — ведущий выбирает слова и шпиона','system');
    update public.rooms set status='playing',phase='moderator_setup',current_round=0,turn_order=v_order,turn_pos=0,current_player_id=null,turn_ends_at=now()+interval '60 seconds',moderator_uid=v_moderator,winner=null where id=p_room;
    return;
  end if;
  delete from public.room_secrets where room_id=p_room;
  for p in select id,is_bot from public.room_players where id=any(v_order) loop
    insert into public.room_secrets(room_id,player_id,role,word) values(p_room,p.id,case when p.id=v_spy then 'spy' else 'player' end,case when p.id=v_spy then v_pair[2] else v_pair[1] end);
  end loop;
  insert into public.room_messages(room_id,nickname,body,kind,round_no) values(p_room,'Gizmo','Раунд 1','system',1);
  update public.rooms set status='playing',phase='countdown',countdown_to='turn',current_round=1,turn_order=v_order,turn_pos=1,current_player_id=v_order[1],turn_ends_at=now()+interval '3 seconds',moderator_uid=v_moderator,winner=null where id=p_room;
end $$;

create or replace function public.save_moderator_game(p_room uuid,p_player_word text,p_spy_word text,p_spy_player uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; p record;
begin
  select * into r from public.rooms where id=p_room for update;
  if not found or r.status<>'playing' or r.phase<>'moderator_setup' then raise exception 'The game is not waiting for the leader'; end if;
  if r.turn_ends_at is null or r.turn_ends_at<=now() then raise exception 'The leader setup time has ended'; end if;
  select * into s from public.room_settings where room_id=p_room for update;
  if not found or not exists(select 1 from public.room_players where id=s.moderator_player_id and room_id=p_room and user_id=auth.uid()) then raise exception 'Only the selected game leader can set the words'; end if;
  if p_player_word is null or p_spy_word is null or char_length(trim(p_player_word)) not between 2 and 60 or char_length(trim(p_spy_word)) not between 2 and 60 or lower(trim(p_player_word))=lower(trim(p_spy_word)) then raise exception 'Enter two different words (2-60 characters)'; end if;
  if not exists(select 1 from public.room_players where id=p_spy_player and room_id=p_room and id<>s.moderator_player_id and not is_eliminated and not is_spectator) then raise exception 'Choose a player to be the spy'; end if;
  insert into public.room_game_words(room_id,player_word,spy_word,spy_player_id)
    values(p_room,trim(p_player_word),trim(p_spy_word),p_spy_player)
    on conflict(room_id) do update set player_word=excluded.player_word,spy_word=excluded.spy_word,spy_player_id=excluded.spy_player_id;
  delete from public.room_secrets where room_id=p_room;
  for p in select id from public.room_players where id=any(r.turn_order) loop
    insert into public.room_secrets(room_id,player_id,role,word)
    values(p_room,p.id,case when p.id=p_spy_player then 'spy' else 'player' end,
      case when p.id=p_spy_player then trim(p_spy_word) else trim(p_player_word) end);
  end loop;
  insert into public.room_messages(room_id,nickname,body,kind,round_no)
  values(p_room,'Gizmo','Раунд 1', 'system',1);
  update public.rooms set phase='countdown',countdown_to='turn',current_round=1,turn_pos=1,current_player_id=turn_order[1],
    turn_ends_at=now()+interval '3 seconds' where id=p_room;
end $$;

create or replace function public.resolve_expired_moderator_setup(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; v_pair text[]; v_spy uuid; p record;
begin
  if not public.is_room_member(p_room) then raise exception 'Join the room first'; end if;
  select * into r from public.rooms where id=p_room for update;
  if r.status<>'playing' or r.phase<>'moderator_setup' or r.turn_ends_at>now() then return; end if;
  select pair into v_pair from (values
    (array['кофе','чай']::text[]),(array['кинотеатр','театр']::text[]),(array['самолёт','вертолёт']::text[]),
    (array['пицца','пирог']::text[]),(array['море','бассейн']::text[]),(array['лифт','эскалатор']::text[]),
    (array['зубная щётка','расчёска']::text[]),(array['поезд','метро']::text[]),(array['арбуз','дыня']::text[]),
    (array['библиотека','книжный магазин']::text[]),(array['снеговик','снежная баба']::text[]),(array['пингвин','тюлень']::text[])
  ) as word_pairs(pair) order by random() limit 1;
  select id into v_spy from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_spectator order by random() limit 1;
  insert into public.room_game_words(room_id,player_word,spy_word,spy_player_id)
  values(p_room,v_pair[1],v_pair[2],v_spy)
  on conflict(room_id) do update set player_word=excluded.player_word,spy_word=excluded.spy_word,spy_player_id=excluded.spy_player_id;
  delete from public.room_secrets where room_id=p_room;
  for p in select id from public.room_players where id=any(r.turn_order) loop
    insert into public.room_secrets(room_id,player_id,role,word)
    values(p_room,p.id,case when p.id=v_spy then 'spy' else 'player' end,case when p.id=v_spy then v_pair[2] else v_pair[1] end);
  end loop;
  insert into public.room_messages(room_id,nickname,body,kind)
  values(p_room,'Gizmo','Ведущий не успел — Gizmo выбрал слова и шпиона','system');
  insert into public.room_messages(room_id,nickname,body,kind,round_no)
  values(p_room,'Gizmo','Раунд 1','system',1);
  update public.rooms set phase='countdown',countdown_to='turn',current_round=1,turn_pos=1,current_player_id=turn_order[1],
    turn_ends_at=now()+interval '3 seconds' where id=p_room;
end $$;

create or replace function public.add_test_bot(p_room uuid) returns uuid
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_id uuid; v_number integer; v_name text;
begin
  if not public.is_room_owner(p_room) then raise exception 'Only the owner can add a bot'; end if;
  perform 1 from public.rooms where id=p_room and status='lobby' for update;
  if not found then raise exception 'Game already started'; end if;
  if (select player_count from public.rooms where id=p_room)>=(select max_players from public.room_settings where room_id=p_room) then raise exception 'Room is full'; end if;
  select count(*)+1 into v_number from public.room_players where room_id=p_room and is_bot;
  v_name:=public._unique_room_nickname(p_room,'Бот '||v_number);
  insert into public.room_players(room_id,nickname,is_bot,is_ready,is_moderator) values(p_room,v_name,true,true,false) returning id into v_id;
  if (select player_count from public.rooms where id=p_room)>=3 and not exists(select 1 from public.room_players where room_id=p_room and not is_bot and not is_spectator and not is_ready) then perform public._start_game(p_room); end if;
  return v_id;
end $$;

create or replace function public.set_room_player_color(p_room uuid,p_color text) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_player uuid;
begin
  if p_color not in ('#ef5350','#42a5f5','#66bb6a','#ffca28','#ab47bc','#ec407a','#8d6e63','#f5f5f5') then raise exception 'Invalid player color'; end if;
  perform 1 from public.rooms where id=p_room and status='lobby' for update;
  if not found then raise exception 'Colors can only be changed in the lobby'; end if;
  select id into v_player from public.room_players where room_id=p_room and user_id=auth.uid() and not is_spectator for update;
  if not found then raise exception 'Join the room as a player first'; end if;
  if exists(select 1 from public.room_players where room_id=p_room and not is_spectator and color=p_color and id<>v_player) then raise exception 'That color is already taken'; end if;
  update public.room_players set color=p_color where id=v_player;
end $$;

create or replace function public.vote_for(p_room uuid,p_target uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; v_voter uuid;
begin
  select * into r from public.rooms where id=p_room for update;
  if r.status<>'playing' or r.phase<>'voting' then raise exception 'Voting is not open'; end if;
  if r.turn_ends_at is null or r.turn_ends_at<=now() then raise exception 'Voting time has ended'; end if;
  if r.moderator_uid=auth.uid() then raise exception 'The game leader cannot vote'; end if;
  select id into v_voter from public.room_players where room_id=p_room and user_id=auth.uid() and not is_moderator and not is_eliminated and not is_bot and not is_spectator;
  if v_voter is null then raise exception 'You cannot vote'; end if;
  if p_target=v_voter or not exists(select 1 from public.room_players where id=p_target and room_id=p_room and not is_moderator and not is_eliminated and not is_spectator) then raise exception 'Invalid target'; end if;
  insert into public.room_votes(room_id,round_no,voter_id,target_id) values(p_room,r.current_round,v_voter,p_target) on conflict(room_id,round_no,voter_id) do update set target_id=excluded.target_id;
  perform public._resolve_vote(p_room,false);
end $$;

create or replace function public._resolve_vote(p_room uuid,p_timeout boolean default false) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; v_required integer; v_done integer; v_target uuid; v_top integer; v_second integer; v_spy boolean:=false; v_alive integer; v_order uuid[];
begin
  select * into r from public.rooms where id=p_room for update;
  if r.status<>'playing' or r.phase<>'voting' then return; end if;
  if p_timeout and (r.turn_ends_at is null or r.turn_ends_at>now()) then return; end if;
  select count(*) into v_required from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_bot and not is_spectator;
  select count(*) into v_done from public.room_votes rv join public.room_players p on p.id=rv.voter_id
    where rv.room_id=p_room and rv.round_no=r.current_round and not p.is_spectator and not p.is_eliminated and not p.is_moderator and not p.is_bot;
  if v_done<v_required and not p_timeout then return; end if;
  select rv.target_id,count(*) into v_target,v_top from public.room_votes rv join public.room_players p on p.id=rv.target_id
    where rv.room_id=p_room and rv.round_no=r.current_round and not p.is_spectator and not p.is_eliminated and not p.is_moderator
    group by rv.target_id order by count(*) desc limit 1;
  select count(*) into v_second from public.room_votes rv join public.room_players p on p.id=rv.target_id
    where rv.room_id=p_room and rv.round_no=r.current_round and not p.is_spectator and not p.is_eliminated and not p.is_moderator
    group by rv.target_id order by count(*) desc offset 1 limit 1;
  if v_target is not null and coalesce(v_top,0)>coalesce(v_second,0) then
    update public.room_players set is_eliminated=true where id=v_target and not is_spectator;
    select exists(select 1 from public.room_secrets where room_id=p_room and player_id=v_target and role='spy') into v_spy;
  end if;
  select count(*) into v_alive from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_spectator;
  if coalesce(v_spy,false) or v_alive<=2 then
    update public.rooms set status='finished',phase='results',winner=case when v_spy then 'players' else 'spy' end,current_player_id=null,turn_ends_at=null where id=p_room;
    insert into public.room_messages(room_id,nickname,body,kind) values(p_room,'Gizmo','Игра окончена','system');
    return;
  end if;
  select * into s from public.room_settings where room_id=p_room;
  select array_agg(id order by joined_at) into v_order from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_spectator;
  insert into public.room_messages(room_id,nickname,body,kind,round_no) values(p_room,'Gizmo','Раунд '||(r.current_round+1)::text,'system',r.current_round+1);
  update public.rooms set current_round=current_round+1,turn_order=v_order,turn_pos=1,current_player_id=v_order[1],
    turn_ends_at=now()+make_interval(secs=>s.turn_seconds),phase='clue',countdown_to='turn' where id=p_room;
end $$;

create or replace function public.get_my_game_word(p_room uuid) returns text
language sql stable security definer set search_path=public,auth,pg_temp as $$
  select s.word from public.room_secrets s
  join public.room_players p on p.id=s.player_id and p.user_id=auth.uid() and not p.is_moderator and not p.is_spectator
  join public.rooms r on r.id=s.room_id and r.status='playing'
  where s.room_id=p_room limit 1
$$;

create or replace function public.can_spy_confess(p_room uuid) returns boolean
language sql stable security definer set search_path=public,auth,pg_temp as $$
  select exists(select 1 from public.room_players p join public.rooms r on r.id=p.room_id
    where p.room_id=p_room and p.user_id=auth.uid() and not p.is_bot and not p.is_moderator and not p.is_eliminated and not p.is_spectator
      and r.status='playing' and r.phase='voting' and r.turn_ends_at>now())
$$;

create or replace function public.confess_spy(p_room uuid,p_guess text) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; v_spy uuid; v_role text; v_nickname text; v_player_word text; v_correct boolean; v_winner text; v_result text;
begin
  select * into r from public.rooms where id=p_room for update;
  if r.status<>'playing' or r.phase<>'voting' then raise exception 'Confession is only available during voting'; end if;
  if r.turn_ends_at is null or r.turn_ends_at<=now() then raise exception 'Voting time has ended'; end if;
  select s.player_id,s.role,p.nickname into v_spy,v_role,v_nickname
  from public.room_secrets s join public.room_players p on p.id=s.player_id
  where s.room_id=p_room and p.user_id=auth.uid() and not p.is_bot and not p.is_moderator and not p.is_eliminated and not p.is_spectator;
  if v_spy is null or p_guess is null or char_length(trim(p_guess)) not between 2 and 60 then raise exception 'Only an active player can guess'; end if;
  select word into v_player_word from public.room_secrets where room_id=p_room and role='player' limit 1;
  if v_player_word is null then raise exception 'The word for players is unavailable'; end if;
  v_correct:=coalesce(lower(trim(p_guess))=lower(trim(v_player_word)),false);
  v_winner:=case when v_role='spy' and v_correct then 'spy' else 'players' end;
  v_result:=case when v_role<>'spy' then 'Мирный игрок '||v_nickname||' признался — шпион победил'
    when v_correct then 'Шпион угадал слово — шпион победил'
    else 'Шпион не угадал слово — победа мирных' end;
  update public.rooms set status='finished',phase='results',winner=v_winner,current_player_id=null,turn_ends_at=null where id=p_room;
  insert into public.room_messages(room_id,nickname,body,kind) values(p_room,'Gizmo',v_result,'system');
end $$;

create or replace function public.restart_room(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
begin
  if not public.is_room_owner(p_room) or (select status from public.rooms where id=p_room)<>'finished' then raise exception 'Only the owner can restart a finished game'; end if;
  delete from public.room_secrets where room_id=p_room; delete from public.room_votes where room_id=p_room; delete from public.room_game_words where room_id=p_room;
  update public.room_players set is_ready=is_bot,is_moderator=coalesce(id=(select moderator_player_id from public.room_settings where room_id=p_room),false),is_eliminated=is_spectator where room_id=p_room;
  update public.rooms set status='lobby',phase='setup',countdown_to='turn',current_round=0,turn_order='{}',turn_pos=0,current_player_id=null,turn_ends_at=null,moderator_uid=null,winner=null where id=p_room;
end $$;

commit;
