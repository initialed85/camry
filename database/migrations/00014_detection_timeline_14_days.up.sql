--
-- detection + object counts per hour per camera: widen the horizon to 14 days
--
-- WHY THIS MIGRATION EXISTS AT ALL
--
-- Migration 00010 created timeline.detection_hour with a 7-day horizon. The 7 -> 14 day retention
-- change edited 00010 in place (a79265a). Against a database where 00010 already ran, that edit is
-- a no-op: golang-migrate records one row per version in schema_migrations and only replays
-- versions above the recorded one, so 00010 is never re-executed and a materialized view's
-- definition is fixed at creation. dev is at version 13, dirty = false.
--
-- The hourly timeline-refresh job then does exactly what it is told: it recomputes the stale
-- definition faithfully, forever. Nothing looks broken; the strip just stops early.
--
-- Measured on camry dev, 2026-11-04 (the 14-day retention change, three days after it landed):
--
--   timeline.detection_hour       oldest bucket  2026-10-28 14:00Z   446 rows   (view says '7 days')
--   public.detection              oldest seen_at 2026-10-25 17:29Z   27,309,118 rows
--   public.v_audio_event_hour     oldest bucket  2026-10-25 17:00Z   714 rows   (plain view, no window)
--   /srv/media                    oldest segment 2026-10-27T01:29+08 76,786 files
--   schema_migrations             version 13, dirty false
--
-- The asymmetry is the whole symptom: the audio strip (an ordinary view, unwindowed) reaches 25 Oct
-- while the detection/objects strip (this materialized view) stops at 28 Oct, ~2.8 days of live
-- detections outside the strip. The rule this migration is the enforcer of: an applied migration is
-- history, so changing a horizon means a new version, never an edit.
--
-- The 14-day window matches prune's retention (home-ops prune.sql, `created_at < now() - interval
-- '14 days'`), and the refresh rebuilds the whole view, so late-landing detections - the object
-- detector runs hours behind the segment producer - are picked up at the next refresh.
--
-- Cost: the horizon is not what bounds the scan, retention is, because prune deletes the rows. Going
-- 7 -> 14 days roughly doubles the rows the aggregate reads (25.5M -> 27.3M live today) against the
-- hourly refresh's measured ~110 s, well inside the CronJob's 3600 s deadline. Output stays ~400
-- rows a day.
--
-- Refresh MATERIALIZED VIEW is deliberately not in this file: a plain (non-CONCURRENTLY) refresh
-- holds ACCESS EXCLUSIVE on the matview for the whole aggregate, which is the strip endpoint's only
-- read path. The migration is O(1); the fill is the hourly timeline-refresh job's job (its DO block
-- already falls back to a non-concurrent refresh for a view created WITH NO DATA), or the same
-- refresh.sql run by hand right after applying this.
BEGIN;

DROP MATERIALIZED VIEW IF EXISTS timeline.detection_hour CASCADE;

CREATE MATERIALIZED VIEW timeline.detection_hour AS
WITH detections AS (
  SELECT
    date_trunc('hour', seen_at) AS bucket,
    camera_id,
    count(*) AS detection_count,
    max(score) AS top_score,
    (array_agg(class_name ORDER BY score DESC, seen_at))[1] AS top_class_name,
    min(seen_at) AS first_seen_at,
    max(seen_at) AS last_seen_at
  FROM public.detection
  WHERE deleted_at IS NULL
    AND seen_at >= date_trunc('hour', now()) - interval '14 days'
  GROUP BY date_trunc('hour', seen_at), camera_id
), tracks AS (
  -- Objects are counted in the hour their track started, so the row reads as "new objects in this
  -- hour" rather than "objects visible in this hour".
  --
  -- Caveat worth knowing before this horizon is ever widened again: prune deletes detection,
  -- audio_event and video, but NOT track (measured 2026-11-04: oldest live track started_at
  -- 2026-10-14 14:12Z, 200,613 live rows, ~10k a day arriving), and detection.track_id is ON DELETE
  -- NO ACTION, so nothing cascades. A horizon wider than retention would therefore draw object bars
  -- for hours whose detections and footage are already deleted.
  SELECT
    date_trunc('hour', started_at) AS bucket,
    camera_id,
    count(*) AS object_count,
    max(max_score) AS top_score,
    (array_agg(class_name ORDER BY max_score DESC, started_at))[1] AS top_class_name,
    min(started_at) AS first_seen_at,
    max(ended_at) AS last_seen_at
  FROM public.track
  WHERE deleted_at IS NULL
    AND started_at >= date_trunc('hour', now()) - interval '14 days'
  GROUP BY date_trunc('hour', started_at), camera_id
)
SELECT
  coalesce(detections.bucket, tracks.bucket) AS bucket,
  coalesce(detections.camera_id, tracks.camera_id) AS camera_id,
  coalesce(detections.detection_count, 0) AS detection_count,
  coalesce(tracks.object_count, 0) AS object_count,
  coalesce(detections.top_score, tracks.top_score) AS top_score,
  coalesce(detections.top_class_name, tracks.top_class_name) AS top_class_name,
  coalesce(detections.first_seen_at, tracks.first_seen_at) AS first_seen_at,
  coalesce(detections.last_seen_at, tracks.last_seen_at) AS last_seen_at
FROM detections
FULL OUTER JOIN tracks ON detections.bucket = tracks.bucket AND detections.camera_id = tracks.camera_id
WITH NO DATA;

-- required by REFRESH ... CONCURRENTLY, and it is the access path the endpoint uses
CREATE UNIQUE INDEX detection_hour_bucket_camera_id ON timeline.detection_hour (bucket, camera_id);

COMMIT;
