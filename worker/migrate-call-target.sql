-- For a relay set up before the child could pick whom to call (Mẹ / Bố / Cả hai) and before video calls. Run once:
--   npx wrangler d1 execute kids-talk --remote --file migrate-call-target.sql
ALTER TABLE calls ADD COLUMN target TEXT;
ALTER TABLE push_subs ADD COLUMN who TEXT;
ALTER TABLE calls ADD COLUMN via TEXT;
