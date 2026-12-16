BEGIN;

LOCK TABLE raw.position IN SHARE ROW EXCLUSIVE MODE;

DO $$
BEGIN
    IF (SELECT COUNT(*) FROM raw.position) <> 271757 THEN
        RAISE EXCEPTION 'Unexpected total record count';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM raw.position
        WHERE position_id > 198186
          AND run_window_start IS DISTINCT FROM 1796929371795
    ) <> 44 THEN
        RAISE EXCEPTION 'Unexpected mismatch count';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM raw.position
        WHERE position_id > 198186
          AND run_no = 5
          AND run_window_start = 1796927406456
          AND b_id IN (100460,101029,101441,102085,102402)
          AND dt < 1796929371795
          AND dt + 90000 >= 1796929371795
          AND st >= 1796929371795
    ) <> 44 THEN
        RAISE EXCEPTION 'Repair validation failed';
    END IF;
END $$;

UPDATE raw.position
SET run_no = 6,
    run_window_start = 1796929371795
WHERE position_id > 198186
  AND run_no = 5
  AND run_window_start = 1796927406456
  AND b_id IN (100460,101029,101441,102085,102402)
  AND dt < 1796929371795
  AND dt + 90000 >= 1796929371795
  AND st >= 1796929371795;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM raw.position
        WHERE position_id > 198186
          AND run_window_start IS DISTINCT FROM 1796929371795
    ) THEN
        RAISE EXCEPTION 'Unresolved run assignments';
    END IF;
END $$;

COMMIT;
