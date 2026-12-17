-- Campaign Offers: free access claims, package discounts, flexible durations,
-- campaign end date/time, and max claim quota with automatic closing.

ALTER TABLE promotions ADD COLUMN IF NOT EXISTS offer_kind VARCHAR(24) NOT NULL DEFAULT 'discount';
ALTER TABLE promotions ADD COLUMN IF NOT EXISTS offer_original_amount_tsh INTEGER;
ALTER TABLE promotions ADD COLUMN IF NOT EXISTS offer_duration_value INTEGER;
ALTER TABLE promotions ADD COLUMN IF NOT EXISTS offer_duration_unit VARCHAR(16) NOT NULL DEFAULT 'days';
ALTER TABLE promotions ADD COLUMN IF NOT EXISTS offer_max_claims INTEGER;
ALTER TABLE promotions ADD COLUMN IF NOT EXISTS offer_claims_count INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS promotion_claims (
  id SERIAL PRIMARY KEY,
  promotion_id INTEGER NOT NULL REFERENCES promotions(id) ON DELETE CASCADE,
  user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
  external_id VARCHAR(64) NOT NULL,
  device_id TEXT,
  claim_kind VARCHAR(24) NOT NULL DEFAULT 'free',
  payment_id INTEGER,
  granted_interval TEXT,
  expires_at TIMESTAMPTZ,
  claimed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (promotion_id, external_id)
);

CREATE INDEX IF NOT EXISTS idx_promotion_claims_promo_id
  ON promotion_claims (promotion_id);

CREATE INDEX IF NOT EXISTS idx_promotion_claims_user_id
  ON promotion_claims (user_id);
