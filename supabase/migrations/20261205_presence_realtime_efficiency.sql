begin;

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

commit;
