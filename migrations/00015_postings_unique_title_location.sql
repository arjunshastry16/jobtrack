-- +goose Up
-- One posting per title and place: boards repeat the same opening under several ids.
ALTER TABLE postings ADD CONSTRAINT postings_watch_title_location_key UNIQUE (watch_id, title, location);

-- +goose Down
ALTER TABLE postings DROP CONSTRAINT postings_watch_title_location_key;
