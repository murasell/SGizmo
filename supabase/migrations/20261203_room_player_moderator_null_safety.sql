begin;

create or replace function public.update_room_settings(p_room uuid,p_max integer,p_host text,p_moderator uuid,p_mode text,p_seconds integer,p_vote_rounds integer,p_vote_seconds integer) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
declare v_humans integer; v_total integer; v_all_ready boolean; v_old_moderator uuid;
begin
  perform 1 from public.rooms where id=p_room and owner_uid=auth.uid() and status='lobby' for update;
  if not found then raise exception 'Only the room owner can change settings in a lobby'; end if;
  if p_max not between 4 and 8 or p_host not in ('player','bot','random') or p_mode not in ('chat','live') or p_seconds not between 15 and 60 or p_vote_rounds not between 1 and 4 or p_vote_seconds not between 15 and 30 then raise exception 'Invalid settings'; end if;
  if (select player_count from public.rooms where id=p_room)>p_max then raise exception 'Remove players before lowering the limit'; end if;
  select count(*),count(*) filter(where not is_bot) into v_total,v_humans from public.room_players where room_id=p_room;
  select moderator_player_id into v_old_moderator from public.room_settings where room_id=p_room;
  if v_total<4 or v_humans<2 then p_host:='bot'; p_moderator:=null;
  elsif p_host='player' and not exists(select 1 from public.room_players where id=p_moderator and room_id=p_room and not is_bot) then raise exception 'Choose a player to lead the game';
  elsif p_host='random' then
    if not exists(select 1 from public.room_players where id=v_old_moderator and room_id=p_room and not is_bot) or (select host_mode from public.room_settings where room_id=p_room)<>'random' then
      select id into p_moderator from public.room_players where room_id=p_room and not is_bot order by random() limit 1;
    else p_moderator:=v_old_moderator; end if;
  elsif p_host='bot' then p_moderator:=null;
  end if;
  update public.room_settings set max_players=p_max,host_mode=p_host,moderator_player_id=p_moderator,game_mode=p_mode,turn_seconds=p_seconds,vote_after_rounds=p_vote_rounds,vote_seconds=p_vote_seconds where room_id=p_room;
  update public.room_players set is_moderator=coalesce(id=p_moderator,false) where room_id=p_room;
  if v_old_moderator is distinct from p_moderator then delete from public.room_game_words where room_id=p_room; end if;
  select not exists(select 1 from public.room_players where room_id=p_room and not is_bot and not is_ready) into v_all_ready;
  if v_all_ready then perform public._start_game(p_room); end if;
end $$;

create or replace function public.restart_room(p_room uuid) returns void
language plpgsql security definer set search_path=public,auth,pg_temp as $$
begin
  if not public.is_room_owner(p_room) or (select status from public.rooms where id=p_room)<>'finished' then raise exception 'Only the owner can restart a finished game'; end if;
  delete from public.room_secrets where room_id=p_room;
  delete from public.room_votes where room_id=p_room;
  delete from public.room_game_words where room_id=p_room;
  update public.room_players set is_ready=is_bot,is_moderator=coalesce(id=(select moderator_player_id from public.room_settings where room_id=p_room),false),is_eliminated=false where room_id=p_room;
  update public.rooms set status='lobby',phase='setup',current_round=0,turn_order='{}',turn_pos=0,current_player_id=null,turn_ends_at=null,moderator_uid=null,winner=null where id=p_room;
end $$;

commit;
