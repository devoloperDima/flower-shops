-- Количество строк во всех таблицах базы flower_shop
SELECT table_name AS "таблица",
       (xpath('/row/c/text()',
              query_to_xml('SELECT count(*) AS c FROM ' || quote_ident(table_name), false, true, '')))[1]::text::int
           AS "строк"
  FROM information_schema.tables
 WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
 ORDER BY 1;
