begin;

alter table public.rooms add column if not exists countdown_to text not null default 'turn';
alter table public.rooms alter column countdown_to set default 'turn';
alter table public.rooms alter column countdown_to set not null;
alter table public.rooms drop constraint if exists rooms_countdown_to_check;
alter table public.rooms add constraint rooms_countdown_to_check check (countdown_to in ('turn','vote'));

alter table public.room_players add column if not exists color text;
alter table public.room_players add column if not exists inactive_since timestamptz;
alter table public.room_players drop constraint if exists room_players_color_check;
alter table public.room_players add constraint room_players_color_check
  check (color is null or color in ('#ef5350','#42a5f5','#66bb6a','#ffca28','#ab47bc','#ec407a','#8d6e63','#f5f5f5'));
create unique index if not exists room_players_room_color_unique on public.room_players(room_id,color) where color is not null;

do $$
declare p record; v_color text;
begin
  for p in select id,room_id from public.room_players where color is null order by room_id,joined_at,id loop
    select palette.color into v_color
    from (values
      ('#ef5350',1),('#42a5f5',2),('#66bb6a',3),('#ffca28',4),
      ('#ab47bc',5),('#ec407a',6),('#8d6e63',7),('#f5f5f5',8)
    ) as palette(color,sort_order)
    where not exists(select 1 from public.room_players existing where existing.room_id=p.room_id and existing.color=palette.color)
    order by palette.sort_order limit 1;
    if v_color is null then raise exception 'No available player colors in room %',p.room_id; end if;
    update public.room_players set color=v_color where id=p.id;
  end loop;
end $$;
alter table public.room_players alter column color set not null;

alter table public.room_reactions drop constraint if exists room_reactions_reaction_check;
update public.room_reactions set reaction='like' where reaction='+';
update public.room_reactions set reaction='dislike' where reaction='-';
delete from public.room_reactions where reaction='=';
alter table public.room_reactions add constraint room_reactions_reaction_check check (reaction in ('like','dislike'));

create or replace function public._assign_room_player_color() returns trigger
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_color text;
begin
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
drop trigger if exists room_players_assign_color on public.room_players;
create trigger room_players_assign_color before insert on public.room_players
for each row execute function public._assign_room_player_color();

create or replace function public.room_heartbeat(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare p public.room_players%rowtype;
begin
  select * into p from public.room_players where room_id=p_room and user_id=auth.uid() for update;
  if not found then raise exception 'Join the room first'; end if;
  if p.inactive_since is not null and p.inactive_since<=now()-interval '10 seconds' then
    perform public._remove_room_player(p_room,p.id,'offline');
    return;
  end if;
  insert into public.room_presence(player_id,room_id,user_id,last_seen_at)
  values(p.id,p.room_id,p.user_id,now())
  on conflict(player_id) do update set room_id=excluded.room_id,user_id=excluded.user_id,last_seen_at=excluded.last_seen_at;
  update public.room_players set inactive_since=null where id=p.id and inactive_since is not null;
end $$;

create or replace function public.mark_room_player_inactive(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
begin
  update public.room_players set inactive_since=coalesce(inactive_since,now())
  where room_id=p_room and user_id=auth.uid();
  if not found then raise exception 'Join the room first'; end if;
end $$;

create or replace function public.expire_disconnected_players(p_room uuid) returns integer
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare p record; v_removed integer:=0;
begin
  perform 1 from public.rooms where id=p_room for update;
  if not found or not public.is_room_member(p_room) then raise exception 'Join the room first'; end if;
  update public.room_players rp
  set inactive_since=coalesce(rp.inactive_since,now())
  where rp.room_id=p_room and not rp.is_bot and rp.user_id is not null and rp.inactive_since is null
    and not exists(select 1 from public.room_presence presence where presence.player_id=rp.id and presence.last_seen_at>=now()-interval '15 seconds');
  for p in
    select rp.id from public.room_players rp
    where rp.room_id=p_room and not rp.is_bot and rp.user_id is not null
      and rp.inactive_since<=now()-interval '10 seconds'
    order by rp.joined_at
    for update of rp
  loop
    if public._remove_room_player(p_room,p.id,'offline') then v_removed:=v_removed+1; end if;
  end loop;
  return v_removed;
end $$;

create or replace function public.begin_turn(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype;
begin
  select * into r from public.rooms where id=p_room for update;
  if r.phase<>'countdown' or r.turn_ends_at>now() then return; end if;
  select * into s from public.room_settings where room_id=p_room;
  if r.countdown_to='vote' then
    update public.rooms set phase='voting',countdown_to='turn',turn_ends_at=now()+make_interval(secs=>s.vote_seconds) where id=p_room;
  else
    update public.rooms set phase='clue',countdown_to='turn',turn_ends_at=now()+make_interval(secs=>s.turn_seconds) where id=p_room;
  end if;
end $$;

create or replace function public._advance_turn(p_room uuid,p_timeout boolean default false) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; p public.room_players%rowtype; v_next integer; v_len integer;
begin
  select * into r from public.rooms where id=p_room for update;
  if r.status<>'playing' or r.phase<>'clue' then return; end if;
  select * into s from public.room_settings where room_id=p_room;
  if not p_timeout and not public.is_room_owner(p_room) and not exists(select 1 from public.room_players where id=r.current_player_id and (user_id=auth.uid() or is_bot) and public.is_room_member(p_room)) then raise exception 'Not your turn'; end if;
  if p_timeout and r.turn_ends_at>now() then raise exception 'Turn has not ended'; end if;
  if p_timeout then
    select * into p from public.room_players where id=r.current_player_id and room_id=p_room;
    if found and not p.is_bot then
      insert into public.room_messages(room_id,player_id,user_id,nickname,body,kind,round_no)
      values(p_room,p.id,p.user_id,p.nickname,'Я пожалуй промолчу','clue',r.current_round);
    end if;
  end if;
  v_next:=r.turn_pos+1; v_len:=coalesce(array_length(r.turn_order,1),0);
  if v_next<=v_len then
    update public.rooms set turn_pos=v_next,current_player_id=turn_order[v_next],turn_ends_at=now()+make_interval(secs=>s.turn_seconds),phase='clue',countdown_to='turn' where id=p_room;
    return;
  end if;
  if r.current_round>=s.vote_after_rounds then
    update public.rooms set phase='countdown',countdown_to='vote',current_player_id=null,turn_ends_at=now()+interval '3 seconds' where id=p_room;
  else
    insert into public.room_messages(room_id,nickname,body,kind,round_no) values(p_room,'Gizmo','Раунд '||(r.current_round+1)::text,'system',r.current_round+1);
    update public.rooms set current_round=current_round+1,turn_pos=1,current_player_id=turn_order[1],
      turn_ends_at=now()+make_interval(secs=>s.turn_seconds),phase='clue',countdown_to='turn' where id=p_room;
  end if;
end $$;

create or replace function public._resolve_vote(p_room uuid,p_timeout boolean default false) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare r public.rooms%rowtype; s public.room_settings%rowtype; v_required integer; v_done integer; v_target uuid; v_top integer; v_second integer; v_spy boolean:=false; v_alive integer; v_order uuid[];
begin
  select * into r from public.rooms where id=p_room for update;
  if r.status<>'playing' or r.phase<>'voting' then return; end if;
  if p_timeout and (r.turn_ends_at is null or r.turn_ends_at>now()) then return; end if;
  select count(*) into v_required from public.room_players where room_id=p_room and not is_moderator and not is_eliminated and not is_bot;
  select count(*) into v_done from public.room_votes where room_id=p_room and round_no=r.current_round;
  if v_done<v_required and not p_timeout then return; end if;
  select target_id,count(*) into v_target,v_top from public.room_votes where room_id=p_room and round_no=r.current_round group by target_id order by count(*) desc limit 1;
  select count(*) into v_second from public.room_votes where room_id=p_room and round_no=r.current_round group by target_id order by count(*) desc offset 1 limit 1;
  if v_target is not null and coalesce(v_top,0)>coalesce(v_second,0) then
    update public.room_players set is_eliminated=true where id=v_target;
    select exists(select 1 from public.room_secrets where room_id=p_room and player_id=v_target and role='spy') into v_spy;
  end if;
  select count(*) into v_alive from public.room_players where room_id=p_room and not is_moderator and not is_eliminated;
  if coalesce(v_spy,false) or v_alive<=2 then
    update public.rooms set status='finished',phase='results',winner=case when v_spy then 'players' else 'spy' end,current_player_id=null,turn_ends_at=null where id=p_room;
    insert into public.room_messages(room_id,nickname,body,kind) values(p_room,'Gizmo','Игра окончена','system');
    return;
  end if;
  select * into s from public.room_settings where room_id=p_room;
  select array_agg(id order by joined_at) into v_order from public.room_players where room_id=p_room and not is_moderator and not is_eliminated;
  insert into public.room_messages(room_id,nickname,body,kind,round_no) values(p_room,'Gizmo','Раунд '||(r.current_round+1)::text,'system',r.current_round+1);
  update public.rooms set current_round=current_round+1,turn_order=v_order,turn_pos=1,current_player_id=v_order[1],
    turn_ends_at=now()+make_interval(secs=>s.turn_seconds),phase='clue',countdown_to='turn' where id=p_room;
end $$;

create or replace function public.restart_room(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
begin
  if not public.is_room_owner(p_room) or (select status from public.rooms where id=p_room)<>'finished' then raise exception 'Only the owner can restart a finished game'; end if;
  delete from public.room_secrets where room_id=p_room;
  delete from public.room_votes where room_id=p_room;
  delete from public.room_game_words where room_id=p_room;
  update public.room_players set is_ready=is_bot,is_moderator=coalesce(id=(select moderator_player_id from public.room_settings where room_id=p_room),false),is_eliminated=false where room_id=p_room;
  update public.rooms set status='lobby',phase='setup',countdown_to='turn',current_round=0,turn_order='{}',turn_pos=0,current_player_id=null,turn_ends_at=null,moderator_uid=null,winner=null where id=p_room;
end $$;

create or replace function public.set_room_reaction(p_room uuid,p_message uuid,p_reaction text) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_user uuid:=auth.uid();
begin
  if p_reaction not in ('like','dislike') or not public.is_room_member(p_room) then raise exception 'Invalid reaction'; end if;
  if not exists(select 1 from public.room_messages where id=p_message and room_id=p_room) then raise exception 'Message not found'; end if;
  insert into public.room_reactions(message_id,room_id,user_id,reaction) values(p_message,p_room,v_user,p_reaction)
  on conflict(message_id,user_id) do update set reaction=excluded.reaction;
end $$;

create or replace function public.set_room_player_color(p_room uuid,p_color text) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_player uuid;
begin
  if p_color not in ('#ef5350','#42a5f5','#66bb6a','#ffca28','#ab47bc','#ec407a','#8d6e63','#f5f5f5') then
    raise exception 'Invalid player color';
  end if;
  perform 1 from public.rooms where id=p_room and status='lobby' for update;
  if not found then raise exception 'Colors can only be changed in the lobby'; end if;
  select id into v_player from public.room_players where room_id=p_room and user_id=auth.uid() for update;
  if not found then raise exception 'Join the room first'; end if;
  if exists(select 1 from public.room_players where room_id=p_room and color=p_color and id<>v_player) then
    raise exception 'That color is already taken';
  end if;
  update public.room_players set color=p_color where id=v_player;
end $$;

revoke all on function public._assign_room_player_color(),public.set_room_player_color(uuid,text),public.mark_room_player_inactive(uuid) from public,anon;
grant execute on function public.room_heartbeat(uuid),public.mark_room_player_inactive(uuid),public.expire_disconnected_players(uuid),public.set_room_player_color(uuid,text) to authenticated;
revoke all on function public._advance_turn(uuid,boolean),public._resolve_vote(uuid,boolean) from public,anon,authenticated;
grant execute on function public.begin_turn(uuid),public.set_room_reaction(uuid,uuid,text),public.restart_room(uuid) to authenticated;

commit;
