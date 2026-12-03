do $$
declare
  v_countdown_default text;
  v_countdown_not_null boolean;
  v_color_not_null boolean;
  v_color_function text;
  v_heartbeat_function text;
  v_inactive_function text;
  v_expire_function text;
  v_begin_function text;
  v_advance_function text;
  v_vote_function text;
  v_reaction_function text;
  v_restart_function text;
begin
  select pg_get_expr(d.adbin,d.adrelid),a.attnotnull
  into v_countdown_default,v_countdown_not_null
  from pg_attribute a
  join pg_class c on c.oid=a.attrelid
  join pg_namespace n on n.oid=c.relnamespace
  left join pg_attrdef d on d.adrelid=a.attrelid and d.adnum=a.attnum
  where n.nspname='public' and c.relname='rooms' and a.attname='countdown_to';
  if coalesce(v_countdown_default,'') not like '%turn%' or not coalesce(v_countdown_not_null,false) then
    raise exception 'rooms.countdown_to must default to turn and be NOT NULL';
  end if;

  select a.attnotnull into v_color_not_null
  from pg_attribute a
  join pg_class c on c.oid=a.attrelid
  join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='public' and c.relname='room_players' and a.attname='color';
  if not coalesce(v_color_not_null,false) then
    raise exception 'room_players.color must be NOT NULL after backfill';
  end if;
  if not exists(select 1 from pg_indexes where schemaname='public' and indexname='room_players_room_color_unique') then
    raise exception 'Room colors must be unique';
  end if;
  if not exists(select 1 from pg_trigger where tgrelid='public.room_players'::regclass and tgname='room_players_assign_color' and not tgisinternal) then
    raise exception 'New room players must receive an available color';
  end if;

  if exists(select 1 from public.room_reactions where reaction not in ('like','dislike')) then
    raise exception 'Legacy reactions must be migrated to like/dislike';
  end if;
  v_reaction_function:=pg_get_functiondef('public.set_room_reaction(uuid,uuid,text)'::regprocedure);
  if position('p_reaction not in (''like'',''dislike'')' in v_reaction_function)=0 then
    raise exception 'Reaction RPC must accept only like/dislike';
  end if;

  v_color_function:=pg_get_functiondef('public.set_room_player_color(uuid,text)'::regprocedure);
  if position('That color is already taken' in v_color_function)=0 or position('status=''lobby''' in v_color_function)=0 then
    raise exception 'Color RPC must reject occupied colors and only run in a lobby';
  end if;

  v_heartbeat_function:=pg_get_functiondef('public.room_heartbeat(uuid)'::regprocedure);
  if position('inactive_since=null where id=p.id and inactive_since is not null' in v_heartbeat_function)=0
    or position('p.inactive_since<=now()-interval ''10 seconds''' in v_heartbeat_function)=0
    or position('_remove_room_player(p_room,p.id,''offline'')' in v_heartbeat_function)=0 then
    raise exception 'A returning player heartbeat must restore recent activity and remove expired players';
  end if;
  v_inactive_function:=pg_get_functiondef('public.mark_room_player_inactive(uuid)'::regprocedure);
  if position('coalesce(inactive_since,now())' in v_inactive_function)=0 then
    raise exception 'Inactive time must be preserved while a player is away';
  end if;
  v_expire_function:=pg_get_functiondef('public.expire_disconnected_players(uuid)'::regprocedure);
  if position('interval ''15 seconds''' in v_expire_function)=0
    or position('set inactive_since=coalesce(rp.inactive_since,now())' in v_expire_function)=0
    or position('rp.inactive_since<=now()-interval ''10 seconds''' in v_expire_function)=0 then
    raise exception 'Stale heartbeats must tolerate delays and then give a full 10-second grace period';
  end if;

  v_begin_function:=pg_get_functiondef('public.begin_turn(uuid)'::regprocedure);
  if position('r.countdown_to=''vote''' in v_begin_function)=0 or position('phase=''voting''' in v_begin_function)=0 then
    raise exception 'Vote countdown must lead into voting';
  end if;
  v_advance_function:=pg_get_functiondef('public._advance_turn(uuid,boolean)'::regprocedure);
  if position('countdown_to=''vote''' in v_advance_function)=0 or position('interval ''3 seconds''' in v_advance_function)=0
    or position('interval ''7 seconds''' in v_advance_function)>0 then
    raise exception 'Only voting should receive an inter-round 3-2-1 countdown';
  end if;
  v_vote_function:=pg_get_functiondef('public._resolve_vote(uuid,boolean)'::regprocedure);
  if position('phase=''clue''' in v_vote_function)=0 or position('phase=''countdown''' in v_vote_function)>0 then
    raise exception 'Voting results must proceed directly to the next turn';
  end if;

  v_restart_function:=pg_get_functiondef('public.restart_room(uuid)'::regprocedure);
  if position('countdown_to=''turn''' in v_restart_function)=0 then
    raise exception 'Restart must reset the countdown target';
  end if;
end $$;
