--
-- back to the 7-day horizon, i.e. what migration 00010 actually created
--
-- This is 00010's definition verbatim, not 00010's file: 00010 was edited in place to say 14 days
-- after it had already run, so the file no longer describes the view that exists. Rolling back has
-- to undo the live state, not the file history.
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
    AND seen_at >= date_trunc('hour', now()) - interval '7 days'
  GROUP BY date_trunc('hour', seen_at), camera_id
), tracks AS (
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
    AND started_at >= date_trunc('hour', now()) - interval '7 days'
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

CREATE UNIQUE INDEX detection_hour_bucket_camera_id ON timeline.detection_hour (bucket, camera_id);

COMMIT;
