do $$
declare
  v_default text;
  v_not_null boolean;
  v_creator_function text;
  v_join_function text;
  v_bot_function text;
  v_settings_function text;
  v_restart_function text;
begin
  select pg_get_expr(d.adbin,d.adrelid),a.attnotnull
  into v_default,v_not_null
  from pg_attribute a
  join pg_class c on c.oid=a.attrelid
  join pg_namespace n on n.oid=c.relnamespace
  left join pg_attrdef d on d.adrelid=a.attrelid and d.adnum=a.attnum
  where n.nspname='public' and c.relname='room_players' and a.attname='is_moderator';

  if v_default is distinct from 'false' or not coalesce(v_not_null,false) then
    raise exception 'room_players.is_moderator must have DEFAULT false and NOT NULL (default: %, not_null: %)',v_default,v_not_null;
  end if;

  if exists(select 1 from public.room_players where is_moderator is null) then
    raise exception 'room_players.is_moderator contains NULL values';
  end if;

  v_creator_function:=pg_get_functiondef('public.create_room(text,text)'::regprocedure);
  if position('is_ready,is_moderator) values(v_room,auth.uid(),v_name,p_avatar,false,true)' in v_creator_function)=0 then
    raise exception 'create_room must explicitly mark the room creator as moderator';
  end if;

  v_join_function:=pg_get_functiondef('public.join_room(text,text,text)'::regprocedure);
  if position('avatar,is_moderator) values(r.id,auth.uid(),v_name,p_avatar,false)' in v_join_function)=0 then
    raise exception 'join_room must explicitly add ordinary players as non-moderators';
  end if;

  v_bot_function:=pg_get_functiondef('public.add_test_bot(uuid)'::regprocedure);
  if position('is_ready,is_moderator) values(p_room,v_name,true,true,false)' in v_bot_function)=0 then
    raise exception 'add_test_bot must explicitly add bots as non-moderators';
  end if;

  v_settings_function:=pg_get_functiondef('public.update_room_settings(uuid,integer,text,uuid,text,integer,integer,integer)'::regprocedure);
  if position('is_moderator=coalesce(id=p_moderator,false)' in v_settings_function)=0 then
    raise exception 'update_room_settings must use false when no moderator is selected';
  end if;

  v_restart_function:=pg_get_functiondef('public.restart_room(uuid)'::regprocedure);
  if position('is_moderator=coalesce(id=(select moderator_player_id' in v_restart_function)=0 then
    raise exception 'restart_room must use false when no moderator is selected';
  end if;
end $$;
