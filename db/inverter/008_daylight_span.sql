-- =============================================================================
-- fronius-bridge: per-device inverter schema (migration 008)
--
-- Judge data completeness by the samples, not by the power they carry.
--
-- 006 bounded coverage and continuity by the first/last sample with non-zero
-- ac_power_active. That made both follow the weather: on a dull winter day
-- the inverter is awake and answering from before sunrise, but feeds in an
-- hour or more later, and the day was flagged although no sample was lost.
--
-- This migration replaces the function: the span is the first..last sample,
-- clipped to sunrise..sunset. Clipping also discards the night samples that
-- an inverter with standby disabled delivers, the reason 005 introduced
-- production bounds. production_start/production_end keep their meaning and
-- remain the record of when the inverter actually fed in.
--
-- Both metrics are now capped at 1, so a value over 1 no longer hints at a
-- wrong site horizon.
--
-- Existing daily rows are not touched. To adopt the new definition for the
-- days still inside sample retention, per inverter schema run e.g.
--   SELECT compute_inverter_energy(d), public.compute_site_energy(d)
--     FROM (SELECT DISTINCT (time AT TIME ZONE current_setting('TimeZone')
--          )::date AS d FROM samples) days;
-- The retention guard preserves rows whose samples have aged out.
--
-- ASCII only: this file is folded into the binary via #embed into a char
-- array, so any non-ASCII byte would break the build.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- compute_inverter_energy(target_day, tz)
--
-- Computes this inverter's daily production as the delta of the ac_energy
-- counter across the day and upserts one row into daily. The day's first/last
-- counter readings and their timestamps are stored alongside the delta for
-- the cross-midnight gap-estimator.
--
-- The quality metrics judge the samples taken in daylight (see the header):
-- coverage is their first..last span over the expected daylight from
-- solar_daylight() (public, fed lat/long and horizon from public.site),
-- continuity the share of the expected 30-second buckets present in that
-- span. coverage below v_coverage_min is flagged 'needs review', as is zero
-- production. These measure data completeness, not production health: an
-- inverter that answers but feeds in late shows in production_start instead.
--
-- complete and continuous are the positive forms of the two flags; they
-- diverge on a mid-day collection gap, which continuity sees but span-based
-- coverage cannot. continuous gates the simulated site rollup. With no site
-- coordinates, daylight is unknown: nothing is clipped, the denominator falls
-- back to the whole day (DST-correct) and only the zero-production flag
-- applies.
--
-- Returns the day, the produced kWh and a notes string (NULL when clean).
--
-- SET search_path FROM CURRENT binds the function to this device's schema,
-- so samples/daily resolve here and the timescaledb helpers in public. tz
-- defaults to the session TimeZone; target_day is a wall-clock day in that
-- zone, keeping 23h/25h DST days correct.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION compute_inverter_energy(
    target_day DATE,
    tz         TEXT DEFAULT current_setting('TimeZone')
)
RETURNS TABLE (out_day          DATE,
              out_produced_kwh  DOUBLE PRECISION,
              out_notes         TEXT)
LANGUAGE plpgsql
SET search_path FROM CURRENT
AS $$
DECLARE
    day_start  TIMESTAMPTZ    := (target_day::TIMESTAMP AT TIME ZONE tz);
    day_end    TIMESTAMPTZ    := ((target_day + 1)::TIMESTAMP AT TIME ZONE tz);
    full_secs  INTEGER        := EXTRACT(EPOCH FROM (day_end - day_start))::INTEGER;
    -- Review thresholds: span and buckets must each cover this fraction of
    -- the expected daylight.
    v_coverage_min   CONSTANT NUMERIC := 0.90;
    v_continuity_min CONSTANT NUMERIC := 0.90;
    v_count    INTEGER;
    v_first_t  TIMESTAMPTZ;
    v_last_t   TIMESTAMPTZ;
    v_first    DOUBLE PRECISION;   -- ac_energy counter at first sample
    v_last     DOUBLE PRECISION;   -- ac_energy counter at last sample
    v_lat      DOUBLE PRECISION;   -- site coords, for the daylight denominator
    v_lon      DOUBLE PRECISION;
    v_horizon  DOUBLE PRECISION;   -- site horizon angle for solar_daylight
    v_daylight INTEGER;            -- expected daylight seconds; NULL if no coords
    v_sunrise  TIMESTAMPTZ;        -- daylight bounds; NULL without coords or
    v_sunset   TIMESTAMPTZ;        -- when the sun does not rise/set that day
    v_prod_lo  TIMESTAMPTZ;        -- production bounds: first/last sample with
    v_prod_hi  TIMESTAMPTZ;        -- non-zero power; stored as
                                   -- production_start/production_end
    v_span_lo  TIMESTAMPTZ;        -- metric bounds: first/last sample, clipped
    v_span_hi  TIMESTAMPTZ;        -- to the daylight bounds
    v_span     INTEGER;            -- daylight sample span in seconds
    v_coverage DOUBLE PRECISION;   -- span / daylight (or / day when no coords)
    v_complete BOOLEAN;            -- day fully measured (positive form)
    v_observed   INTEGER;          -- distinct 30s buckets between the bounds
    v_continuity DOUBLE PRECISION; -- observed / expected buckets (gap-aware)
    v_continuous BOOLEAN;          -- buckets densely cover the daylight
    v_produced DOUBLE PRECISION;   -- daily production (last - first counter)
    v_notes    TEXT;
BEGIN
    -- Whole-day pass: counter delta and boundary readings. Deliberately
    -- ignores the daylight bounds -- the counter is frozen at night, and the
    -- gap-estimator wants the outermost observed boundaries.
    SELECT count(*), min(time), max(time),
           first(ac_energy, time), last(ac_energy, time)
      INTO v_count, v_first_t, v_last_t, v_first, v_last
      FROM samples
     WHERE time >= day_start AND time < day_end
       AND ac_energy IS NOT NULL;

    -- Retention guard: recomputing a day whose samples have aged out would
    -- overwrite a good row with zeros, so preserve it and only report. A
    -- genuinely empty new day still gets its zero row below.
    IF v_count = 0 AND EXISTS (SELECT 1 FROM daily WHERE day = target_day) THEN
        out_day          := target_day;
        out_produced_kwh := NULL;
        out_notes        := 'no samples for day; existing row preserved';
        RETURN NEXT;
        RETURN;
    END IF;

    -- Expected daylight for the day. NULL (no coords) or 0 (polar night)
    -- means we cannot judge against daylight.
    SELECT latitude, longitude, horizon_deg INTO v_lat, v_lon, v_horizon
      FROM public.site;
    IF v_lat IS NOT NULL AND v_lon IS NOT NULL THEN
        SELECT seconds, sunrise, sunset
          INTO v_daylight, v_sunrise, v_sunset
          FROM public.solar_daylight(v_lat, v_lon, target_day, tz, v_horizon);
    END IF;

    -- Production bounds: first/last producing sample, stored raw (NULL when
    -- the day never produced). Informational: the metrics do not use them.
    SELECT min(time), max(time)
      INTO v_prod_lo, v_prod_hi
      FROM samples
     WHERE time >= day_start AND time < day_end
       AND ac_power_active > 0;

    -- GREATEST/LEAST ignore NULLs, so unknown daylight bounds clip nothing. A
    -- day sampled only in the dark yields inverted bounds: a span of 0.
    v_span_lo := GREATEST(v_first_t, v_sunrise);
    v_span_hi := LEAST(v_last_t, v_sunset);

    v_span := CASE WHEN v_count > 0
                   THEN GREATEST(EXTRACT(EPOCH FROM (v_span_hi - v_span_lo)),
                                 0)::INTEGER
                   ELSE 0 END;

    v_coverage := CASE
        WHEN v_count = 0 THEN 0
        WHEN v_daylight IS NOT NULL AND v_daylight > 0
            THEN v_span::DOUBLE PRECISION / v_daylight
        ELSE v_span::DOUBLE PRECISION / full_secs
    END;

    -- Continuity numerator: distinct 30-second windows holding at least one
    -- sample between the bounds (NULL-power included -- collection evidence
    -- either way). Buckets are aligned to the clock, not to sunrise, so a full
    -- day can touch one more than expected; hence the cap below.
    SELECT count(DISTINCT time_bucket('30 seconds', time)) INTO v_observed
      FROM samples
     WHERE time >= v_span_lo AND time <= v_span_hi;

    v_continuity := CASE
        WHEN v_count = 0 THEN 0
        WHEN v_daylight IS NOT NULL AND v_daylight > 0
            THEN LEAST(v_observed * 30.0 / v_daylight, 1.0)
        ELSE v_observed * 30.0 / full_secs
    END;

    v_produced := CASE
        WHEN v_count = 0 OR v_first IS NULL OR v_last IS NULL OR v_last < v_first
        THEN NULL ELSE v_last - v_first
    END;

    -- The coverage flag only applies when daylight is known (otherwise
    -- coverage is whole-day and not a quality signal).
    v_notes := CASE
        WHEN v_count = 0        THEN 'no samples for day'
        WHEN v_produced IS NULL THEN 'counter unavailable or went backwards'
        WHEN v_produced = 0     THEN 'needs review: zero production'
        WHEN v_daylight IS NOT NULL AND v_daylight > 0
             AND v_coverage < v_coverage_min
             THEN format('needs review: coverage %s%% (%s/%s s)',
                         round(100.0 * v_coverage), v_span, v_daylight)
        ELSE NULL
    END;

    -- Positive forms of the two review flags; with daylight unknown neither
    -- fires on the fallback denominator.
    v_complete := v_produced IS NOT NULL AND v_produced > 0
                  AND (v_daylight IS NULL OR v_daylight = 0
                       OR v_coverage >= v_coverage_min);
    v_continuous := v_count > 0
                    AND (v_daylight IS NULL OR v_daylight = 0
                         OR v_continuity >= v_continuity_min);

    INSERT INTO daily AS d
        (day, produced_kwh, coverage, complete, continuity, continuous,
         sample_count, first_ts, last_ts, first_kwh, last_kwh,
         production_start, production_end, computed_at)
    VALUES
        (target_day, v_produced, v_coverage, v_complete, v_continuity, v_continuous,
         v_count, v_first_t, v_last_t, v_first, v_last,
         v_prod_lo, v_prod_hi, now())
    ON CONFLICT (day) DO UPDATE
        SET produced_kwh     = EXCLUDED.produced_kwh,
            coverage         = EXCLUDED.coverage,
            complete         = EXCLUDED.complete,
            continuity       = EXCLUDED.continuity,
            continuous       = EXCLUDED.continuous,
            sample_count     = EXCLUDED.sample_count,
            first_ts         = EXCLUDED.first_ts,
            last_ts          = EXCLUDED.last_ts,
            first_kwh        = EXCLUDED.first_kwh,
            last_kwh         = EXCLUDED.last_kwh,
            production_start = EXCLUDED.production_start,
            production_end   = EXCLUDED.production_end,
            computed_at      = EXCLUDED.computed_at;

    out_day          := target_day;
    out_produced_kwh := v_produced;
    out_notes        := v_notes;
    RETURN NEXT;
END;
$$;
