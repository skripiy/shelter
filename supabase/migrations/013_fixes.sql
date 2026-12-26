-- ================================================================
-- 013 — виправлення ігрової логіки та безпеки
--
--  1. Боти голосують у resolve_round перед підрахунком (а не на початку
--     раунду): Підлесник бачить голос ведучого, Параноїк — голоси людей.
--  2. resolve_round приймає номер раунду і блокує сесію (FOR UPDATE):
--     подвійний виклик більше не вибиває двох гравців.
--  3. Підсумок раунду: коли проголосували всі живі люди — будь-хто з
--     гравців; раніше — лише ведучий (примусово) і за наявності голосів.
--  4–5. Секрет гравця (player_secrets): лише власник бачить свої приховані
--     картки та діє від свого імені (голос, розкриття, старт, боти).
--  6. player_cards.session_id — для фільтра realtime по сесії.
--  8. set_epilogue видалено; службові _-функції закриті від anon.
--  11. Старт — мінімум 2 гравці; вибулий не розкриває карток.
--  12. Адмінка: запис контенту для користувача з app_metadata.role = 'admin'
--      (раніше політики вимагали service_role, і адмінка не могла зберігати).
-- ================================================================

-- ─── Секрети гравців ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS player_secrets (
  player_id UUID PRIMARY KEY REFERENCES game_players(id) ON DELETE CASCADE,
  secret    UUID NOT NULL DEFAULT gen_random_uuid()
);
ALTER TABLE player_secrets ENABLE ROW LEVEL SECURITY;   -- без політик: недоступна для anon
REVOKE ALL ON player_secrets FROM anon, authenticated;

INSERT INTO player_secrets (player_id)
SELECT id FROM game_players WHERE NOT is_bot
ON CONFLICT DO NOTHING;

-- Перевірка: гравець існує, людина, секрет збігається. Повертає рядок гравця.
CREATE OR REPLACE FUNCTION _auth_player(p_player_id UUID, p_secret UUID)
RETURNS game_players
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_player game_players;
BEGIN
  SELECT gp.* INTO v_player
  FROM game_players gp
  JOIN player_secrets ps ON ps.player_id = gp.id
  WHERE gp.id = p_player_id AND ps.secret = p_secret AND NOT gp.is_bot;
  IF NOT FOUND THEN RAISE EXCEPTION 'not_authorized'; END IF;
  RETURN v_player;
END;
$$;

-- ─── player_cards.session_id + приховування нерозкритих карток ───
ALTER TABLE player_cards ADD COLUMN IF NOT EXISTS session_id UUID REFERENCES game_sessions(id) ON DELETE CASCADE;
UPDATE player_cards pc SET session_id = gp.session_id
FROM game_players gp WHERE gp.id = pc.player_id AND pc.session_id IS NULL;
CREATE INDEX IF NOT EXISTS player_cards_session_idx ON player_cards(session_id);

DROP POLICY IF EXISTS "Players read own cards" ON player_cards;
CREATE POLICY "Read revealed cards" ON player_cards FOR SELECT USING (
  is_revealed
  OR EXISTS (SELECT 1 FROM game_sessions s WHERE s.id = player_cards.session_id AND s.status = 'finished')
);

-- Свої картки (у т.ч. приховані) — лише із секретом
CREATE OR REPLACE FUNCTION get_my_cards(p_player_id UUID, p_secret UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM _auth_player(p_player_id, p_secret);
  RETURN COALESCE((
    SELECT json_agg(json_build_object(
      'id', pc.id, 'player_id', pc.player_id, 'card_id', pc.card_id,
      'is_revealed', pc.is_revealed, 'revealed_round', pc.revealed_round,
      'card', json_build_object(
        'name', c.name, 'description', c.description,
        'category', json_build_object('name', cat.name, 'icon', cat.icon)
      )
    ) ORDER BY cat.sort_order)
    FROM player_cards pc
    JOIN cards c ON c.id = pc.card_id
    JOIN card_categories cat ON cat.id = c.category_id
    WHERE pc.player_id = p_player_id
  ), '[]'::json);
END;
$$;

-- ─── Створення / приєднання: повертаємо секрет ───────────────────
CREATE OR REPLACE FUNCTION create_game_session(p_nickname TEXT)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_chars        TEXT := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code         TEXT;
  v_catastrophe  UUID;
  v_shelter      UUID;
  v_session_id   UUID;
  v_player_id    UUID;
  v_secret       UUID;
  v_attempts     INT := 0;
  i              INT;
BEGIN
  IF p_nickname IS NULL OR length(trim(p_nickname)) = 0 THEN
    RAISE EXCEPTION 'nickname_required';
  END IF;

  LOOP
    v_code := '';
    FOR i IN 1..6 LOOP
      v_code := v_code || substr(v_chars, floor(random() * length(v_chars))::int + 1, 1);
    END LOOP;
    EXIT WHEN NOT EXISTS (SELECT 1 FROM game_sessions WHERE room_code = v_code);
    v_attempts := v_attempts + 1;
    IF v_attempts > 20 THEN RAISE EXCEPTION 'room_code_generation_failed'; END IF;
  END LOOP;

  SELECT id INTO v_catastrophe FROM catastrophes      WHERE is_active ORDER BY random() LIMIT 1;
  SELECT id INTO v_shelter     FROM shelter_templates WHERE is_active ORDER BY random() LIMIT 1;

  INSERT INTO game_sessions (catastrophe_id, shelter_id, room_code, status)
  VALUES (v_catastrophe, v_shelter, v_code, 'waiting')
  RETURNING id INTO v_session_id;

  INSERT INTO game_players (session_id, user_id, is_bot, nickname, sort_order)
  VALUES (v_session_id, auth.uid(), false, left(trim(p_nickname), 32), 0)
  RETURNING id INTO v_player_id;

  INSERT INTO player_secrets (player_id) VALUES (v_player_id) RETURNING secret INTO v_secret;

  RETURN json_build_object(
    'session_id', v_session_id, 'room_code', v_code,
    'player_id', v_player_id, 'secret', v_secret
  );
END;
$$;

CREATE OR REPLACE FUNCTION join_game_session(p_code TEXT, p_nickname TEXT)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code       TEXT := upper(trim(p_code));
  v_session    RECORD;
  v_player_id  UUID;
  v_secret     UUID;
  v_order      INT;
BEGIN
  IF p_nickname IS NULL OR length(trim(p_nickname)) = 0 THEN
    RAISE EXCEPTION 'nickname_required';
  END IF;
  IF v_code IS NULL OR length(v_code) = 0 THEN
    RAISE EXCEPTION 'code_required';
  END IF;

  -- FOR UPDATE: одночасні приєднання не отримають однаковий sort_order
  SELECT id, status INTO v_session FROM game_sessions WHERE room_code = v_code FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_session.status <> 'waiting' THEN RAISE EXCEPTION 'room_not_joinable'; END IF;

  IF EXISTS (
    SELECT 1 FROM game_players
    WHERE session_id = v_session.id AND lower(nickname) = lower(trim(p_nickname))
  ) THEN
    RAISE EXCEPTION 'nickname_taken';
  END IF;

  SELECT COALESCE(MAX(sort_order) + 1, 0) INTO v_order
  FROM game_players WHERE session_id = v_session.id;

  INSERT INTO game_players (session_id, user_id, is_bot, nickname, sort_order)
  VALUES (v_session.id, auth.uid(), false, left(trim(p_nickname), 32), v_order)
  RETURNING id INTO v_player_id;

  INSERT INTO player_secrets (player_id) VALUES (v_player_id) RETURNING secret INTO v_secret;

  RETURN json_build_object(
    'session_id', v_session.id, 'room_code', v_code,
    'player_id', v_player_id, 'secret', v_secret
  );
END;
$$;

-- ─── Боти в лобі: лише ведучий ───────────────────────────────────
DROP FUNCTION IF EXISTS add_bot_to_session(UUID, UUID);
DROP FUNCTION IF EXISTS remove_bot_from_session(UUID, UUID);

CREATE OR REPLACE FUNCTION add_bot_to_session(
  p_session_id     UUID,
  p_player_id      UUID,
  p_secret         UUID,
  p_personality_id UUID DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me          game_players;
  v_personality bot_personalities%ROWTYPE;
  v_sort_order  INTEGER;
  v_player_id   UUID;
BEGIN
  v_me := _auth_player(p_player_id, p_secret);
  IF v_me.session_id <> p_session_id OR v_me.sort_order <> 0 THEN
    RAISE EXCEPTION 'host_only';
  END IF;

  PERFORM 1 FROM game_sessions WHERE id = p_session_id AND status = 'waiting' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_waiting'; END IF;

  IF p_personality_id IS NOT NULL THEN
    IF EXISTS (
      SELECT 1 FROM game_players
      WHERE session_id = p_session_id AND bot_personality_id = p_personality_id
    ) THEN
      RAISE EXCEPTION 'personality_already_added';
    END IF;
    SELECT * INTO v_personality FROM bot_personalities WHERE id = p_personality_id AND is_active;
  ELSE
    SELECT bp.* INTO v_personality
    FROM bot_personalities bp
    WHERE bp.is_active
      AND bp.id NOT IN (
        SELECT bot_personality_id FROM game_players
        WHERE session_id = p_session_id AND is_bot AND bot_personality_id IS NOT NULL
      )
    ORDER BY random() LIMIT 1;
  END IF;

  IF v_personality.id IS NULL THEN RAISE EXCEPTION 'personality_not_found'; END IF;

  -- Ім'я бота не повинно збігатися з ніком людини (вибір у голосуванні — за ніком)
  IF EXISTS (
    SELECT 1 FROM game_players
    WHERE session_id = p_session_id AND lower(nickname) = lower(v_personality.name)
  ) THEN
    RAISE EXCEPTION 'nickname_taken';
  END IF;

  SELECT COALESCE(MAX(sort_order), 0) + 1 INTO v_sort_order
  FROM game_players WHERE session_id = p_session_id;

  INSERT INTO game_players (session_id, is_bot, bot_personality_id, nickname, sort_order)
  VALUES (p_session_id, true, v_personality.id, v_personality.name, v_sort_order)
  RETURNING id INTO v_player_id;

  RETURN json_build_object(
    'player_id', v_player_id, 'nickname', v_personality.name,
    'style', v_personality.style, 'description', v_personality.description
  );
END;
$$;

CREATE OR REPLACE FUNCTION remove_bot_from_session(
  p_session_id UUID,
  p_player_id  UUID,
  p_secret     UUID,
  p_bot_id     UUID
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me game_players;
BEGIN
  v_me := _auth_player(p_player_id, p_secret);
  IF v_me.session_id <> p_session_id OR v_me.sort_order <> 0 THEN
    RAISE EXCEPTION 'host_only';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM game_sessions WHERE id = p_session_id AND status = 'waiting') THEN
    RAISE EXCEPTION 'session_not_waiting';
  END IF;

  DELETE FROM game_players
  WHERE id = p_bot_id AND session_id = p_session_id AND is_bot = true;
  IF NOT FOUND THEN RAISE EXCEPTION 'bot_not_found'; END IF;

  RETURN json_build_object('ok', true);
END;
$$;

-- ─── Старт гри ───────────────────────────────────────────────────
DROP FUNCTION IF EXISTS start_game_session(UUID);

CREATE OR REPLACE FUNCTION start_game_session(p_session_id UUID, p_player_id UUID, p_secret UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me          game_players;
  v_status      TEXT;
  v_count       INT;
  v_new_shelter UUID;
BEGIN
  v_me := _auth_player(p_player_id, p_secret);
  IF v_me.session_id <> p_session_id OR v_me.sort_order <> 0 THEN
    RAISE EXCEPTION 'host_only';
  END IF;

  SELECT status INTO v_status FROM game_sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_found'; END IF;
  IF v_status <> 'waiting' THEN RAISE EXCEPTION 'already_started'; END IF;

  SELECT count(*) INTO v_count FROM game_players WHERE session_id = p_session_id;
  IF v_count < 2 THEN RAISE EXCEPTION 'not_enough_players'; END IF;

  -- Укриття: capacity суворо менше кількості гравців
  SELECT id INTO v_new_shelter
  FROM shelter_templates
  WHERE is_active AND capacity < v_count
  ORDER BY random() LIMIT 1;

  IF v_new_shelter IS NULL THEN
    SELECT id INTO v_new_shelter FROM shelter_templates
    WHERE is_active ORDER BY capacity ASC LIMIT 1;
  END IF;

  IF v_new_shelter IS NOT NULL THEN
    UPDATE game_sessions SET shelter_id = v_new_shelter WHERE id = p_session_id;
  END IF;

  -- По одній випадковій картці з кожної категорії кожному гравцю
  INSERT INTO player_cards (player_id, session_id, card_id)
  SELECT p.id, p_session_id,
         (SELECT c.id FROM cards c
          WHERE c.category_id = cat.id AND c.is_active
          ORDER BY random() LIMIT 1)
  FROM game_players p
  CROSS JOIN card_categories cat
  WHERE p.session_id = p_session_id
    AND EXISTS (SELECT 1 FROM cards c2 WHERE c2.category_id = cat.id AND c2.is_active);

  -- Боти відкривають одну випадкову картку в раунді 1
  UPDATE player_cards
  SET is_revealed = true, revealed_at = now(), revealed_round = 1
  WHERE id IN (
    SELECT DISTINCT ON (gp.id) pc.id
    FROM game_players gp
    JOIN player_cards pc ON pc.player_id = gp.id
    WHERE gp.session_id = p_session_id AND gp.is_bot
    ORDER BY gp.id, random()
  );

  UPDATE game_sessions SET status = 'active', current_round = 1 WHERE id = p_session_id;

  -- Боти голосують у resolve_round, після людей
  RETURN json_build_object('ok', true);
END;
$$;

-- ─── Розкриття картки ────────────────────────────────────────────
DROP FUNCTION IF EXISTS reveal_card(UUID, UUID);

CREATE OR REPLACE FUNCTION reveal_card(p_player_id UUID, p_secret UUID, p_card_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me    game_players;
  v_round INT;
BEGIN
  v_me := _auth_player(p_player_id, p_secret);
  IF v_me.is_eliminated THEN RAISE EXCEPTION 'player_eliminated'; END IF;

  SELECT current_round INTO v_round
  FROM game_sessions WHERE id = v_me.session_id AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_active'; END IF;

  IF EXISTS (
    SELECT 1 FROM player_cards WHERE player_id = p_player_id AND revealed_round = v_round
  ) THEN
    RAISE EXCEPTION 'already_revealed_this_round';
  END IF;

  UPDATE player_cards
  SET is_revealed = true, revealed_at = now(), revealed_round = v_round
  WHERE player_id = p_player_id AND card_id = p_card_id AND NOT is_revealed;
  IF NOT FOUND THEN RAISE EXCEPTION 'card_not_found'; END IF;

  RETURN json_build_object('ok', true, 'round', v_round);
END;
$$;

-- ─── Голосування ─────────────────────────────────────────────────
DROP FUNCTION IF EXISTS cast_vote(UUID, UUID, UUID);

CREATE OR REPLACE FUNCTION cast_vote(p_session_id UUID, p_voter_id UUID, p_secret UUID, p_target_id UUID)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me    game_players;
  v_round INT;
BEGIN
  v_me := _auth_player(p_voter_id, p_secret);
  IF v_me.session_id <> p_session_id THEN RAISE EXCEPTION 'not_authorized'; END IF;
  IF v_me.is_eliminated THEN RAISE EXCEPTION 'voter_eliminated'; END IF;
  IF p_target_id = p_voter_id THEN RAISE EXCEPTION 'cannot_vote_self'; END IF;

  SELECT current_round INTO v_round FROM game_sessions
  WHERE id = p_session_id AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_active'; END IF;

  IF NOT EXISTS (
    SELECT 1 FROM game_players
    WHERE id = p_target_id AND session_id = p_session_id AND NOT is_eliminated
  ) THEN
    RAISE EXCEPTION 'target_eliminated';
  END IF;

  INSERT INTO votes (session_id, round, voter_id, target_id)
  VALUES (p_session_id, v_round, p_voter_id, p_target_id)
  ON CONFLICT (session_id, round, voter_id)
  DO UPDATE SET target_id = EXCLUDED.target_id, created_at = now();

  RETURN json_build_object('ok', true, 'round', v_round);
END;
$$;

-- ─── Підсумок раунду ─────────────────────────────────────────────
DROP FUNCTION IF EXISTS resolve_round(UUID);

CREATE OR REPLACE FUNCTION resolve_round(p_session_id UUID, p_player_id UUID, p_secret UUID, p_round INT)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me         game_players;
  v_round      INT;
  v_capacity   INT;
  v_eliminated UUID;
  v_alive      INT;
  v_pending    INT;
  v_finished   BOOLEAN := false;
BEGIN
  v_me := _auth_player(p_player_id, p_secret);
  IF v_me.session_id <> p_session_id THEN RAISE EXCEPTION 'not_authorized'; END IF;

  -- Блокуємо сесію: паралельні виклики виконуються по черзі
  SELECT s.current_round, sh.capacity INTO v_round, v_capacity
  FROM game_sessions s
  LEFT JOIN shelter_templates sh ON sh.id = s.shelter_id
  WHERE s.id = p_session_id AND s.status = 'active'
  FOR UPDATE OF s;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_active'; END IF;

  -- Раунд уже підбито іншим викликом
  IF v_round <> p_round THEN
    RETURN json_build_object('stale', true, 'round', v_round);
  END IF;

  -- Скільки живих людей ще не проголосували
  SELECT count(*) INTO v_pending
  FROM game_players gp
  WHERE gp.session_id = p_session_id AND NOT gp.is_bot AND NOT gp.is_eliminated
    AND NOT EXISTS (
      SELECT 1 FROM votes v
      WHERE v.session_id = p_session_id AND v.round = v_round AND v.voter_id = gp.id
    );

  -- Поки не всі проголосували — підбити може лише ведучий (примусово)
  IF v_pending > 0 AND v_me.sort_order <> 0 THEN
    RAISE EXCEPTION 'not_all_voted';
  END IF;

  -- Боти голосують тепер, бачачи голоси людей
  PERFORM _bot_cast_votes(p_session_id, v_round);

  SELECT v.target_id INTO v_eliminated
  FROM votes v
  JOIN game_players p ON p.id = v.target_id AND NOT p.is_eliminated
  WHERE v.session_id = p_session_id AND v.round = v_round
  GROUP BY v.target_id
  ORDER BY count(*) DESC, random()
  LIMIT 1;

  IF v_eliminated IS NULL THEN RAISE EXCEPTION 'no_votes'; END IF;

  UPDATE game_players SET is_eliminated = true WHERE id = v_eliminated;

  SELECT count(*) INTO v_alive
  FROM game_players WHERE session_id = p_session_id AND NOT is_eliminated;

  IF v_capacity IS NULL OR v_alive <= v_capacity THEN
    v_finished := true;
    UPDATE game_players SET is_in_shelter = true
    WHERE session_id = p_session_id AND NOT is_eliminated;
    UPDATE game_sessions SET status = 'finished', finished_at = now() WHERE id = p_session_id;
    PERFORM _generate_epilogue(p_session_id);
  ELSE
    UPDATE game_sessions SET current_round = v_round + 1 WHERE id = p_session_id;

    -- Живі боти відкривають одну картку в новому раунді
    UPDATE player_cards
    SET is_revealed = true, revealed_at = now(), revealed_round = v_round + 1
    WHERE id IN (
      SELECT DISTINCT ON (gp.id) pc.id
      FROM game_players gp
      JOIN player_cards pc ON pc.player_id = gp.id
      WHERE gp.session_id = p_session_id AND gp.is_bot AND NOT gp.is_eliminated
        AND NOT pc.is_revealed
      ORDER BY gp.id, random()
    );
  END IF;

  RETURN json_build_object(
    'eliminated', v_eliminated,
    'alive',      v_alive,
    'finished',   v_finished,
    'round',      CASE WHEN v_finished THEN v_round ELSE v_round + 1 END
  );
END;
$$;

-- Підлесник: копіює голос ведучого-людини (раніше бот міг «копіювати» сам себе
-- чи іншого бота, якщо sort_order = 0 належав боту — тепер явно не бот).
CREATE OR REPLACE FUNCTION _bot_cast_votes(p_session_id UUID, p_round INTEGER)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_bot       RECORD;
  v_target_id UUID;
BEGIN
  FOR v_bot IN
    SELECT gp.id, bp.style
    FROM game_players gp
    JOIN bot_personalities bp ON bp.id = gp.bot_personality_id
    WHERE gp.session_id = p_session_id AND gp.is_bot AND NOT gp.is_eliminated
    ORDER BY gp.sort_order
  LOOP
    v_target_id := NULL;

    CASE v_bot.style
      WHEN 'paranoid' THEN
        SELECT v.target_id INTO v_target_id
        FROM votes v
        JOIN game_players gp ON gp.id = v.target_id AND NOT gp.is_eliminated
        WHERE v.session_id = p_session_id AND v.round = p_round AND v.target_id <> v_bot.id
        GROUP BY v.target_id
        ORDER BY count(*) DESC, random()
        LIMIT 1;

      WHEN 'flatterer' THEN
        SELECT v.target_id INTO v_target_id
        FROM votes v
        JOIN game_players host_p ON host_p.id = v.voter_id AND host_p.sort_order = 0 AND NOT host_p.is_bot
        WHERE v.session_id = p_session_id AND v.round = p_round AND v.target_id <> v_bot.id
        LIMIT 1;

      WHEN 'logical' THEN
        SELECT gp.id INTO v_target_id
        FROM game_players gp
        LEFT JOIN player_cards pc ON pc.player_id = gp.id AND pc.is_revealed
        LEFT JOIN cards c ON c.id = pc.card_id
        WHERE gp.session_id = p_session_id AND NOT gp.is_eliminated AND gp.id <> v_bot.id
        GROUP BY gp.id
        ORDER BY COALESCE(SUM(c.weight), 0) ASC, random()
        LIMIT 1;

      WHEN 'demagogue' THEN
        SELECT gp.id INTO v_target_id
        FROM game_players gp
        LEFT JOIN player_cards pc ON pc.player_id = gp.id AND pc.is_revealed
        WHERE gp.session_id = p_session_id AND NOT gp.is_eliminated AND gp.id <> v_bot.id
        GROUP BY gp.id
        ORDER BY COUNT(pc.id) DESC, random()
        LIMIT 1;

      ELSE
        NULL;
    END CASE;

    IF v_target_id IS NULL THEN
      SELECT id INTO v_target_id
      FROM game_players
      WHERE session_id = p_session_id AND NOT is_eliminated AND id <> v_bot.id
      ORDER BY random() LIMIT 1;
    END IF;

    IF v_target_id IS NOT NULL THEN
      INSERT INTO votes (session_id, round, voter_id, target_id)
      VALUES (p_session_id, p_round, v_bot.id, v_target_id)
      ON CONFLICT (session_id, round, voter_id)
      DO UPDATE SET target_id = EXCLUDED.target_id, created_at = now();
    END IF;
  END LOOP;
END;
$$;

DROP FUNCTION IF EXISTS set_epilogue(UUID, INT, TEXT);

-- ─── Права на функції ────────────────────────────────────────────
-- Службові функції: лише з інших SECURITY DEFINER-функцій
REVOKE EXECUTE ON FUNCTION _auth_player(UUID, UUID)        FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION _bot_cast_votes(UUID, INTEGER)  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION _generate_epilogue(UUID)        FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION update_updated_at()             FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION create_game_session(TEXT)                     TO anon, authenticated;
GRANT EXECUTE ON FUNCTION join_game_session(TEXT, TEXT)                 TO anon, authenticated;
GRANT EXECUTE ON FUNCTION get_my_cards(UUID, UUID)                      TO anon, authenticated;
GRANT EXECUTE ON FUNCTION add_bot_to_session(UUID, UUID, UUID, UUID)    TO anon, authenticated;
GRANT EXECUTE ON FUNCTION remove_bot_from_session(UUID, UUID, UUID, UUID) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION start_game_session(UUID, UUID, UUID)          TO anon, authenticated;
GRANT EXECUTE ON FUNCTION reveal_card(UUID, UUID, UUID)                 TO anon, authenticated;
GRANT EXECUTE ON FUNCTION cast_vote(UUID, UUID, UUID, UUID)             TO anon, authenticated;
GRANT EXECUTE ON FUNCTION resolve_round(UUID, UUID, UUID, INT)          TO anon, authenticated;

-- ─── Адмінка: доступ для користувача з роллю admin ───────────────
-- Роль ставиться вручну: UPDATE auth.users SET raw_app_meta_data =
--   raw_app_meta_data || '{"role":"admin"}' WHERE email = '...';
CREATE OR REPLACE FUNCTION is_admin()
RETURNS BOOLEAN
LANGUAGE sql STABLE
AS $$ SELECT COALESCE(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'admin' $$;

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['catastrophes','card_categories','cards','shelter_templates','bot_personalities'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Admin write %1$s" ON %1$I', t);
    EXECUTE format(
      'CREATE POLICY "Admin write %1$s" ON %1$I FOR ALL TO authenticated USING (is_admin()) WITH CHECK (is_admin())', t);
  END LOOP;
END $$;

-- Адмін бачить і неактивний контент та всі сесії
DROP POLICY IF EXISTS "Admin read all cards" ON player_cards;
CREATE POLICY "Admin read all cards" ON player_cards FOR SELECT TO authenticated USING (is_admin());

GRANT SELECT, INSERT, UPDATE, DELETE ON catastrophes, card_categories, cards, shelter_templates, bot_personalities TO authenticated;
GRANT DELETE ON game_sessions TO authenticated;
DROP POLICY IF EXISTS "Admin delete sessions" ON game_sessions;
CREATE POLICY "Admin delete sessions" ON game_sessions FOR DELETE TO authenticated USING (is_admin());

-- admin_stats — view від імені власника; лише для адміна
REVOKE ALL ON admin_stats FROM anon;
