-- Alıcam.com veritabanı şeması (PostgreSQL + PostGIS)
-- FAZ 1: çekirdek akış, LLM asistanı, CNN doğrulama
-- FAZ 2: ödeme havuzu, rozetler, öneri sistemi, teklif olasılığı

CREATE EXTENSION IF NOT EXISTS postgis;

-- ---------- ENUM tipleri ----------
CREATE TYPE user_role           AS ENUM ('USER', 'ADMIN');
-- Sıra önemlidir (iyiden kötüye): Sıfır, Kutulu İkinci El, Az Kullanılmış, Kozmetik Kusurlu
CREATE TYPE product_condition   AS ENUM ('NEW', 'BOXED_USED', 'LIGHTLY_USED', 'COSMETIC_FLAW');
CREATE TYPE delivery_preference AS ENUM ('IN_PERSON', 'SHIPPING', 'BOTH');
CREATE TYPE request_status      AS ENUM ('OPEN', 'MATCHED', 'COMPLETED', 'CANCELLED', 'EXPIRED');
CREATE TYPE offer_status        AS ENUM ('VERIFYING', 'IN_REVIEW', 'BLOCKED', 'PENDING',
                                         'COUNTER_OFFERED', 'ACCEPTED', 'REJECTED', 'WITHDRAWN');
CREATE TYPE negotiation_status  AS ENUM ('PENDING', 'ACCEPTED', 'REJECTED', 'SUPERSEDED');
CREATE TYPE image_check_status  AS ENUM ('PENDING', 'VERIFIED', 'UNCERTAIN', 'REJECTED');
CREATE TYPE case_source         AS ENUM ('USER_REPORT', 'AI_IMAGE');
CREATE TYPE case_status         AS ENUM ('OPEN', 'APPROVED', 'REMOVED', 'DISMISSED');
CREATE TYPE notification_type   AS ENUM ('NEW_OFFER', 'COUNTER_OFFER', 'OFFER_ACCEPTED', 'OFFER_REJECTED',
                                         'IMAGE_RESULT', 'NEW_MESSAGE', 'MATCH_SUGGESTION', 'BADGE_AWARDED');
CREATE TYPE interaction_type    AS ENUM ('VIEW', 'SEARCH', 'OFFER_MADE');
CREATE TYPE payment_status      AS ENUM ('PENDING', 'HELD', 'RELEASED', 'DISPUTED', 'REFUNDED', 'CANCELLED');

-- ---------- FAZ 1 ----------
CREATE TABLE users (
    id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    full_name     VARCHAR(120) NOT NULL,
    email         VARCHAR(255) NOT NULL UNIQUE,
    password_hash VARCHAR(100) NOT NULL,
    phone         VARCHAR(20),
    city          VARCHAR(60),
    district      VARCHAR(60),
    location      GEOGRAPHY(Point, 4326),
    trust_score   DECIMAL(2,1) CHECK (trust_score BETWEEN 1.0 AND 5.0), -- NULL: henüz puan yok
    role          user_role    NOT NULL DEFAULT 'USER',
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT now()
);

CREATE TABLE categories (
    id        SERIAL PRIMARY KEY,
    parent_id INTEGER REFERENCES categories(id),
    name      VARCHAR(80)  NOT NULL,
    slug      VARCHAR(100) NOT NULL UNIQUE
);

CREATE TABLE buyer_requests (
    id                   BIGSERIAL PRIMARY KEY,
    buyer_id             UUID    NOT NULL REFERENCES users(id),
    category_id          INTEGER NOT NULL REFERENCES categories(id),
    title                VARCHAR(150) NOT NULL,
    description          TEXT,
    max_budget           DECIMAL(12,2) NOT NULL CHECK (max_budget > 0),
    desired_condition    product_condition   NOT NULL, -- kabul edilen en düşük durum
    delivery_preference  delivery_preference NOT NULL,
    location             GEOGRAPHY(Point, 4326),
    ai_extracted_tags    JSONB,
    ai_offer_probability DECIMAL(5,2) CHECK (ai_offer_probability BETWEEN 0 AND 100), -- Faz 2
    status               request_status NOT NULL DEFAULT 'OPEN',
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at           TIMESTAMPTZ,
    CHECK (expires_at > created_at)
);

CREATE TABLE request_favorites (
    user_id    UUID   NOT NULL REFERENCES users(id),
    request_id BIGINT NOT NULL REFERENCES buyer_requests(id),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, request_id)
);

CREATE TABLE seller_offers (
    id                BIGSERIAL PRIMARY KEY,
    request_id        BIGINT NOT NULL REFERENCES buyer_requests(id),
    seller_id         UUID   NOT NULL REFERENCES users(id),
    offered_price     DECIMAL(12,2) NOT NULL CHECK (offered_price > 0),
    agreed_price      DECIMAL(12,2) CHECK (agreed_price > 0),
    product_condition product_condition NOT NULL,
    description       TEXT,
    status            offer_status NOT NULL DEFAULT 'VERIFYING',
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (status <> 'ACCEPTED' OR agreed_price IS NOT NULL)
);

CREATE TABLE offer_negotiations (
    id          BIGSERIAL PRIMARY KEY,
    offer_id    BIGINT NOT NULL REFERENCES seller_offers(id),
    proposed_by UUID   NOT NULL REFERENCES users(id),
    amount      DECIMAL(12,2) NOT NULL CHECK (amount > 0),
    status      negotiation_status NOT NULL DEFAULT 'PENDING',
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE offer_images (
    id                    BIGSERIAL PRIMARY KEY,
    offer_id              BIGINT NOT NULL REFERENCES seller_offers(id),
    image_url             VARCHAR(500) NOT NULL,
    check_status          image_check_status NOT NULL DEFAULT 'PENDING',
    object_match_score    DECIMAL(4,3) CHECK (object_match_score BETWEEN 0 AND 1),
    real_photo_score      DECIMAL(4,3) CHECK (real_photo_score BETWEEN 0 AND 1),
    detected_object_label VARCHAR(80)
);

CREATE TABLE messages (
    id          BIGSERIAL PRIMARY KEY,
    offer_id    BIGINT NOT NULL REFERENCES seller_offers(id),
    sender_id   UUID   NOT NULL REFERENCES users(id),
    receiver_id UUID   NOT NULL REFERENCES users(id),
    content     TEXT   NOT NULL,
    is_read     BOOLEAN NOT NULL DEFAULT false,
    sent_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (sender_id <> receiver_id)
);

CREATE TABLE reviews (
    id               BIGSERIAL PRIMARY KEY,
    request_id       BIGINT NOT NULL REFERENCES buyer_requests(id),
    reviewer_id      UUID   NOT NULL REFERENCES users(id),
    reviewed_user_id UUID   NOT NULL REFERENCES users(id),
    rating           SMALLINT NOT NULL CHECK (rating BETWEEN 1 AND 5),
    comment          TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (request_id, reviewer_id),
    CHECK (reviewer_id <> reviewed_user_id)
);

CREATE TABLE notifications (
    id         BIGSERIAL PRIMARY KEY,
    user_id    UUID NOT NULL REFERENCES users(id),
    type       notification_type NOT NULL,
    payload    JSONB,
    is_read    BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Kullanıcı şikayetleri ve CNN'in emin olamadığı görseller tek kuyrukta toplanır
CREATE TABLE moderation_cases (
    id          BIGSERIAL PRIMARY KEY,
    source      case_source NOT NULL,
    reporter_id UUID   REFERENCES users(id),          -- yalnızca USER_REPORT
    request_id  BIGINT REFERENCES buyer_requests(id), -- hedef: ilan
    offer_id    BIGINT REFERENCES seller_offers(id),  -- veya teklif
    reason      TEXT,
    status      case_status NOT NULL DEFAULT 'OPEN',
    resolved_by UUID   REFERENCES users(id),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    resolved_at TIMESTAMPTZ,
    CHECK (num_nonnulls(request_id, offer_id) = 1),
    CHECK ((source = 'USER_REPORT') = (reporter_id IS NOT NULL))
);

-- ---------- FAZ 2 ----------
CREATE TABLE user_interactions (
    id             BIGSERIAL PRIMARY KEY,
    user_id        UUID NOT NULL REFERENCES users(id),
    request_id     BIGINT  REFERENCES buyer_requests(id),
    category_id    INTEGER REFERENCES categories(id),
    type           interaction_type NOT NULL,
    search_keyword VARCHAR(150),
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE payments (
    id           BIGSERIAL PRIMARY KEY,
    offer_id     BIGINT NOT NULL UNIQUE REFERENCES seller_offers(id),
    payer_id     UUID   NOT NULL REFERENCES users(id),
    payee_id     UUID   NOT NULL REFERENCES users(id),
    amount       DECIMAL(12,2) NOT NULL CHECK (amount > 0),
    provider_ref VARCHAR(120),
    status       payment_status NOT NULL DEFAULT 'PENDING',
    held_at      TIMESTAMPTZ,
    released_at  TIMESTAMPTZ,
    CHECK (payer_id <> payee_id)
);

CREATE TABLE badges (
    id          SERIAL PRIMARY KEY,
    code        VARCHAR(40) NOT NULL UNIQUE,
    name        VARCHAR(80) NOT NULL,
    description TEXT,
    rule_json   JSONB NOT NULL
);

CREATE TABLE user_badges (
    user_id    UUID    NOT NULL REFERENCES users(id),
    badge_id   INTEGER NOT NULL REFERENCES badges(id),
    awarded_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, badge_id)
);

-- ---------- İndeksler ----------
CREATE INDEX idx_users_location      ON users          USING GIST (location);
CREATE INDEX idx_requests_location   ON buyer_requests USING GIST (location);
CREATE INDEX idx_requests_listing    ON buyer_requests (status, category_id, created_at);
CREATE INDEX idx_offers_request      ON seller_offers  (request_id, status);
CREATE INDEX idx_negotiations_offer  ON offer_negotiations (offer_id, created_at);
CREATE INDEX idx_messages_offer      ON messages       (offer_id, sent_at);
CREATE INDEX idx_notifications_user  ON notifications  (user_id, is_read, created_at);
CREATE INDEX idx_cases_status        ON moderation_cases (status, created_at);

-- İş kuralları
-- Bir ilanda en fazla bir teklif kabul edilebilir
CREATE UNIQUE INDEX uq_one_accepted_offer ON seller_offers (request_id) WHERE status = 'ACCEPTED';
-- Bir satıcının aynı ilanda en fazla bir aktif teklifi olabilir
CREATE UNIQUE INDEX uq_one_active_offer ON seller_offers (request_id, seller_id)
    WHERE status IN ('VERIFYING', 'IN_REVIEW', 'PENDING', 'COUNTER_OFFERED', 'ACCEPTED');
-- Bir teklifte aynı anda en fazla bir bekleyen karşı teklif olabilir
CREATE UNIQUE INDEX uq_one_pending_counter ON offer_negotiations (offer_id) WHERE status = 'PENDING';
