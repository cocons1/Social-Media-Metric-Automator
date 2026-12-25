-- Example niches: replace with your own. Safe to re-run (conflicts are ignored).
-- keywords        : used as YouTube search queries AND to tag videos by text (accent-insensitive)
-- hashtags        : extra tags to match (no #)
-- tiktok_industries: TikTok Creative Center industry names, e.g. 'Beauty & Personal Care', 'Food & Beverage', 'Education', 'Health', 'Tech & Electronics'
-- regions         : null = every active YouTube region; use e.g. '{MX}' to save YouTube quota
-- Each keyword x region = one rotating YouTube search (100 quota units each; free quota 10,000/day).
insert into niches (slug, name, description, languages, regions, keywords, hashtags, tiktok_industries, youtube_duration) values
 ('example-cooking', 'Home cooking', 'Quick home recipes', '{en}', '{US}',
   array['easy dinner recipes','air fryer recipes','meal prep'], array['recipes','cooking'], array['Food & Beverage'], 'short'),
 ('example-personal-finance', 'Personal finance', 'Saving and investing basics', '{en}', '{US}',
   array['how to save money','investing for beginners'], array['personalfinance','investing'], '{}', 'short')
on conflict (slug) do nothing;

-- Optional watch lists (Facebook needs Pages; Instagram accounts are optional):
-- insert into niche_sources (niche_id, platform, kind, value)
-- select id, 'facebook', 'page', 'https://www.facebook.com/<public-page>' from niches where slug = 'example-cooking';
-- insert into niche_sources (niche_id, platform, kind, value)
-- select id, 'instagram', 'account', '<username>' from niches where slug = 'example-cooking';
select refresh_niche_links(60);
