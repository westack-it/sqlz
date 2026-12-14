CREATE TYPE mood AS ENUM ('calm', 'busy');
CREATE TABLE events (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind TEXT NOT NULL,
    kind_upper TEXT GENERATED ALWAYS AS (upper(kind)) STORED,
    mood mood
);
ALTER TABLE accounts ADD COLUMN created_at TIMESTAMPTZ DEFAULT now();
