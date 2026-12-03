begin;

alter table public.room_players add column if not exists is_moderator boolean;
update public.room_players set is_moderator=false where is_moderator is null;
alter table public.room_players alter column is_moderator set default false;
alter table public.room_players alter column is_moderator set not null;

create or replace function public.create_room(p_name text,p_avatar text default null) returns jsonb
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_room uuid; v_code text; v_player uuid; v_name text:=left(trim(p_name),18);
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  if char_length(v_name)<1 then raise exception 'Nickname required'; end if;
  if p_avatar is not null and (char_length(p_avatar)>40000 or p_avatar not like 'data:image/webp;base64,%') then raise exception 'Invalid avatar'; end if;
  loop
    v_code:=lpad(floor(random()*100000)::int::text,5,'0');
    insert into public.rooms(code,owner_uid,owner_name,is_public) values(v_code,auth.uid(),v_name,false) on conflict(code) do nothing returning id into v_room;
    exit when v_room is not null;
  end loop;
  insert into public.room_settings(room_id,max_players,host_mode,game_mode,turn_seconds,vote_after_rounds) values(v_room,6,'random','chat',60,3);
  insert into public.room_players(room_id,user_id,nickname,avatar,is_ready,is_moderator) values(v_room,auth.uid(),v_name,p_avatar,false,true) returning id into v_player;
  insert into public.room_presence(player_id,room_id,user_id,last_seen_at) values(v_player,v_room,auth.uid(),now());
  return jsonb_build_object('id',v_room,'code',v_code);
end $$;

create or replace function public.join_room(p_code text,p_name text,p_avatar text default null) returns uuid
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; v_player uuid; v_name text:=left(trim(p_name),18);
begin
  if auth.uid() is null or p_code !~ '^[0-9]{5}$' or char_length(v_name)<1 then raise exception 'Invalid code or nickname'; end if;
  if p_avatar is not null and (char_length(p_avatar)>40000 or p_avatar not like 'data:image/webp;base64,%') then raise exception 'Invalid avatar'; end if;
  select * into r from public.rooms where code=p_code for update;
  if not found or r.status<>'lobby' then raise exception 'Room not found or already started'; end if;
  select * into s from public.room_settings where room_id=r.id;
  select id into v_player from public.room_players where room_id=r.id and user_id=auth.uid();
  if v_player is not null then
    v_name:=public._unique_room_nickname(r.id,v_name,v_player);
    update public.room_players set nickname=v_name,avatar=p_avatar where id=v_player;
    insert into public.room_presence(player_id,room_id,user_id,last_seen_at) values(v_player,r.id,auth.uid(),now())
    on conflict(player_id) do update set room_id=excluded.room_id,user_id=excluded.user_id,last_seen_at=excluded.last_seen_at;
    delete from public.room_exit_notices where room_id=r.id and user_id=auth.uid();
    if r.owner_uid=auth.uid() then update public.rooms set owner_name=v_name where id=r.id; end if;
    return r.id;
  end if;
  if r.player_count>=s.max_players then raise exception 'Room is full'; end if;
  v_name:=public._unique_room_nickname(r.id,v_name);
  insert into public.room_players(room_id,user_id,nickname,avatar,is_moderator) values(r.id,auth.uid(),v_name,p_avatar,false) returning id into v_player;
  insert into public.room_presence(player_id,room_id,user_id,last_seen_at) values(v_player,r.id,auth.uid(),now());
  delete from public.room_exit_notices where room_id=r.id and user_id=auth.uid();
  if r.player_count+1>3 then
    update public.room_settings set host_mode='player',moderator_player_id=(
      select p.id from public.room_players p where p.room_id=r.id and p.user_id=r.owner_uid
    ) where room_id=r.id and host_mode='bot';
  end if;
  return r.id;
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
  if (select player_count from public.rooms where id=p_room)>=3 and not exists(select 1 from public.room_players where room_id=p_room and not is_bot and not is_ready) then perform public._start_game(p_room); end if;
  return v_id;
end $$;

commit;
