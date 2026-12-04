# Supabase setup for SGizmo

This schema must be installed before the website can create shared rooms.

1. In Supabase, open **Authentication → Sign In / Providers** and enable **Anonymous Sign-Ins**.
2. Open **SQL Editor → New query**.
3. Copy the full contents of `setup.sql`, paste them into the editor, and click **Run**.
4. Do not use or publish a `secret` or `service_role` key in the browser app.

The `publishable` key is intended for browser clients. Row-level security in this schema keeps room settings private before a game and hides each player's word and role from other players. Compressed profile avatars are visible only to members of the room.

For a new project, run the complete `setup.sql` script as above. For an existing project, run migrations in order from **SQL Editor → New query**, pasting the full contents of each file and clicking **Run**:

1. `migrations/20261126_lobby_game_updates.sql` (only if the project has not already applied it).
2. `migrations/20261126_room_visibility_and_host_selection.sql` (only if the project has not already applied it).
3. `migrations/20261127_gameplay_voting_and_roles.sql` (only if the project has not already applied it).
4. `migrations/20261128_gizmo_gameplay_and_narration.sql`.
5. `migrations/20261203_room_player_moderator_default.sql`.
6. `migrations/20261203_room_player_moderator_null_safety.sql`.
7. `migrations/20261204_lobby_game_improvements.sql`.
8. `migrations/20261205_presence_realtime_efficiency.sql`.
9. `migrations/20261206_spectators_vote_and_confession.sql`.

The migrations are transactional and safe to rerun. The moderator migrations repair `room_players.is_moderator` defaults, nullability, and nullable role comparisons in settings and restart flows. Verify them with `tests/room_player_moderator.sql`. The gameplay migration adds the in-game moderator setup phase, timeout fallback, retained round chat, timeout silence messages, and all-player confession. Verify the lobby/game improvements with `tests/lobby_game_improvements.sql`; these add selectable unoccupied player colors, like/dislike reactions, a 10-second offline removal window, and 3-2-1 countdowns only at game start and before voting. The presence-efficiency migration avoids emitting a player update for unchanged heartbeats. The spectator migration allows late arrivals during a game, marks them gray and keeps them out of active-player counts, turns, voting, and secret-word delivery. It also makes successful spy guesses explicitly award the spy the win. Verify it with `tests/spectators_vote_and_confession.sql`. Apply all SQL migrations before publishing the updated `app.js` and `index.html`.

When a player hides or closes the page, their roster card dims and they are removed after 10 seconds by another member's cleanup or their own next heartbeat. Stale-heartbeat detection tolerates 15 seconds without an update before dimming and starts a fresh 10-second grace period, avoiding false kicks from delayed browser timers or requests. Reconnecting within the grace period restores presence. If too few active players remain during a game, the game ends without a winner. When the owner leaves, ownership transfers to the earliest remaining human player; if none remain, the room is deleted.

The earlier visibility migration preserves existing room visibility values (only the default for new rooms changes). The gameplay migrations do not change application keys. Deploy the updated `app.js` alongside the existing `index.html` and assets after the SQL migration succeeds.
