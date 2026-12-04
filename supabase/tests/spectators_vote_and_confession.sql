do $$
declare
  v_default text;
  v_not_null boolean;
  v_index_predicate text;
  v_join text;
  v_count text;
  v_ready text;
  v_start text;
  v_moderator_game text;
  v_moderator_timeout text;
  v_color text;
  v_vote text;
  v_resolve text;
  v_word text;
  v_confess text;
  v_restart text;
begin
  select pg_get_expr(d.adbin,d.adrelid),a.attnotnull
  into v_default,v_not_null
  from pg_attribute a
  join pg_class c on c.oid=a.attrelid
  join pg_namespace n on n.oid=c.relnamespace
  left join pg_attrdef d on d.adrelid=a.attrelid and d.adnum=a.attnum
  where n.nspname='public' and c.relname='room_players' and a.attname='is_spectator';
  if not coalesce(v_not_null,false) or coalesce(v_default,'') not like '%false%' then
    raise exception 'is_spectator must default to false and be NOT NULL';
  end if;

  select pg_get_expr(i.indpred,i.indrelid) into v_index_predicate
  from pg_index i join pg_class c on c.oid=i.indexrelid
  where c.relname='room_players_room_color_unique';
  if v_index_predicate is null or position('777782' in v_index_predicate)=0 then
    raise exception 'Spectators must not consume a player color';
  end if;
  v_count:=pg_get_functiondef('public.update_room_player_count()'::regprocedure);
  if position('old.is_spectator is distinct from new.is_spectator' in v_count)=0 then
    raise exception 'Player count must change only when spectator status changes';
  end if;

  v_join:=pg_get_functiondef('public.join_room(text,text,text)'::regprocedure);
  if position('r.status not in (''lobby'',''playing'')' in v_join)=0
    or position('is_spectator,is_eliminated' in v_join)=0
    or position('''#777782''' in v_join)=0 then
    raise exception 'Players joining an active game must be recorded as gray spectators';
  end if;

  v_ready:=pg_get_functiondef('public.set_ready(uuid,boolean)'::regprocedure);
  v_start:=pg_get_functiondef('public._start_game(uuid)'::regprocedure);
  if position('not is_spectator' in v_ready)=0 or position('not is_spectator' in v_start)=0 then
    raise exception 'Spectators must not affect readiness or game setup';
  end if;
  v_moderator_game:=pg_get_functiondef('public.save_moderator_game(uuid,text,text,uuid)'::regprocedure);
  v_moderator_timeout:=pg_get_functiondef('public.resolve_expired_moderator_setup(uuid)'::regprocedure);
  if position('not is_spectator' in v_moderator_game)=0 or position('not is_spectator' in v_moderator_timeout)=0 then
    raise exception 'Spectators must not be assigned roles by the leader or timeout fallback';
  end if;

  v_color:=pg_get_functiondef('public.set_room_player_color(uuid,text)'::regprocedure);
  if position('not is_spectator' in v_color)=0 then
    raise exception 'Spectators must not select or reserve player colors';
  end if;

  v_vote:=pg_get_functiondef('public.vote_for(uuid,uuid)'::regprocedure);
  v_resolve:=pg_get_functiondef('public._resolve_vote(uuid,boolean)'::regprocedure);
  if position('not is_spectator' in v_vote)=0 or position('not p.is_spectator' in v_resolve)=0 then
    raise exception 'Spectators must not vote or be voting targets';
  end if;

  v_word:=pg_get_functiondef('public.get_my_game_word(uuid)'::regprocedure);
  if position('not p.is_spectator' in v_word)=0 then
    raise exception 'Spectators must not receive game words';
  end if;

  v_confess:=pg_get_functiondef('public.confess_spy(uuid,text)'::regprocedure);
  if position('v_correct:=coalesce' in v_confess)=0
    or position('v_role=''spy'' and v_correct then ''spy'' else ''players''' in v_confess)=0
    or position('v_player_word is null' in v_confess)=0 then
    raise exception 'Correct spy confessions must give the spy the win, with null words rejected';
  end if;

  v_restart:=pg_get_functiondef('public.restart_room(uuid)'::regprocedure);
  if position('is_eliminated=is_spectator' in v_restart)=0 then
    raise exception 'Spectators must remain excluded when a game is restarted';
  end if;
end $$;
