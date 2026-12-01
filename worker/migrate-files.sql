-- 01/12: photos and files in messages (both ways). Run once:
--   npx wrangler d1 execute kids-talk --remote --file migrate-files.sql
ALTER TABLE messages ADD COLUMN file TEXT;
ALTER TABLE messages ADD COLUMN file_name TEXT;
ALTER TABLE messages ADD COLUMN file_kind TEXT;
ALTER TABLE messages ADD COLUMN file_size INTEGER;
