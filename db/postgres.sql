-- схема PostgreSQL 16.
-- Драйвер исполняет именованные операции как транзакции, SELECT — на fenced primary.
-- Записи, учитываемые в RPO=0, коммитятся с synchronous_commit=remote_apply.
-- Один синхронный follower находится в другом ЦОД; конфигурация проверяется в тесте failover.

CREATE TABLE collection (
    user_id uuid NOT NULL,
    track_id text NOT NULL,
    liked_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, track_id)
);

CREATE TABLE dislikes (
    user_id uuid NOT NULL,
    track_id text NOT NULL,
    disliked_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, track_id)
);

CREATE TABLE reaction_requests (
    user_id uuid NOT NULL,
    idempotency_key uuid NOT NULL,
    track_id text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('LIKED', 'DISLIKED')),
    confirmed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, idempotency_key)
);
CREATE INDEX reaction_requests_expiry ON reaction_requests (confirmed_at);

CREATE TABLE reaction_outbox (
    signal_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id uuid NOT NULL,
    track_id text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('LIKED', 'DISLIKED')),
    shard smallint GENERATED ALWAYS AS (get_byte(uuid_send(user_id), 0) % 8) STORED,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    applied_at timestamptz
);
CREATE INDEX reaction_outbox_pending ON reaction_outbox (shard, signal_id) WHERE applied_at IS NULL;
CREATE INDEX reaction_outbox_expiry ON reaction_outbox (applied_at) WHERE applied_at IS NOT NULL;

CREATE TABLE recommendation_profiles (
    user_id uuid PRIMARY KEY,
    playback_starts bigint NOT NULL DEFAULT 0,
    playback_ms bigint NOT NULL DEFAULT 0,
    skips bigint NOT NULL DEFAULT 0,
    likes bigint NOT NULL DEFAULT 0,
    dislikes bigint NOT NULL DEFAULT 0,
    last_track_id text,
    last_event_at timestamptz,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE applied_playback (
    user_id uuid NOT NULL,
    event_id uuid NOT NULL,
    accepted_at timestamptz NOT NULL,
    applied_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, event_id)
);
CREATE INDEX applied_playback_expiry ON applied_playback (accepted_at);

-- ReadRecommendationState (4, C1). Профиль и исключения читаются одним снимком.
PREPARE read_recommendation_state(uuid) AS
SELECT p.playback_starts, p.playback_ms, p.skips, p.likes, p.dislikes, p.last_track_id,
       ARRAY(SELECT d.track_id FROM dislikes d WHERE d.user_id = u.user_id ORDER BY d.track_id) AS excluded
FROM (VALUES ($1)) AS u(user_id)
LEFT JOIN recommendation_profiles p USING (user_id);

-- SaveLike (9a, C3) и SaveDislike (9b, C4).
-- При конфликте ключа читается сохранённый исход. Другой трек или kind → HTTP 409.
-- INSERT ON CONFLICT сериализует конкурирующие запросы с тем же ключом.
CREATE FUNCTION save_reaction(p_user uuid, p_key uuid, p_track text, p_kind text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    prior reaction_requests%ROWTYPE;
    inserted boolean;
BEGIN
    INSERT INTO reaction_requests(user_id, idempotency_key, track_id, kind)
    VALUES (p_user, p_key, p_track, p_kind)
    ON CONFLICT (user_id, idempotency_key) DO NOTHING
    RETURNING true INTO inserted;

    IF inserted IS NOT TRUE THEN
        SELECT * INTO STRICT prior FROM reaction_requests
        WHERE user_id = p_user AND idempotency_key = p_key;
        IF prior.track_id <> p_track OR prior.kind <> p_kind THEN
            RAISE EXCEPTION 'idempotency key already used' USING ERRCODE = 'P0001';
        END IF;
        RETURN prior.kind;
    END IF;

    IF p_kind = 'LIKED' THEN
        INSERT INTO collection(user_id, track_id) VALUES (p_user, p_track)
        ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN RETURN p_kind; END IF;
    ELSE
        INSERT INTO dislikes(user_id, track_id) VALUES (p_user, p_track)
        ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN RETURN p_kind; END IF;
    END IF;

    INSERT INTO reaction_outbox(user_id, track_id, kind) VALUES (p_user, p_track, p_kind);
    RETURN p_kind;
END;
$$;
PREPARE save_like(uuid, uuid, text) AS SELECT save_reaction($1, $2, $3, 'LIKED');
PREPARE save_dislike(uuid, uuid, text) AS SELECT save_reaction($1, $2, $3, 'DISLIKED');

-- ReadCollection (9c, C3). Среди 101 строки первая сотня уходит клиенту.
-- Если есть 101-я строка, курсор следующей страницы — ID сотой строки.
PREPARE read_collection(uuid, text) AS
SELECT track_id
FROM collection
WHERE user_id = $1 AND ($2 IS NULL OR track_id > $2)
ORDER BY track_id LIMIT 101;

-- ApplyPlayback (12a, C2). dedup и обновление профиля имеют один межЦОД-коммит.
-- $4 — kind, $5 — playedMs (0 для START), $6 — occurredAt, $7 — trackId, $8 — endReason.
PREPARE apply_playback(uuid, uuid, timestamptz, text, integer, timestamptz, text, text) AS
WITH accepted AS (
    INSERT INTO applied_playback(user_id, event_id, accepted_at) VALUES ($1, $2, $3)
    ON CONFLICT DO NOTHING RETURNING user_id
)
INSERT INTO recommendation_profiles(user_id, playback_starts, playback_ms, skips, last_track_id, last_event_at)
SELECT user_id, ($4 = 'START')::int, $5, COALESCE(($8 = 'SKIP')::int, 0), $7, $6 FROM accepted
ON CONFLICT (user_id) DO UPDATE SET
    playback_starts = recommendation_profiles.playback_starts + EXCLUDED.playback_starts,
    playback_ms = recommendation_profiles.playback_ms + EXCLUDED.playback_ms,
    skips = recommendation_profiles.skips + EXCLUDED.skips,
    last_track_id = CASE WHEN recommendation_profiles.last_event_at IS NULL
        OR EXCLUDED.last_event_at >= recommendation_profiles.last_event_at
        THEN EXCLUDED.last_track_id ELSE recommendation_profiles.last_track_id END,
    last_event_at = GREATEST(recommendation_profiles.last_event_at, EXCLUDED.last_event_at),
    updated_at = clock_timestamp();

-- ApplyReactionBatch (12b, C3, C4). Один воркер на шард, до 100 сигналов в транзакции.
-- Вызывать SELECT в READ COMMITTED. Весь захват и применение откатываются вместе.
CREATE FUNCTION apply_reaction_batch(p_shard smallint)
RETURNS TABLE(signal bigint, queued_at timestamptz) LANGUAGE sql AS $$
    WITH picked AS (
        SELECT o.signal_id FROM reaction_outbox o
        WHERE o.shard = p_shard AND o.applied_at IS NULL
        ORDER BY o.signal_id LIMIT 100 FOR UPDATE SKIP LOCKED
    ), marked AS (
        UPDATE reaction_outbox o SET applied_at = clock_timestamp()
        FROM picked p WHERE o.signal_id = p.signal_id
        RETURNING o.signal_id, o.user_id, o.kind, o.recorded_at
    ), applied AS (
        INSERT INTO recommendation_profiles(user_id, likes, dislikes)
        SELECT user_id, count(*) FILTER (WHERE kind = 'LIKED'), count(*) FILTER (WHERE kind = 'DISLIKED')
        FROM marked GROUP BY user_id ORDER BY user_id
        ON CONFLICT (user_id) DO UPDATE SET
            likes = recommendation_profiles.likes + EXCLUDED.likes,
            dislikes = recommendation_profiles.dislikes + EXCLUDED.dislikes,
            updated_at = clock_timestamp()
        RETURNING user_id
    )
    SELECT m.signal_id, m.recorded_at FROM marked m JOIN applied a USING (user_id)
$$;
PREPARE apply_reaction_batch(smallint) AS SELECT * FROM apply_reaction_batch($1);

-- Очистку запускает планировщик PostgreSQL малыми порциями, по индексам времени.
-- Горизонт dedup 30 суток покрывает 7 суток журнала и 24 часа клиентских повторов.
-- Неочищенные сигналы outbox сохраняются до применения.

-- Пакетная очистка, одна транзакция на запрос. Периодичность подбирается под входной RPS.
PREPARE prune_playback_receipts(timestamptz, integer) AS
WITH expired AS (
    SELECT user_id, event_id FROM applied_playback
    WHERE accepted_at < $1 ORDER BY accepted_at LIMIT $2 FOR UPDATE SKIP LOCKED
)
DELETE FROM applied_playback p USING expired e
WHERE p.user_id = e.user_id AND p.event_id = e.event_id;

PREPARE prune_reaction_requests(timestamptz, integer) AS
WITH expired AS (
    SELECT user_id, idempotency_key FROM reaction_requests
    WHERE confirmed_at < $1 ORDER BY confirmed_at LIMIT $2 FOR UPDATE SKIP LOCKED
)
DELETE FROM reaction_requests r USING expired e
WHERE r.user_id = e.user_id AND r.idempotency_key = e.idempotency_key;

PREPARE prune_applied_outbox(timestamptz, integer) AS
WITH expired AS (
    SELECT signal_id FROM reaction_outbox
    WHERE applied_at < $1 ORDER BY applied_at LIMIT $2 FOR UPDATE SKIP LOCKED
)
DELETE FROM reaction_outbox o USING expired e WHERE o.signal_id = e.signal_id;
