SELECT event_object_table AS "таблица", trigger_name AS "триггер",
       action_timing AS "когда", string_agg(event_manipulation, ', ' ORDER BY event_manipulation) AS "события"
  FROM information_schema.triggers
 WHERE trigger_schema = 'public'
 GROUP BY 1, 2, 3
 ORDER BY 1, 3 DESC, 2;
