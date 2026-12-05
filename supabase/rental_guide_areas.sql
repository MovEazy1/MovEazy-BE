-- ─────────────────────────────────────────────────────────────────────────────
-- Rental guide: areas, priorities and learning (2026-12-02).
--
-- Not everything is commute. The guide now asks what matters to someone
-- (19 factors, Don't care · Nice · Important · Must → % weights that add to
-- 100, editable), profiles every area (societies, walkability, internal
-- traffic, cafes, greenery, schools, safety, quiet; notes and nearby
-- alternatives), and keeps learning from every like and dislike.
--
--   guide_area_profiles   one row per city area: 1–5 scores, tags, alternatives, notes,
--                         OpenStreetMap counts; the team edits them (CRM → Rental guide → Areas)
--   rental_guide_areas(city)        public: the profiles + a live count of gated societies in each
--   crm_guide_area_save(city,key,p) CRM staff: change an area (or add one)
--   deal_standard_rents.maintenance typical monthly maintenance for a society flat in that area
--
--   guide_profiles        one per person: their levels, preset (from the levels or their own
--                         edits), current weights (learnt), the plan (who, offices, flat, budget),
--                         their best areas, and the weights' history. Keyed by the browser's lead
--                         key; found from the CRM through lead_intake (number given), the client
--                         or the account.
--   guide_profile_save / guide_profile_get   the visitor (by lead key)
--   crm_guide_profile(client) / crm_guide_profiles(clients[])   CRM staff
--
--   Learning: every like / dislike — Steal Deals & Deal of the Day (deal_events), curated lists
--   and replies the team records (crm_shortlists), the app (listing_reactions), visit feedback
--   with reasons (building_tenant_tracks) — runs guide_learn: a liked flat's strong points gain
--   weight, a disliked flat's weak points gain weight, each dislike reason adds weight to its
--   factor; at most 8 points move per reaction; must-haves never drop below 5; total stays 100.
--   Same rule as MovEazy-FE/src/lib/guide/factors.js learn(). Each (flat, reaction, reasons)
--   counts once per person.
--
-- Re-runnable; seeds never overwrite the team's edits. Needs rental_guide.sql, deal_standards.sql,
-- lead_intake*.sql, crm_schema.sql, find_deals_tracking.sql, visits_schema.sql,
-- building_tenant_tracks.sql, society_cities.sql, multi_city.sql.
-- ─────────────────────────────────────────────────────────────────────────────
begin;

/* ── Areas ───────────────────────────────────────────────────────────────── */

create table if not exists public.guide_area_profiles (
  city         text not null,
  key          text not null check (key ~ '^[a-z0-9-]{2,40}$'),
  label        text not null check (length(label) between 2 and 60),
  lat          numeric not null,
  lng          numeric not null,
  km           numeric not null default 1.2 check (km between 0.3 and 6),
  scores       jsonb not null default '{}'::jsonb,
  osm          jsonb not null default '{}'::jsonb,
  tags         text[] not null default '{}',
  alternatives text[] not null default '{}',
  notes        text not null default '' check (length(notes) <= 1500),
  sort         int not null default 0,
  updated_at   timestamptz not null default now(),
  updated_by   text not null default '',
  primary key (city, key)
);
alter table public.guide_area_profiles enable row level security;
revoke all on public.guide_area_profiles from anon, authenticated;

insert into public.guide_area_profiles (city, key, label, lat, lng, km, scores, osm, tags, alternatives, notes, sort) values
  ('Bengaluru', 'hsr', 'HSR Layout', 12.9116, 77.6389, 1.8, '{"safety": 4, "cafes": 5, "walk": 4.0, "traffic": 3, "quiet": 3, "green": 4.5, "schools": 4.0}'::jsonb, '{"eat": 202, "shop": 59, "park": 34, "school": 33, "hospital": 21}'::jsonb, array['Cafes everywhere', 'Few gated societies', 'Startup crowd']::text[], array['silver', 'hosaroad', 'haralur', 'kasavanahalli', 'sarjapur']::text[], 'A planned layout with wide sector roads, parks and some of Bangalore''s busiest cafe streets. Most homes are independent houses, builder floors and small apartment blocks — there are not many gated societies. Want a gated community? Look at Silver County Road, Hosa Road, Haralur Road, Kasavanahalli or Sarjapur Road: 15–25 minutes'' drive from HSR on internal roads (Sarjapur Road itself is very congested).', 0),
  ('Bengaluru', 'koramangala', 'Koramangala', 12.9352, 77.6245, 1.8, '{"safety": 4, "cafes": 5, "walk": 4.5, "traffic": 2, "quiet": 2, "green": 4.0, "schools": 4.0}'::jsonb, '{"eat": 346, "shop": 105, "park": 32, "school": 34, "hospital": 22}'::jsonb, array['Food & nightlife hub', 'Few gated societies', 'Premium rents']::text[], array['hsr', 'btm', 'domlur', 'indiranagar']::text[], 'Bangalore''s food and startup heartland — dense with restaurants, cafes and pubs, and walkable inside the blocks. Homes are mostly older independent buildings and small apartments; gated societies are rare. Main roads (Sony World, Forum, Inner Ring Road) jam at office hours.', 1),
  ('Bengaluru', 'btm', 'BTM Layout', 12.9166, 77.6101, 1.8, '{"safety": 3, "cafes": 4.0, "walk": 3.5, "traffic": 2, "quiet": 2, "green": 3.5, "schools": 4.0}'::jsonb, '{"eat": 137, "shop": 67, "park": 20, "school": 48, "hospital": 20}'::jsonb, array['Budget-friendly', 'Lots of PGs & bachelor flats', 'Yellow Line metro']::text[], array['jpnagar', 'hsr', 'begur']::text[], 'Busy, budget-friendly and packed with eateries, PGs and bachelor-friendly flats. Next to Silk Board, so the main roads are crowded at peak hours; the Yellow Line metro now helps. Few large gated societies.', 2),
  ('Bengaluru', 'jpnagar', 'JP Nagar', 12.9063, 77.5857, 2.4, '{"safety": 4, "cafes": 4.0, "walk": 3.5, "traffic": 3, "quiet": 3, "green": 4.0, "schools": 4.0}'::jsonb, '{"eat": 153, "shop": 50, "park": 19, "school": 33, "hospital": 18}'::jsonb, array['Family-friendly', 'Metro access', 'Mix of apartments & houses']::text[], array['jayanagar', 'banashankari', 'kanakapura', 'bannerghatta']::text[], 'An established, family-friendly area spread over many phases, with good local markets, parks and eateries. A mix of independent houses and apartment complexes; metro on the Green Line and the new Pink Line nearby.', 3),
  ('Bengaluru', 'jayanagar', 'Jayanagar', 12.9299, 77.5826, 1.7, '{"safety": 5, "cafes": 4.0, "walk": 5, "traffic": 3, "quiet": 4, "green": 5, "schools": 5}'::jsonb, '{"eat": 182, "shop": 94, "park": 25, "school": 54, "hospital": 27}'::jsonb, array['Leafy & walkable', 'Great for families', 'Few gated societies']::text[], array['jpnagar', 'banashankari', 'btm']::text[], 'One of Bangalore''s best-planned old neighbourhoods: tree-lined, very walkable, safe, with the famous 4th Block shopping and food streets and lots of parks. Mostly independent houses; few gated societies. Green Line metro.', 4),
  ('Bengaluru', 'banashankari', 'Banashankari', 12.9255, 77.5468, 2.2, '{"safety": 4, "cafes": 3.0, "walk": 3.0, "traffic": 3, "quiet": 3, "green": 3.0, "schools": 3.0}'::jsonb, '{"eat": 38, "shop": 18, "park": 16, "school": 7, "hospital": 13}'::jsonb, array['Established residential', 'Metro access', 'Value for money']::text[], array['jayanagar', 'jpnagar', 'kanakapura']::text[], 'A large, established residential area with good local shops, temples and schools, and metro on the Green Line. Rents are usually a step below Jayanagar.', 5),
  ('Bengaluru', 'kanakapura', 'Kanakapura Road', 12.88, 77.556, 2.5, '{"safety": 4, "cafes": 2.0, "walk": 2.0, "traffic": 3, "quiet": 4, "green": 4.0, "schools": 2.5}'::jsonb, '{"eat": 35, "shop": 19, "park": 19, "school": 7, "hospital": 3}'::jsonb, array['Newer gated societies', 'Green & quieter', 'Metro to the city']::text[], array['jpnagar', 'banashankari']::text[], 'Newer apartment projects and big gated societies along the road, close to greenery and quieter than the inner city. Fewer cafes; the Green Line metro runs along it to the city.', 6),
  ('Bengaluru', 'bannerghatta', 'Bannerghatta Road', 12.888, 77.597, 1.2, '{"safety": 3, "cafes": 3.0, "walk": 2.5, "traffic": 2, "quiet": 3, "green": 3.0, "schools": 4.0}'::jsonb, '{"eat": 46, "shop": 21, "park": 11, "school": 19, "hospital": 6}'::jsonb, array['Many apartments & societies', 'Main road jams', 'Pink Line metro']::text[], array['jpnagar', 'kanakapura', 'begur']::text[], 'Lined with apartment complexes and gated societies (Arekere, Hulimavu, Gottigere). The main road jams at office hours; the new Pink Line metro runs along it.', 7),
  ('Bengaluru', 'begur', 'Begur & Bommanahalli', 12.886, 77.626, 1.7, '{"safety": 3, "cafes": 1.5, "walk": 1.5, "traffic": 2, "quiet": 3, "green": 1.5, "schools": 3.0}'::jsonb, '{"eat": 4, "shop": 6, "park": 3, "school": 19, "hospital": 4}'::jsonb, array['Affordable', 'New apartments', 'Narrow roads']::text[], array['hosaroad', 'ecity', 'kudlu']::text[], 'Affordable, fast-growing pockets with many new apartment blocks. Inner roads are narrow and get congested; Hosur Road and Silk Board are close.', 8),
  ('Bengaluru', 'hosur', 'Hosur Road', 12.8932, 77.6405, 1.0, '{"safety": 3, "cafes": 2.0, "walk": 2.0, "traffic": 1, "quiet": 2, "green": 2.0, "schools": 3.0}'::jsonb, '{"eat": 9, "shop": 3, "park": 6, "school": 15, "hospital": 5}'::jsonb, array['Highway stretch', 'Yellow Line metro', 'Heavy traffic']::text[], array['hosaroad', 'kudlu', 'silver']::text[], 'The highway stretch from Silk Board towards Electronic City — apartments around Kudlu Gate and Singasandra, with heavy traffic but quick access to the elevated expressway and the Yellow Line metro.', 9),
  ('Bengaluru', 'ecity', 'Electronic City', 12.8452, 77.6602, 3.0, '{"safety": 4, "cafes": 3.0, "walk": 2.5, "traffic": 3, "quiet": 3, "green": 3.0, "schools": 3.5}'::jsonb, '{"eat": 71, "shop": 18, "park": 12, "school": 10, "hospital": 12}'::jsonb, array['IT hub', 'Many gated societies', 'Affordable']::text[], array['hosaroad', 'begur']::text[], 'A self-contained IT hub with many large gated societies at affordable rents. Great if you work here; far from the city centre. The Yellow Line metro and the elevated expressway connect it north.', 10),
  ('Bengaluru', 'indiranagar', 'Indiranagar', 12.9719, 77.6412, 1.6, '{"safety": 4, "cafes": 5, "walk": 5, "traffic": 3, "quiet": 2, "green": 4.5, "schools": 4.5}'::jsonb, '{"eat": 504, "shop": 256, "park": 39, "school": 58, "hospital": 30}'::jsonb, array['Cafes, pubs & shopping', 'Very walkable', 'Purple Line metro']::text[], array['domlur', 'cvraman', 'oldairport']::text[], 'Leafy, premium and very walkable — 100 Feet Road and 12th Main are full of cafes, restaurants and shops. Mostly independent houses and small buildings; few gated societies. On the Purple Line metro.', 11),
  ('Bengaluru', 'domlur', 'Domlur', 12.961, 77.6387, 1.0, '{"safety": 4, "cafes": 3.5, "walk": 4.0, "traffic": 2, "quiet": 3, "green": 3.5, "schools": 3.5}'::jsonb, '{"eat": 235, "shop": 98, "park": 30, "school": 26, "hospital": 15}'::jsonb, array['Central', 'Next to EGL', 'Older residential']::text[], array['indiranagar', 'koramangala', 'oldairport']::text[], 'Small, central and close to Embassy GolfLinks, Indiranagar and Koramangala. Older residential lanes; the flyover and Inner Ring Road get busy.', 12),
  ('Bengaluru', 'oldairport', 'Old Airport Road', 12.9575, 77.665, 1.0, '{"safety": 4, "cafes": 3.0, "walk": 2.5, "traffic": 2, "quiet": 3, "green": 3.5, "schools": 3.0}'::jsonb, '{"eat": 45, "shop": 50, "park": 8, "school": 11, "hospital": 9}'::jsonb, array['Apartments', 'Green defence land', 'Busy main road']::text[], array['indiranagar', 'cvraman', 'domlur']::text[], 'Apartment complexes along a busy main road, with green defence land around HAL. Quick to Indiranagar, Domlur and EGL; the main road crawls at peak hours.', 13),
  ('Bengaluru', 'bellandur', 'Bellandur', 12.93, 77.678, 1.8, '{"safety": 4, "cafes": 3.0, "walk": 2.5, "traffic": 1, "quiet": 3, "green": 2.5, "schools": 3.0}'::jsonb, '{"eat": 69, "shop": 20, "park": 11, "school": 6, "hospital": 9}'::jsonb, array['Next to ETV & RMZ', 'Many gated societies', 'Very heavy traffic']::text[], array['kasavanahalli', 'haralur', 'sarjapur', 'hsr']::text[], 'Right next to the ORR tech parks (Embassy Tech Village, RMZ Ecoworld) with many gated societies. The Outer Ring Road and the Bellandur–Sarjapur inner roads are among the most congested in the city.', 14),
  ('Bengaluru', 'kadubeesanahalli', 'Kadubeesanahalli', 12.9372, 77.697, 1.2, '{"safety": 3, "cafes": 3.5, "walk": 2.5, "traffic": 1, "quiet": 2, "green": 2.5, "schools": 3.0}'::jsonb, '{"eat": 73, "shop": 15, "park": 16, "school": 10, "hospital": 1}'::jsonb, array['Walk to Prestige Tech Park', 'Apartments', 'ORR congestion']::text[], array['bellandur', 'marathahalli', 'panathur']::text[], 'Apartments within walking distance of Prestige Tech Park and Cessna. Saves a drive if you work here, but the ORR and Panathur Road jam badly.', 15),
  ('Bengaluru', 'panathur', 'Panathur', 12.931, 77.713, 1.1, '{"safety": 3, "cafes": 1.5, "walk": 1, "traffic": 1, "quiet": 2, "green": 2.0, "schools": 2.0}'::jsonb, '{"eat": 4, "shop": 3, "park": 7, "school": 3, "hospital": 1}'::jsonb, array['Close to ORR tech parks', 'Narrow roads', 'Fast-growing']::text[], array['kadubeesanahalli', 'varthur', 'bellandur']::text[], 'Fast-growing apartment pocket close to the ORR tech parks. Roads are narrow and the railway underpass and Panathur Road are notorious for jams.', 16),
  ('Bengaluru', 'varthur', 'Varthur Road', 12.945, 77.735, 1.2, '{"safety": 4, "cafes": 1.5, "walk": 1, "traffic": 1, "quiet": 3, "green": 2.0, "schools": 3.0}'::jsonb, '{"eat": 2, "shop": 4, "park": 2, "school": 3, "hospital": 0}'::jsonb, array['Large gated societies', 'Lakes', 'Heavy traffic']::text[], array['whitefield', 'brookfield', 'sarjapur']::text[], 'Large gated societies along the road towards Varthur and Gunjur, near lakes. The road from Marathahalli is heavily congested at office hours.', 17),
  ('Bengaluru', 'marathahalli', 'Marathahalli', 12.9569, 77.7011, 1.6, '{"safety": 3, "cafes": 4.0, "walk": 3.0, "traffic": 1, "quiet": 1, "green": 2.0, "schools": 3.0}'::jsonb, '{"eat": 122, "shop": 89, "park": 5, "school": 13, "hospital": 8}'::jsonb, array['Shopping & eateries', 'Central to ORR & Whitefield', 'Very busy']::text[], array['brookfield', 'kadubeesanahalli', 'oldairport']::text[], 'A busy commercial hub with shopping streets and eateries, halfway between the ORR tech parks and Whitefield. The bridge junction is a major choke point; noisy and crowded.', 18),
  ('Bengaluru', 'brookfield', 'Brookfield', 12.966, 77.718, 1.3, '{"safety": 4, "cafes": 4.0, "walk": 3.5, "traffic": 2, "quiet": 3, "green": 3.5, "schools": 4.0}'::jsonb, '{"eat": 236, "shop": 79, "park": 27, "school": 28, "hospital": 9}'::jsonb, array['Residential', 'Near ITPL', 'Purple Line metro']::text[], array['whitefield', 'marathahalli', 'mahadevapura']::text[], 'A settled residential area between Marathahalli and Whitefield with apartments, local markets and schools. Quicker inner roads than the main corridors; Purple Line stations nearby.', 19),
  ('Bengaluru', 'whitefield', 'Whitefield', 12.9698, 77.75, 3.0, '{"safety": 4, "cafes": 4.0, "walk": 3.0, "traffic": 2, "quiet": 3, "green": 2.5, "schools": 5}'::jsonb, '{"eat": 71, "shop": 47, "park": 4, "school": 35, "hospital": 3}'::jsonb, array['Many gated societies', 'Malls & international schools', 'Purple Line metro']::text[], array['brookfield', 'varthur', 'mahadevapura']::text[], 'A big IT suburb full of gated societies, malls and international schools. Great if you work around ITPL; the Purple Line metro now reaches it, but Whitefield Main Road and ITPL Road jam at peak hours.', 20),
  ('Bengaluru', 'mahadevapura', 'Mahadevapura', 12.993, 77.695, 1.6, '{"safety": 3, "cafes": 3.0, "walk": 2.5, "traffic": 1, "quiet": 2, "green": 2.0, "schools": 2.5}'::jsonb, '{"eat": 57, "shop": 50, "park": 6, "school": 8, "hospital": 2}'::jsonb, array['Near Phoenix & Bagmane', 'ORR traffic', 'Purple Line metro']::text[], array['brookfield', 'cvraman', 'kaggadasapura']::text[], 'Apartments around Phoenix Marketcity and Bagmane on the ORR and Whitefield Road. Well connected (Purple Line) but the ORR junctions are heavily congested.', 21),
  ('Bengaluru', 'krpuram', 'KR Puram', 13.02, 77.705, 1.6, '{"safety": 3, "cafes": 2.0, "walk": 2.0, "traffic": 1, "quiet": 2, "green": 2.0, "schools": 3.0}'::jsonb, '{"eat": 14, "shop": 7, "park": 5, "school": 18, "hospital": 5}'::jsonb, array['Transport hub', 'Budget rents', 'Tin Factory jams']::text[], array['mahadevapura', 'banaswadi']::text[], 'A transport hub (railway station, Purple Line, future Blue Line) with budget rents. The Tin Factory and KR Puram junctions are among the city''s worst choke points.', 22),
  ('Bengaluru', 'kaggadasapura', 'Kaggadasapura', 12.985, 77.682, 1.1, '{"safety": 3, "cafes": 2.0, "walk": 2.0, "traffic": 2, "quiet": 3, "green": 2.0, "schools": 3.0}'::jsonb, '{"eat": 19, "shop": 35, "park": 8, "school": 11, "hospital": 8}'::jsonb, array['Affordable', 'Near Bagmane & CV Raman Nagar', 'Narrow roads']::text[], array['cvraman', 'mahadevapura', 'brookfield']::text[], 'Affordable apartments close to Bagmane Tech Park and CV Raman Nagar. Inner roads are narrow but the area itself is calmer than the ORR.', 23),
  ('Bengaluru', 'cvraman', 'CV Raman Nagar', 12.986, 77.663, 1.3, '{"safety": 4, "cafes": 3.0, "walk": 3.0, "traffic": 3, "quiet": 4, "green": 3.5, "schools": 3.0}'::jsonb, '{"eat": 36, "shop": 25, "park": 8, "school": 5, "hospital": 1}'::jsonb, array['Leafy & calm', 'Near Bagmane', 'Defence areas']::text[], array['indiranagar', 'kaggadasapura', 'oldairport']::text[], 'Calm and green, with defence and DRDO campuses around and Bagmane Tech Park next door. Quick to Indiranagar; a good quieter alternative.', 24),
  ('Bengaluru', 'banaswadi', 'Banaswadi', 13.014, 77.651, 1.3, '{"safety": 4, "cafes": 3.0, "walk": 3.0, "traffic": 3, "quiet": 3, "green": 3.0, "schools": 4.0}'::jsonb, '{"eat": 60, "shop": 26, "park": 13, "school": 17, "hospital": 25}'::jsonb, array['Established residential', 'Blue Line coming', 'Value for money']::text[], array['kalyannagar', 'hbr', 'cvraman']::text[], 'An established residential area with local markets and schools, close to Kalyan Nagar. The upcoming Blue Line will improve connections.', 25),
  ('Bengaluru', 'kalyannagar', 'Kalyan Nagar', 13.024, 77.641, 1.2, '{"safety": 4, "cafes": 4.0, "walk": 3.5, "traffic": 3, "quiet": 3, "green": 3.0, "schools": 4.0}'::jsonb, '{"eat": 177, "shop": 49, "park": 15, "school": 38, "hospital": 19}'::jsonb, array['Cafes & restaurants', 'Near Manyata', 'Blue Line coming']::text[], array['hbr', 'banaswadi', 'hennur']::text[], 'Popular with young professionals working at Manyata — lots of restaurants and cafes around HRBR and Kammanahalli. Blue Line metro station coming on the ORR.', 26),
  ('Bengaluru', 'hbr', 'HBR Layout', 13.035, 77.63, 1.2, '{"safety": 4, "cafes": 3.0, "walk": 3.0, "traffic": 3, "quiet": 3, "green": 3.0, "schools": 4.0}'::jsonb, '{"eat": 45, "shop": 31, "park": 9, "school": 26, "hospital": 9}'::jsonb, array['Near Manyata', 'Residential', 'Blue Line coming']::text[], array['kalyannagar', 'hennur', 'thanisandra']::text[], 'A residential layout a short drive from Manyata Tech Park, with independent houses and apartments and decent local shops.', 27),
  ('Bengaluru', 'hennur', 'Hennur Road', 13.055, 77.645, 1.2, '{"safety": 4, "cafes": 3.0, "walk": 2.5, "traffic": 2, "quiet": 3, "green": 2.0, "schools": 4.0}'::jsonb, '{"eat": 64, "shop": 27, "park": 2, "school": 20, "hospital": 3}'::jsonb, array['New gated societies', 'Near Manyata', 'Main road jams']::text[], array['thanisandra', 'hbr', 'kalyannagar']::text[], 'Fast-growing with many newer gated societies and good schools, close to Manyata via Hennur Cross. The main road gets congested at peak hours.', 28),
  ('Bengaluru', 'thanisandra', 'Thanisandra', 13.06, 77.633, 1.6, '{"safety": 3, "cafes": 3.0, "walk": 2.0, "traffic": 2, "quiet": 3, "green": 2.0, "schools": 3.5}'::jsonb, '{"eat": 37, "shop": 19, "park": 7, "school": 13, "hospital": 4}'::jsonb, array['Walk/drive to Manyata', 'Many apartments', 'Busy main road']::text[], array['hennur', 'hbr', 'hebbal']::text[], 'Many apartment complexes right behind Manyata Tech Park — very short commutes if you work there. Thanisandra Main Road is busy at office hours.', 29),
  ('Bengaluru', 'hebbal', 'Hebbal', 13.04, 77.597, 1.8, '{"safety": 4, "cafes": 2.5, "walk": 2.0, "traffic": 2, "quiet": 3, "green": 3.5, "schools": 3.5}'::jsonb, '{"eat": 21, "shop": 9, "park": 12, "school": 12, "hospital": 2}'::jsonb, array['Near Manyata & Kirloskar', 'Lake', 'Flyover choke point']::text[], array['rtnagar', 'thanisandra', 'airportrd']::text[], 'Close to Manyata, Kirloskar Business Park and the airport road, with Hebbal Lake. The Hebbal flyover junction is a major choke point; the Blue Line will help from 2027–28.', 30),
  ('Bengaluru', 'rtnagar', 'RT Nagar', 13.023, 77.594, 1.2, '{"safety": 4, "cafes": 3.0, "walk": 3.5, "traffic": 3, "quiet": 3, "green": 3.5, "schools": 3.5}'::jsonb, '{"eat": 46, "shop": 62, "park": 17, "school": 13, "hospital": 11}'::jsonb, array['Established & calm', 'Near Hebbal', 'Value for money']::text[], array['hebbal', 'malleshwaram']::text[], 'A calm, established residential area near Hebbal and Mekhri Circle with local markets and schools.', 31),
  ('Bengaluru', 'airportrd', 'Airport Road (Bellary Road)', 13.12, 77.615, 1.2, '{"safety": 4, "cafes": 2.0, "walk": 1, "traffic": 3, "quiet": 4, "green": 2.0, "schools": 3.0}'::jsonb, '{"eat": 10, "shop": 2, "park": 3, "school": 7, "hospital": 7}'::jsonb, array['Big new townships', 'Airport access', 'Blue Line 2028']::text[], array['yelahanka', 'hebbal']::text[], 'Large new gated townships towards Jakkur and the airport — spacious and quieter, but far from most offices except north Bangalore. The Blue Line to the airport is due around 2028.', 32),
  ('Bengaluru', 'yelahanka', 'Yelahanka', 13.1007, 77.5963, 2.5, '{"safety": 4, "cafes": 3.0, "walk": 3.0, "traffic": 4, "quiet": 4, "green": 3.5, "schools": 3.5}'::jsonb, '{"eat": 43, "shop": 20, "park": 9, "school": 15, "hospital": 18}'::jsonb, array['Calm satellite town', 'Affordable', 'Near the airport']::text[], array['airportrd', 'hebbal']::text[], 'A calm satellite town with lower rents, good schools and greenery, close to the airport. Long commutes to south and east Bangalore.', 33),
  ('Bengaluru', 'malleshwaram', 'Malleshwaram', 13.0035, 77.57, 1.4, '{"safety": 5, "cafes": 4.0, "walk": 5, "traffic": 3, "quiet": 3, "green": 5, "schools": 5}'::jsonb, '{"eat": 145, "shop": 111, "park": 27, "school": 42, "hospital": 28}'::jsonb, array['Heritage & leafy', 'Very walkable', 'Green Line metro']::text[], array['rajajinagar', 'rtnagar']::text[], 'One of Bangalore''s oldest, leafiest neighbourhoods — very walkable, with famous food streets and markets (8th Cross) and the Green Line metro. Few gated societies.', 34),
  ('Bengaluru', 'rajajinagar', 'Rajajinagar', 12.991, 77.553, 1.8, '{"safety": 4, "cafes": 3.5, "walk": 4.0, "traffic": 3, "quiet": 3, "green": 3.5, "schools": 4.0}'::jsonb, '{"eat": 127, "shop": 78, "park": 18, "school": 38, "hospital": 33}'::jsonb, array['Established', 'Walkable', 'Metro on two lines']::text[], array['malleshwaram', 'yeshwanthpur']::text[], 'Established and walkable, with good markets and schools and metro on the Green and Purple Lines. Suits families working in west and central Bangalore.', 35),
  ('Bengaluru', 'yeshwanthpur', 'Yeshwanthpur', 13.028, 77.54, 1.8, '{"safety": 4, "cafes": 2.5, "walk": 2.5, "traffic": 2, "quiet": 2, "green": 3.0, "schools": 3.0}'::jsonb, '{"eat": 19, "shop": 3, "park": 9, "school": 6, "hospital": 10}'::jsonb, array['Brigade Gateway & WTC', 'Railway & metro', 'Busy junctions']::text[], array['rajajinagar', 'malleshwaram']::text[], 'Home to Brigade Gateway / WTC and Orion Mall, with the railway station and Green Line. Busy junctions (Yeshwanthpur, Goraguntepalya) at peak hours.', 36),
  ('Bengaluru', 'sarjapur', 'Sarjapur Road', 12.9073, 77.695, 1.5, '{"safety": 4, "cafes": 2.5, "walk": 1.5, "traffic": 1, "quiet": 3, "green": 2.5, "schools": 3.5}'::jsonb, '{"eat": 31, "shop": 18, "park": 6, "school": 7, "hospital": 0}'::jsonb, array['Lots of gated societies', 'Big schools', 'Very congested']::text[], array['haralur', 'kasavanahalli', 'silver', 'hosaroad']::text[], 'Lined with large gated societies and well-known schools — but Sarjapur Road itself is one of the most congested roads in the city. If you like the societies, look at Haralur Road, Kasavanahalli or Silver County Road for an easier daily drive.', 37),
  ('Bengaluru', 'haralur', 'Haralur Road', 12.9025, 77.6608, 1.2, '{"safety": 4, "cafes": 2.0, "walk": 2.0, "traffic": 3, "quiet": 4, "green": 3.5, "schools": 3.0}'::jsonb, '{"eat": 6, "shop": 14, "park": 20, "school": 8, "hospital": 3}'::jsonb, array['Gated societies', '15–25 min to HSR', 'Good alternative']::text[], array['kasavanahalli', 'silver', 'hosaroad', 'hsr']::text[], 'A good alternative to HSR for gated-society living: many societies, calmer than Sarjapur Road, and 15–25 minutes'' drive from HSR on internal roads.', 38),
  ('Bengaluru', 'hosaroad', 'Hosa Road', 12.872, 77.663, 1.2, '{"safety": 4, "cafes": 2.0, "walk": 2.0, "traffic": 3, "quiet": 4, "green": 2.5, "schools": 3.0}'::jsonb, '{"eat": 7, "shop": 6, "park": 6, "school": 15, "hospital": 3}'::jsonb, array['Gated societies', 'Lower rents', 'Good alternative']::text[], array['silver', 'haralur', 'kasavanahalli', 'ecity']::text[], 'Gated societies at lower rents than HSR — a good 3 BHK in a society can be around ₹60k plus maintenance. Connects Hosur Road to Kasavanahalli and Sarjapur Road; 15–25 minutes'' drive from HSR on internal roads.', 39),
  ('Bengaluru', 'kudlu', 'Kudlu', 12.8905, 77.645, 1.0, '{"safety": 3, "cafes": 2.0, "walk": 1.5, "traffic": 2, "quiet": 3, "green": 2.5, "schools": 2.5}'::jsonb, '{"eat": 5, "shop": 5, "park": 5, "school": 9, "hospital": 4}'::jsonb, array['Near HSR', 'Apartments', 'Mid-range rents']::text[], array['hsr', 'silver', 'hosaroad']::text[], 'Apartments next to HSR and Kudlu Gate at mid-range rents. Quick to HSR; Hosur Road at Kudlu Gate gets busy at peak hours.', 40),
  ('Bengaluru', 'silver', 'Silver County Road', 12.8925, 77.664, 1.0, '{"safety": 4, "cafes": 1.5, "walk": 2.0, "traffic": 4, "quiet": 4, "green": 3.0, "schools": 3.0}'::jsonb, '{"eat": 4, "shop": 9, "park": 14, "school": 7, "hospital": 0}'::jsonb, array['Gated societies with amenities', 'Calmer roads', '15–25 min to HSR']::text[], array['haralur', 'hosaroad', 'kasavanahalli', 'hsr']::text[], 'Gated societies with lots of amenities (pools, gyms, clubhouses) on calmer roads. A good 3 BHK in a society is around ₹70k plus maintenance — versus about ₹80k for a good 3 BHK in HSR with far fewer amenities. 15–25 minutes'' drive from HSR on internal roads.', 41),
  ('Bengaluru', 'kasavanahalli', 'Kasavanahalli', 12.907, 77.677, 1.1, '{"safety": 4, "cafes": 3.0, "walk": 2.5, "traffic": 3, "quiet": 3, "green": 3.0, "schools": 3.0}'::jsonb, '{"eat": 58, "shop": 22, "park": 9, "school": 6, "hospital": 11}'::jsonb, array['Gated societies', 'Lake', 'Good alternative']::text[], array['haralur', 'silver', 'sarjapur', 'bellandur']::text[], 'Gated societies around Kasavanahalli lake, between Haralur Road and Sarjapur Road — a good alternative to Sarjapur Road''s traffic, and 15–25 minutes'' drive from HSR on internal roads.', 42)
on conflict (city, key) do nothing;

-- Gated societies, 1–5: how many proper gated communities with amenities an area has (the team's call;
-- the live count above includes small apartment blocks and leans to the areas researched first).
update public.guide_area_profiles g set scores = g.scores || jsonb_build_object('society', v.s)
  from (values
  ('hsr', 2),
  ('koramangala', 1.5),
  ('btm', 2),
  ('jpnagar', 3),
  ('jayanagar', 1),
  ('banashankari', 2),
  ('kanakapura', 4),
  ('bannerghatta', 4),
  ('begur', 3),
  ('hosur', 3),
  ('ecity', 5),
  ('indiranagar', 1),
  ('domlur', 1.5),
  ('oldairport', 3),
  ('bellandur', 5),
  ('kadubeesanahalli', 4),
  ('panathur', 4),
  ('varthur', 5),
  ('marathahalli', 3),
  ('brookfield', 4),
  ('whitefield', 5),
  ('mahadevapura', 3),
  ('krpuram', 2),
  ('kaggadasapura', 2.5),
  ('cvraman', 2.5),
  ('banaswadi', 2),
  ('kalyannagar', 2),
  ('hbr', 2),
  ('hennur', 4),
  ('thanisandra', 4),
  ('hebbal', 3.5),
  ('rtnagar', 1.5),
  ('airportrd', 4.5),
  ('yelahanka', 3.5),
  ('malleshwaram', 1),
  ('rajajinagar', 2),
  ('yeshwanthpur', 3),
  ('sarjapur', 5),
  ('haralur', 5),
  ('hosaroad', 4.5),
  ('kudlu', 3.5),
  ('silver', 5),
  ('kasavanahalli', 5)
  ) v(k, s)
 where g.city = 'Bengaluru' and g.key = v.k and not (g.scores ? 'society');

/** A city's areas with a live count of the gated societies within each one's reach. */
create or replace function public.rental_guide_areas(p_city text default 'Bengaluru')
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with c as (select public.normalize_city(coalesce(nullif(p_city, ''), 'Bengaluru')) city),
  soc as (
    select s.lat, s.lng from public.society_prospects s, c
     where not s.hidden and s.lat is not null and s.lng is not null and s.city = c.city
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'key', a.key, 'label', a.label, 'lat', a.lat, 'lng', a.lng, 'km', a.km,
           'scores', a.scores, 'osm', a.osm, 'tags', a.tags, 'alternatives', a.alternatives, 'notes', a.notes,
           'societies', (select count(*) from soc
                          where 2 * 6371 * asin(sqrt(power(sin(radians(soc.lat - a.lat) / 2), 2)
                                + cos(radians(a.lat)) * cos(radians(soc.lat)) * power(sin(radians(soc.lng - a.lng) / 2), 2))) <= greatest(a.km, 1.0)),
           'updated_at', a.updated_at)
         order by a.sort, a.label), '[]'::jsonb)
    from public.guide_area_profiles a, c
   where a.city = c.city;
$$;

/** CRM → Rental guide → Areas: change one area (or add one with its spot). Scores are 1–5. */
create or replace function public.crm_guide_area_save(p_city text, p_key text, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c   text := public.normalize_city(p_city);
  k   text := lower(trim(coalesce(p_key, '')));
  who text := coalesce(auth.jwt() ->> 'email', '');
  s   text;
  v   jsonb;
begin
  if not public.is_crm_staff() then raise exception 'CRM staff only.' using errcode = '42501'; end if;
  if k !~ '^[a-z0-9-]{2,40}$' then raise exception 'Give the area a short key (letters, numbers, dashes).' using errcode = '22023'; end if;
  if p is null or jsonb_typeof(p) <> 'object' then raise exception 'Nothing to save.' using errcode = '22023'; end if;
  if p ? 'scores' then
    if jsonb_typeof(p -> 'scores') <> 'object' then raise exception 'Scores must be an object.' using errcode = '22023'; end if;
    for s, v in select * from jsonb_each(p -> 'scores') loop
      if s not in ('society', 'safety', 'cafes', 'walk', 'traffic', 'quiet', 'green', 'schools') then
        raise exception 'Unknown score: %', s using errcode = '22023';
      end if;
      if jsonb_typeof(v) <> 'null' and (jsonb_typeof(v) <> 'number' or (v #>> '{}')::numeric not between 1 and 5) then
        raise exception 'Scores are 1 to 5.' using errcode = '22023';
      end if;
    end loop;
  end if;
  if not exists (select 1 from public.guide_area_profiles where city = c and key = k) then
    if coalesce(jsonb_typeof(p -> 'lat'), '') <> 'number' or coalesce(jsonb_typeof(p -> 'lng'), '') <> 'number' or coalesce(btrim(p ->> 'label'), '') = '' then
      raise exception 'A new area needs a name and a map spot.' using errcode = '22023';
    end if;
    insert into public.guide_area_profiles (city, key, label, lat, lng, sort, updated_by)
    values (c, k, left(btrim(p ->> 'label'), 60), (p ->> 'lat')::numeric, (p ->> 'lng')::numeric, 1000, who);
  end if;
  update public.guide_area_profiles a set
    label        = coalesce(nullif(left(btrim(p ->> 'label'), 60), ''), a.label),
    lat          = coalesce((p ->> 'lat')::numeric, a.lat),
    lng          = coalesce((p ->> 'lng')::numeric, a.lng),
    km           = coalesce(least(6, greatest(0.3, (p ->> 'km')::numeric)), a.km),
    scores       = case when p ? 'scores' then a.scores || (p -> 'scores') else a.scores end,
    tags         = case when p ? 'tags' then array(select left(btrim(t), 40) from jsonb_array_elements_text(p -> 'tags') t where btrim(t) <> '' limit 8) else a.tags end,
    alternatives = case when p ? 'alternatives' then array(select lower(btrim(t)) from jsonb_array_elements_text(p -> 'alternatives') t where btrim(t) ~ '^[a-z0-9-]{2,40}$' limit 8) else a.alternatives end,
    notes        = case when p ? 'notes' then left(coalesce(p ->> 'notes', ''), 1500) else a.notes end,
    updated_at   = now(),
    updated_by   = who
  where a.city = c and a.key = k;
  return public.rental_guide_areas(c);
end;
$$;

/* ── Rents: a typical maintenance per area, and the team's first examples ─── */

alter table public.deal_standard_rents add column if not exists maintenance int
  check (maintenance is null or maintenance between 0 and 200000);

-- HSR: a good 3 BHK ≈ ₹80k (the rest as the everywhere row). Society 3 BHK: Silver County Road ≈ ₹70k, Hosa Road ≈ ₹60k (+ maintenance).
insert into public.deal_standard_rents (area, label, r1, r2, r3, s2, s3, updated_by)
select 'hsr', 'HSR Layout', d.r1, d.r2, 80000, d.s2, d.s3, 'seed' from public.deal_standard_rents d where d.area = ''
on conflict (area) do nothing;
insert into public.deal_standard_rents (area, label, s3, updated_by) values
  ('silver county', 'Silver County Road', 70000, 'seed'),
  ('hosa road', 'Hosa Road', 60000, 'seed')
on conflict (area) do nothing;

/** Add or change one area's standards (now with maintenance). */
create or replace function public.crm_deal_standard_save(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  who text := public.crm_deal_guard();
  a   text := lower(trim(coalesce(p ->> 'area', '')));
  num text;
begin
  if length(a) > 60 then raise exception 'Keep the area name short.' using errcode = '22023'; end if;
  foreach num in array array['r1', 'r2', 'r3', 's2', 's3'] loop
    if coalesce(p ->> num, '') <> '' and (p ->> num) !~ '^\d{4,8}$' then
      raise exception 'Rents are whole rupees, e.g. 59000.' using errcode = '22023';
    end if;
  end loop;
  if coalesce(p ->> 'maintenance', '') <> '' and (p ->> 'maintenance') !~ '^\d{1,6}$' then
    raise exception 'Maintenance is whole rupees a month, e.g. 4500.' using errcode = '22023';
  end if;
  insert into public.deal_standard_rents as d (area, label, r1, r2, r3, s2, s3, maintenance, updated_at, updated_by)
  values (a, left(trim(coalesce(nullif(p ->> 'label', ''), p ->> 'area', '')), 60),
          nullif(p ->> 'r1', '')::int, nullif(p ->> 'r2', '')::int, nullif(p ->> 'r3', '')::int,
          nullif(p ->> 's2', '')::int, nullif(p ->> 's3', '')::int, nullif(p ->> 'maintenance', '')::int, now(), who)
  on conflict (area) do update set label = excluded.label, r1 = excluded.r1, r2 = excluded.r2, r3 = excluded.r3,
                                   s2 = excluded.s2, s3 = excluded.s3, maintenance = excluded.maintenance, updated_at = now(), updated_by = who;
  return public.crm_deal_standards();
end;
$$;

/** The guide's read: now with society rents and maintenance. */
create or replace function public.rental_guide_get(p_city text default 'Bengaluru')
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'city', public.normalize_city(coalesce(nullif(p_city, ''), 'Bengaluru')),
    'settings', coalesce((select g.settings from public.rental_guide_settings g
                           where g.city = public.normalize_city(coalesce(nullif(p_city, ''), 'Bengaluru'))), '{}'::jsonb),
    'rents', coalesce((select jsonb_agg(jsonb_build_object('area', d.area, 'label', d.label, 'r1', d.r1, 'r2', d.r2, 'r3', d.r3,
                                                           's2', d.s2, 's3', d.s3, 'maintenance', d.maintenance) order by d.area)
                         from public.deal_standard_rents d
                        where d.area <> '' and coalesce(d.r1, d.r2, d.r3, d.s2, d.s3) is not null), '[]'::jsonb)
  );
$$;

/* ── Each person's priorities, weights and plan ──────────────────────────── */

create table if not exists public.guide_profiles (
  id         uuid primary key default gen_random_uuid(),
  lead_key   text unique check (lead_key is null or length(lead_key) between 16 and 64),
  client_id  uuid unique references public.crm_clients (id) on delete set null,
  user_id    uuid,
  city       text not null default 'Bengaluru',
  source     text not null default 'guide' check (source in ('guide', 'learned')),
  levels     jsonb not null default '{}'::jsonb,
  preset     jsonb not null default '{}'::jsonb,
  weights    jsonb not null default '{}'::jsonb,
  plan       jsonb not null default '{}'::jsonb,
  results    jsonb not null default '[]'::jsonb,
  history    jsonb not null default '[]'::jsonb,
  learned    int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (pg_column_size(plan) < 20000 and pg_column_size(history) < 60000)
);
create index if not exists guide_profiles_user_idx on public.guide_profiles (user_id) where user_id is not null;
alter table public.guide_profiles enable row level security;
revoke all on public.guide_profiles from anon, authenticated;

create table if not exists public.guide_learn_log (
  profile_id  uuid not null references public.guide_profiles (id) on delete cascade,
  property_id text not null,
  signal      text not null,
  at          timestamptz not null default now(),
  primary key (profile_id, property_id, signal)
);
alter table public.guide_learn_log enable row level security;
revoke all on public.guide_learn_log from anon, authenticated;

/** The weights everyone starts from (factors.js weightsFromLevels(defaultLevels())). */
create or replace function public.guide_default_weights()
returns jsonb language sql immutable as $$
  select '{"commute":12,"budget":11,"society":4,"safety":11,"cafes":4,"walk":4,"traffic":4,"quiet":4,"green":4,"metro":0,"schools":0,"light":11,"space":4,"looks":4,"furnished":4,"utilities":11,"parking":4,"balcony":4,"pets":0}'::jsonb
$$;

create or replace function public.guide_factor_keys()
returns text[] language sql immutable as $$
  select array['commute','budget','society','safety','cafes','walk','traffic','quiet','green','metro','schools',
               'light','space','looks','furnished','utilities','parking','balcony','pets']
$$;

/** Numbers that add to 100 (largest remainder), from non-negative raw values. */
create or replace function public.guide_round100(raw jsonb)
returns jsonb
language plpgsql
immutable
as $$
declare
  k     text;
  total numeric := 0;
  out   jsonb := '{}'::jsonb;
  left_ int;
  r     record;
begin
  for k in select unnest(public.guide_factor_keys()) loop
    total := total + greatest(0, coalesce((raw ->> k)::numeric, 0));
  end loop;
  if total = 0 then
    for k in select unnest(public.guide_factor_keys()) loop out := out || jsonb_build_object(k, 0); end loop;
    return out;
  end if;
  left_ := 100;
  for k in select unnest(public.guide_factor_keys()) loop
    out := out || jsonb_build_object(k, floor(greatest(0, coalesce((raw ->> k)::numeric, 0)) / total * 100)::int);
    left_ := left_ - floor(greatest(0, coalesce((raw ->> k)::numeric, 0)) / total * 100)::int;
  end loop;
  for r in
    select key, (greatest(0, coalesce((raw ->> key)::numeric, 0)) / total * 100) - floor(greatest(0, coalesce((raw ->> key)::numeric, 0)) / total * 100) frac, ord
      from unnest(public.guide_factor_keys()) with ordinality u(key, ord)
     order by 2 desc, ord
  loop
    exit when left_ <= 0;
    out := jsonb_set(out, array[r.key], to_jsonb((out ->> r.key)::int + 1));
    left_ := left_ - 1;
  end loop;
  return out;
end;
$$;

/** Dislike reasons → factors (factors.js reasonFactors). */
create or replace function public.guide_reason_factors(p_reasons text[])
returns text[]
language sql
immutable
as $$
  select coalesce(array_agg(distinct f), '{}') from (
    select case
      when t ~ '(size_small|flat_small|small|cramped|space)' then 'space' end f from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(ventilation|sunlight|dark|light|air)' then 'light' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(office_distance|distance|far|commute)' then 'commute' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(amenit|gym|pool|club)' then 'society' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(nois|loud)' then 'quiet' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(traffic|jam)' then 'traffic' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ 'parking' then 'parking' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(water|power|backup|tanker)' then 'utilities' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(rent|expensive|costly|price|budget)' then 'budget' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(old|dirty|interior|paint|look|condition)' then 'looks' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ 'furnish' then 'furnished' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(balcony|view)' then 'balcony' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ 'pet' then 'pets' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ 'metro' then 'metro' end from unnest(p_reasons) r, lower(r) t
    union all select case when t ~ '(^location$|locality|neighbou?rhood|unsafe|safety)' then 'safety' end from unnest(p_reasons) r, lower(r) t
  ) x where f is not null;
$$;

/** A flat's scores (0–1) for one person: its own facts and its area's profile (factors.js flatScores, minus metro distance). */
create or replace function public.guide_flat_scores(p_property text, p_profile uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  l     public.inventory;
  g     public.guide_profiles;
  a     public.guide_area_profiles;
  am    text[];
  furn  text;
  out   jsonb := '{}'::jsonb;
  nsoc  int;
  cnt   int;
  sqft  numeric;
  typ   numeric;
  worst numeric;
  person jsonb;
  km    numeric;
  speed numeric;
  f5    text;
  budget numeric;
begin
  select * into l from public.inventory where property_id = p_property;
  if l.property_id is null then return null; end if;
  select * into g from public.guide_profiles where id = p_profile;
  am := coalesce(l.amenities, '{}');
  furn := lower(coalesce(l.furnishing, ''));

  -- The flat's area: the nearest profile within reach, else one named like it.
  if l.latitude is not null and l.longitude is not null then
    select * into a from public.guide_area_profiles p
     where p.city = coalesce(l.city, 'Bengaluru')
       and 2 * 6371 * asin(sqrt(power(sin(radians(l.latitude - p.lat) / 2), 2) + cos(radians(p.lat)) * cos(radians(l.latitude)) * power(sin(radians(l.longitude - p.lng) / 2), 2))) <= p.km + 1.5
     order by 2 * 6371 * asin(sqrt(power(sin(radians(l.latitude - p.lat) / 2), 2) + cos(radians(p.lat)) * cos(radians(l.latitude)) * power(sin(radians(l.longitude - p.lng) / 2), 2)))
     limit 1;
  end if;
  if a.key is null and coalesce(l.area, '') <> '' then
    select * into a from public.guide_area_profiles p
     where p.city = coalesce(l.city, 'Bengaluru') and (position(lower(p.label) in lower(l.area)) > 0 or position(lower(l.area) in lower(p.label)) > 0)
     order by length(p.label) desc limit 1;
  end if;

  if a.key is not null then
    foreach f5 in array array['safety', 'cafes', 'walk', 'traffic', 'quiet', 'green', 'schools'] loop
      if jsonb_typeof(a.scores -> f5) = 'number' then
        out := out || jsonb_build_object(f5, round(least(1, greatest(0, ((a.scores ->> f5)::numeric - 1) / 4)), 4));
      end if;
    end loop;
    select count(*) into nsoc from public.society_prospects s
     where not s.hidden and s.lat is not null and s.city = a.city
       and 2 * 6371 * asin(sqrt(power(sin(radians(s.lat - a.lat) / 2), 2) + cos(radians(a.lat)) * cos(radians(s.lat)) * power(sin(radians(s.lng - a.lng) / 2), 2))) <= greatest(a.km, 1.0);
  end if;

  cnt := (select count(*) from unnest(array['Gym', 'Swimming Pool', 'Security', 'Lift', 'Power Backup', 'Garden', 'Covered Parking']) x where x = any(am));
  out := out || jsonb_build_object('society', case when 'Gated Society' = any(am) then 1
                                                   else round(greatest(coalesce(least(1, greatest(0, ((a.scores ->> 'society')::numeric - 1) / 4)), least(1, coalesce(nsoc, 0) / 15.0)),
                                                                       least(1, cnt / 5.0)), 4) end);
  if 'Quiet Area' = any(am) then out := out || '{"quiet":1}'; end if;
  if 'Near Metro' = any(am) then out := out || '{"metro":1}'; end if;
  if 'Good Sunlight' = any(am) then out := out || '{"light":0.9}'; end if;

  sqft := nullif(l.area_sqft, 0);
  typ := case l.flat_type when '1 RK' then 350 when '1 BHK' then 600 when '2 BHK' then 1050 when '3 BHK' then 1500 when '4 BHK' then 2100 end;
  if sqft is not null and typ is not null then
    out := out || jsonb_build_object('space', round(least(1, greatest(0, (sqft / typ - 0.7) / 0.6)), 4));
  end if;
  if furn ~ 'full' then out := out || '{"furnished":1}';
  elsif furn ~ 'semi' then out := out || '{"furnished":0.6}';
  elsif furn <> '' then out := out || '{"furnished":0.2}';
  end if;
  if furn <> '' or 'Modular Kitchen' = any(am) then
    out := out || jsonb_build_object('looks', round(least(1, greatest(0,
      coalesce(case when furn ~ 'full' then 1 when furn ~ 'semi' then 0.6 when furn <> '' then 0.2 end, 0.3) * 0.8
      + case when 'Modular Kitchen' = any(am) then 0.25 else 0 end)), 4));
  end if;
  out := out || jsonb_build_object(
    'utilities', case when 'Power Backup' = any(am) then 1 else 0.4 end,
    'parking', case when 'Covered Parking' = any(am) then 1 when 'Outside Car Parking' = any(am) then 0.6 else 0.2 end,
    'balcony', case when 'Balcony' = any(am) then 1 else 0.3 end);
  if 'Pet Friendly' = any(am) then out := out || '{"pets":1}';
  elsif exists (select 1 from unnest(coalesce(l.house_rules, '{}')) r where r ~* 'no pets?') then out := out || '{"pets":0}';
  end if;

  -- Their budget and their offices (straight line × 1.4 at a typical peak speed).
  budget := nullif(g.plan ->> 'budget', '')::numeric;
  if budget > 0 and coalesce(l.rent, 0) > 0 then
    out := out || jsonb_build_object('budget', case when l.rent <= budget then 1 else round(least(1, greatest(0, 1 - (l.rent - budget) / (0.3 * budget))), 4) end);
  end if;
  if l.latitude is not null and jsonb_typeof(g.plan -> 'people') = 'array' then
    for person in select * from jsonb_array_elements(g.plan -> 'people') loop
      continue when jsonb_typeof(person -> 'lat') <> 'number';
      km := 2 * 6371 * asin(sqrt(power(sin(radians((person ->> 'lat')::numeric - l.latitude) / 2), 2)
              + cos(radians(l.latitude)) * cos(radians((person ->> 'lat')::numeric)) * power(sin(radians((person ->> 'lng')::numeric - l.longitude) / 2), 2)));
      speed := case person ->> 'mode' when 'bike' then 22 when 'metro' then 20 when 'shuttle' then 15 else 17 end;
      worst := greatest(coalesce(worst, 0), (km * 1.4 / speed * 60) / greatest(5, coalesce((person ->> 'limit')::numeric, 45)));
    end loop;
    if worst is not null then
      out := out || jsonb_build_object('commute', round(least(1, greatest(0, (1.6 - worst) / 1.1)), 4));
    end if;
  end if;
  return out;
end;
$$;

/**
 * One like / dislike → the person's weights move (factors.js learn). Counts
 * once per (flat, reaction, reasons). Returns true when the weights moved.
 */
create or replace function public.guide_learn(p_profile uuid, p_property text, p_reaction text, p_reasons text[] default '{}', p_source text default '')
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  g       public.guide_profiles;
  s       jsonb;
  w       jsonb;
  k       text;
  known   text[] := '{}';
  mean    numeric := 0;
  d       jsonb := '{}'::jsonb;
  moved   numeric := 0;
  raw     jsonb := '{}'::jsonb;
  neww    jsonb;
  sig     text;
  changed jsonb := '{}'::jsonb;
  rf      text[];
  v       numeric;
begin
  if p_profile is null or coalesce(p_property, '') = '' or p_reaction not in ('like', 'dislike') then return false; end if;
  sig := p_reaction || coalesce(':' || nullif(array_to_string(array(select x from unnest(coalesce(p_reasons, '{}')) x order by x), ','), ''), '');
  insert into public.guide_learn_log (profile_id, property_id, signal) values (p_profile, p_property, sig) on conflict do nothing;
  if not found then return false; end if;

  select * into g from public.guide_profiles where id = p_profile for update;
  w := case when g.weights = '{}'::jsonb then public.guide_default_weights() else g.weights end;
  s := coalesce(public.guide_flat_scores(p_property, p_profile), '{}'::jsonb);

  foreach k in array public.guide_factor_keys() loop
    if jsonb_typeof(s -> k) = 'number' then known := known || k; mean := mean + (s ->> k)::numeric; end if;
  end loop;
  if cardinality(known) > 0 then mean := mean / cardinality(known); end if;
  foreach k in array public.guide_factor_keys() loop
    v := case when k = any(known) then 6 * (case when p_reaction = 'like' then (s ->> k)::numeric - mean else mean - (s ->> k)::numeric end) else 0 end;
    d := d || jsonb_build_object(k, v);
  end loop;
  rf := public.guide_reason_factors(coalesce(p_reasons, '{}'));
  foreach k in array rf loop d := jsonb_set(d, array[k], to_jsonb((d ->> k)::numeric + 4)); end loop;
  foreach k in array public.guide_factor_keys() loop moved := moved + abs((d ->> k)::numeric); end loop;
  foreach k in array public.guide_factor_keys() loop
    v := (d ->> k)::numeric * case when moved > 8 then 8 / moved else 1 end;
    raw := raw || jsonb_build_object(k, greatest(case when (g.levels ->> k) = '3' then 5 else 0 end, coalesce((w ->> k)::numeric, 0) + v));
  end loop;
  neww := public.guide_round100(raw);
  foreach k in array public.guide_factor_keys() loop
    if (neww ->> k) is distinct from (w ->> k) then changed := changed || jsonb_build_object(k, jsonb_build_array((w ->> k)::int, (neww ->> k)::int)); end if;
  end loop;
  if changed = '{}'::jsonb then return false; end if;
  update public.guide_profiles set
    weights = neww,
    learned = learned + 1,
    history = (select coalesce(jsonb_agg(h), '[]'::jsonb) from (
                 select h from jsonb_array_elements(jsonb_build_array(jsonb_build_object(
                   'at', now(), 'kind', 'learned', 'reaction', p_reaction, 'property_id', p_property,
                   'reasons', to_jsonb(coalesce(p_reasons, '{}')), 'source', p_source, 'changed', changed)) || history) with ordinality e(h, n)
                  order by n limit 60) t),
    updated_at = now()
  where id = p_profile;
  return true;
end;
$$;

/**
 * The profile for whoever reacted: by their browser's lead key, their CRM
 * client (or that client's lead keys), or their account. A known client or
 * key without one gets one (starting from the default weights).
 */
create or replace function public.guide_profile_for(p_lead_key text, p_client uuid, p_user uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  pid uuid;
  cid uuid := p_client;
begin
  if coalesce(p_lead_key, '') <> '' then
    select id into pid from public.guide_profiles where lead_key = p_lead_key;
    if pid is not null then return pid; end if;
    if cid is null then select crm_client_id into cid from public.lead_intake where lead_key = p_lead_key; end if;
  end if;
  if cid is null and p_user is not null then select id into cid from public.crm_clients where user_id = p_user; end if;
  if cid is not null then
    select id into pid from public.guide_profiles where client_id = cid;
    if pid is not null then return pid; end if;
    select g.id into pid from public.guide_profiles g join public.lead_intake li on li.lead_key = g.lead_key
     where li.crm_client_id = cid order by g.updated_at desc limit 1;
    if pid is not null then
      update public.guide_profiles set client_id = cid where id = pid and client_id is null
        and not exists (select 1 from public.guide_profiles x where x.client_id = cid);
      return pid;
    end if;
  end if;
  if p_user is not null then
    select id into pid from public.guide_profiles where user_id = p_user order by updated_at desc limit 1;
    if pid is not null then return pid; end if;
  end if;
  if cid is null and coalesce(p_lead_key, '') = '' and p_user is null then return null; end if;
  insert into public.guide_profiles (lead_key, client_id, user_id, source, weights, preset)
  values (nullif(p_lead_key, ''), cid, p_user, 'learned', public.guide_default_weights(), public.guide_default_weights())
  returning id into pid;
  return pid;
end;
$$;

/* Reactions everywhere feed the learning. A failure here never blocks the reaction itself. */
create or replace function public.guide_learn_deal_events()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.kind = 'like' and new.property_id is not null then
    perform public.guide_learn(public.guide_profile_for(new.lead_key, new.client_id, null), new.property_id, 'like', '{}', 'deal');
  end if;
  return null;
exception when others then
  raise warning 'guide_learn_deal_events: %', sqlerrm;
  return null;
end;
$$;
drop trigger if exists guide_learn on public.deal_events;
create trigger guide_learn after insert on public.deal_events for each row execute function public.guide_learn_deal_events();

create or replace function public.guide_learn_shortlists()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status in ('liked', 'disliked') and (tg_op = 'INSERT' or old.status is distinct from new.status) then
    perform public.guide_learn(public.guide_profile_for(null, new.client_id, null), new.property_id,
                               case new.status when 'liked' then 'like' else 'dislike' end, '{}', 'shortlist');
  end if;
  return null;
exception when others then
  raise warning 'guide_learn_shortlists: %', sqlerrm;
  return null;
end;
$$;
drop trigger if exists guide_learn on public.crm_shortlists;
create trigger guide_learn after insert or update of status on public.crm_shortlists for each row execute function public.guide_learn_shortlists();

create or replace function public.guide_learn_reactions()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or old.reaction is distinct from new.reaction then
    perform public.guide_learn(public.guide_profile_for(null, null, new.user_id), new.property_id, new.reaction, '{}', 'app');
  end if;
  return null;
exception when others then
  raise warning 'guide_learn_reactions: %', sqlerrm;
  return null;
end;
$$;
drop trigger if exists guide_learn on public.listing_reactions;
create trigger guide_learn after insert or update of reaction on public.listing_reactions for each row execute function public.guide_learn_reactions();

create or replace function public.guide_learn_tracks()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pid  uuid;
  prop text;
begin
  if new.client_id is null or new.liked not in ('liked', 'disliked') then return null; end if;
  if tg_op = 'UPDATE' and old.liked is not distinct from new.liked and old.reasons is not distinct from new.reasons then return null; end if;
  pid := public.guide_profile_for(null, new.client_id, null);
  foreach prop in array new.property_ids loop
    perform public.guide_learn(pid, prop, case new.liked when 'liked' then 'like' else 'dislike' end,
                               case when new.liked = 'disliked' then new.reasons else '{}' end, 'visit');
  end loop;
  return null;
exception when others then
  raise warning 'guide_learn_tracks: %', sqlerrm;
  return null;
end;
$$;
drop trigger if exists guide_learn on public.building_tenant_tracks;
create trigger guide_learn after insert or update of liked, reasons on public.building_tenant_tracks for each row execute function public.guide_learn_tracks();

/* ── The visitor's own profile ───────────────────────────────────────────── */

/**
 * Save the visitor's answers (by their browser's lead key). p: { city, levels, weights, plan, results }.
 * New levels make a new preset (and reset the weights to it); edited weights are kept as given.
 */
create or replace function public.guide_profile_save(p_lead_key text, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  g      public.guide_profiles;
  k      text;
  lv     jsonb;
  wt     jsonb;
  pre    jsonb;
  newpre jsonb;
  newwt  jsonb;
  hist   jsonb := '[]'::jsonb;
  total  int := 0;
begin
  if coalesce(p_lead_key, '') !~ '^[0-9a-f]{32}$' then raise exception 'invalid lead key' using errcode = '22023'; end if;
  if p is null or jsonb_typeof(p) <> 'object' or pg_column_size(p) > 30000 then raise exception 'Nothing to save.' using errcode = '22023'; end if;
  lv := case when jsonb_typeof(p -> 'levels') = 'object' then p -> 'levels' end;
  wt := case when jsonb_typeof(p -> 'weights') = 'object' then p -> 'weights' end;
  if lv is not null then
    for k in select jsonb_object_keys(lv) loop
      if not (k = any(public.guide_factor_keys())) or coalesce(lv ->> k, '') !~ '^[0-3]$' then raise exception 'Bad level for %', k using errcode = '22023'; end if;
    end loop;
  end if;
  if wt is not null then
    for k in select jsonb_object_keys(wt) loop
      if not (k = any(public.guide_factor_keys())) or jsonb_typeof(wt -> k) <> 'number' or (wt ->> k)::numeric not between 0 and 100 then
        raise exception 'Bad weight for %', k using errcode = '22023';
      end if;
      total := total + (wt ->> k)::int;
    end loop;
    if total <> 100 then raise exception 'Weights must add up to 100.' using errcode = '22023'; end if;
  end if;
  pre := case when jsonb_typeof(p -> 'preset') = 'object' and p -> 'preset' <> '{}'::jsonb then p -> 'preset' end;
  if pre is not null then
    total := 0;
    for k in select jsonb_object_keys(pre) loop
      if not (k = any(public.guide_factor_keys())) or jsonb_typeof(pre -> k) <> 'number' or (pre ->> k)::numeric not between 0 and 100 then
        raise exception 'Bad preset for %', k using errcode = '22023';
      end if;
      total := total + (pre ->> k)::int;
    end loop;
    if total <> 100 then raise exception 'The preset must add up to 100.' using errcode = '22023'; end if;
  end if;

  select * into g from public.guide_profiles where lead_key = p_lead_key for update;
  if g.id is null then
    insert into public.guide_profiles (lead_key, user_id, source) values (p_lead_key, auth.uid(), 'guide') returning * into g;
  end if;
  newpre := g.preset;
  newwt := g.weights;
  if (lv is not null and lv is distinct from g.levels) or (pre is not null and pre is distinct from g.preset) then
    -- New answers (new levels, or a new preset — the same top 3 in a new order keeps the levels):
    -- a new preset, and the weights start again from it.
    newpre := coalesce(pre, wt, g.preset);
    newwt := coalesce(wt, newpre);
    hist := jsonb_build_array(jsonb_build_object('at', now(), 'kind', 'preset'));
  elsif wt is not null and wt is distinct from g.weights then
    newwt := wt;
    if g.preset = '{}'::jsonb then newpre := wt; end if;
    if g.weights <> '{}'::jsonb then hist := jsonb_build_array(jsonb_build_object('at', now(), 'kind', 'edited')); end if;
  end if;
  update public.guide_profiles set
    city     = coalesce(public.normalize_city(nullif(p ->> 'city', '')), city),
    user_id  = coalesce(user_id, auth.uid()),
    source   = 'guide',
    levels   = coalesce(lv, levels),
    preset   = newpre,
    weights  = newwt,
    plan     = case when jsonb_typeof(p -> 'plan') = 'object' then p -> 'plan' else plan end,
    results  = case when jsonb_typeof(p -> 'results') = 'array' then p -> 'results' else results end,
    history  = case when hist = '[]'::jsonb then history else (select coalesce(jsonb_agg(h), '[]'::jsonb) from (
                 select h from jsonb_array_elements(hist || history) with ordinality e(h, n) order by n limit 60) t) end,
    updated_at = now()
  where id = g.id;
  return public.guide_profile_get(p_lead_key);
end;
$$;

/** The visitor's profile back (their levels, preset, weights, the last moves, plan). */
create or replace function public.guide_profile_get(p_lead_key text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object('levels', g.levels, 'preset', g.preset, 'weights', g.weights, 'plan', g.plan,
                            'learned', g.learned, 'history', (select coalesce(jsonb_agg(h), '[]'::jsonb) from (
                              select h from jsonb_array_elements(g.history) h limit 10) t),
                            'updated_at', g.updated_at)
    from public.guide_profiles g
   where coalesce(p_lead_key, '') ~ '^[0-9a-f]{32}$' and g.lead_key = p_lead_key;
$$;

/** CRM: a client's guide profile (found by client, their lead keys, or their account), full history. */
create or replace function public.crm_guide_profile(p_client uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  g public.guide_profiles;
  u uuid;
begin
  if not public.is_crm_staff() then raise exception 'CRM staff only.' using errcode = '42501'; end if;
  select * into g from public.guide_profiles where client_id = p_client;
  if g.id is null then
    select gp.* into g from public.guide_profiles gp join public.lead_intake li on li.lead_key = gp.lead_key
     where li.crm_client_id = p_client order by gp.updated_at desc limit 1;
  end if;
  if g.id is null then
    select user_id into u from public.crm_clients where id = p_client;
    if u is not null then select * into g from public.guide_profiles where user_id = u order by updated_at desc limit 1; end if;
  end if;
  if g.id is null then return null; end if;
  return jsonb_build_object('id', g.id, 'source', g.source, 'city', g.city, 'levels', g.levels, 'preset', g.preset, 'weights', g.weights,
                            'plan', g.plan, 'results', g.results, 'history', g.history, 'learned', g.learned,
                            'created_at', g.created_at, 'updated_at', g.updated_at);
end;
$$;

/** CRM: many clients' weights and plans at once (flat matching). → [{ client_id, levels, weights, plan }]. */
create or replace function public.crm_guide_profiles(p_clients uuid[])
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crm_staff() then raise exception 'CRM staff only.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('client_id', x.cid, 'levels', x.levels, 'weights', x.weights, 'plan', x.plan))
      from (
        select distinct on (c.cid) c.cid, g.levels, g.weights, g.plan
          from unnest(coalesce(p_clients, '{}')) c(cid)
          join public.crm_clients cc on cc.id = c.cid
          join public.guide_profiles g on g.client_id = c.cid
                                       or g.lead_key in (select li.lead_key from public.lead_intake li where li.crm_client_id = c.cid)
                                       or (cc.user_id is not null and g.user_id = cc.user_id)
         where g.weights <> '{}'::jsonb
         order by c.cid, (g.client_id = c.cid) desc, g.updated_at desc
      ) x), '[]'::jsonb);
end;
$$;

revoke all on function public.rental_guide_areas(text) from public;
grant execute on function public.rental_guide_areas(text) to anon, authenticated;
revoke all on function public.crm_guide_area_save(text, text, jsonb) from public, anon;
grant execute on function public.crm_guide_area_save(text, text, jsonb) to authenticated;
revoke all on function public.guide_profile_save(text, jsonb) from public;
grant execute on function public.guide_profile_save(text, jsonb) to anon, authenticated;
revoke all on function public.guide_profile_get(text) from public;
grant execute on function public.guide_profile_get(text) to anon, authenticated;
revoke all on function public.crm_guide_profile(uuid) from public, anon;
grant execute on function public.crm_guide_profile(uuid) to authenticated;
revoke all on function public.crm_guide_profiles(uuid[]) from public, anon;
grant execute on function public.crm_guide_profiles(uuid[]) to authenticated;
revoke all on function public.crm_deal_standard_save(jsonb) from public, anon;
grant execute on function public.crm_deal_standard_save(jsonb) to authenticated;
revoke all on function public.rental_guide_get(text) from public;
grant execute on function public.rental_guide_get(text) to anon, authenticated;
revoke all on function public.guide_flat_scores(text, uuid) from public, anon, authenticated;
revoke all on function public.guide_learn(uuid, text, text, text[], text) from public, anon, authenticated;
revoke all on function public.guide_profile_for(text, uuid, uuid) from public, anon, authenticated;
revoke all on function public.guide_learn_deal_events() from public, anon, authenticated;
revoke all on function public.guide_learn_shortlists() from public, anon, authenticated;
revoke all on function public.guide_learn_reactions() from public, anon, authenticated;
revoke all on function public.guide_learn_tracks() from public, anon, authenticated;

commit;
