CREATE TABLE accounts (
    id BIGINT PRIMARY KEY,
    email VARCHAR(255) NOT NULL,
    balance NUMERIC(10, 2) DEFAULT 0 NOT NULL CHECK (balance >= 0),
    status TEXT DEFAULT 'active',
    UNIQUE (email, status)
);

CREATE TABLE posts (
    id BIGINT PRIMARY KEY,
    account_id BIGINT NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
    title TEXT DEFAULT 'untitled' CHECK (length(title) > 0)
);

CREATE INDEX posts_account ON posts (account_id);
CREATE INDEX posts_titled ON posts (title) WHERE title IS NOT NULL;

CREATE VIEW post_titles AS SELECT id, title FROM posts;
