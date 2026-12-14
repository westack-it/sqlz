CREATE TABLE events (
    id INTEGER PRIMARY KEY,
    kind TEXT NOT NULL,
    kind_upper TEXT GENERATED ALWAYS AS (upper(kind)) STORED
);
