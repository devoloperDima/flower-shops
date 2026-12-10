\set ON_ERROR_STOP 0
\set ON_ERROR_ROLLBACK on
\set QUIET on
BEGIN;
\set QUIET off
\echo '--- верный пароль'
SELECT user_id, employee_id, full_name, position_name, db_group, shop_ids FROM fn_authenticate('manager.popova', 'Flower2026');
\echo '--- неверный пароль (пустой результат, счётчик ошибок растёт)'
SELECT * FROM fn_authenticate('manager.popova', 'wrong-password');
SELECT login, failed_attempts FROM app_user WHERE login = 'manager.popova';
\echo '--- учётная запись не активирована администратором'
SELECT * FROM fn_authenticate('seller.mikhailova', 'Alina2026');
\echo '--- после 5 неудачных попыток вход блокируется'
UPDATE app_user SET failed_attempts = 5 WHERE login = 'manager.popova';
SELECT * FROM fn_authenticate('manager.popova', 'Flower2026');
\set QUIET on
ROLLBACK;
