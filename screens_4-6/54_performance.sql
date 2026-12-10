SELECT full_name AS "сотрудник", position_name AS "должность", orders_total AS "заказов",
       round(completion_rate * 100) || '%' AS "выполн.", avg_assembly_min AS "сборка, мин",
       speed_index AS "скорость", round(on_time_rate * 100) || '%' AS "в срок", avg_rating AS "оценка",
       score AS "балл", rank_in_position AS "место", improve AS "улучшить"
  FROM fn_employee_performance(current_date - 90, current_date);
