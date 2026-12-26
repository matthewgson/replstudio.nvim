-- Demo data for the parquet viewer:  polars -f sales.sql
COPY (
  SELECT
    order_id, order_date, customer, city, region, product, units, unit_price, discount,
    CAST(ROUND(units * unit_price * (1 - discount), 2) AS DECIMAL(12, 2)) AS revenue,
    shipped_at, ship_mode, returned, note, tags
  FROM (
    SELECT
      i AS order_id,
      DATE '2025-01-01' + (i % 365) * INTERVAL '1 day' AS order_date,
      ARRAY['Ava Chen', 'Noah Patel', 'Mia Garcia', 'Liam Okafor', 'Zoe Müller', 'Kenji Sato'][1 + (i * 5) % 6] AS customer,
      ARRAY['Tampa', 'Austin', 'Denver', 'Boston', 'Seattle', 'Chicago'][1 + (i * 3) % 6] AS city,
      ARRAY['North', 'South', 'East', 'West'][1 + i % 4] AS region,
      ARRAY['Laptop', 'Monitor', 'Keyboard', 'Mouse', 'Dock', 'Headset'][1 + (i * 7) % 6] AS product,
      1 + (i * 13) % 9 AS units,
      CAST(ROUND(19.99 + ((i * 37) % 2000) / 3.0, 2) AS DECIMAL(10, 2)) AS unit_price,
      CAST(((i * 11) % 4) * 0.05 AS DOUBLE) AS discount,
      TIMESTAMP '2025-01-01 08:00:00' + (i * 7 % 525600) * INTERVAL '1 minute' AS shipped_at,
      ARRAY['Ground', 'Express', 'Overnight'][1 + i % 3] AS ship_mode,
      (i * 31) % 17 = 0 AS returned,
      CASE WHEN i % 5 = 0 THEN NULL
           ELSE ARRAY['Left at the front desk, customer asked for a call before delivery',
                      'Gift wrap requested', 'Expedite: replacement for a damaged unit',
                      'Delivered to the loading dock, signed by J. Rivera'][1 + i % 4]
      END AS note,
      CASE i % 4 WHEN 0 THEN ARRAY['priority', 'web'] WHEN 1 THEN ARRAY['web', 'b2b', 'promo']
                 WHEN 2 THEN ARRAY['b2b', 'promo'] ELSE ARRAY_FILTER(ARRAY[''], lambda x: x <> '') END AS tags
    FROM range(1, 1250001) t(i)
  )
) TO 'sales.parquet';
