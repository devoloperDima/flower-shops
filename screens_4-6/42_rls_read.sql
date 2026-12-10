\set QUIET on
BEGIN;
CREATE TABLE public.rls_demo ("пользователь" name, "сотр." int, "мои магазины" text, "заказов видно" bigint,
                              "магазины в заказах" text, "сотрудников видно" bigint, "позиций ассортимента" bigint);
GRANT INSERT ON public.rls_demo TO PUBLIC;
\set q 'INSERT INTO rls_demo SELECT current_user, current_employee_id(), fn_my_shops()::text, (SELECT count(*) FROM orders), (SELECT string_agg(DISTINCT shop_id::text, \',\' ORDER BY shop_id::text) FROM orders), (SELECT count(*) FROM employee), (SELECT count(*) FROM shop_product)'
SET SESSION AUTHORIZATION admin;              :q; RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION analyst;            :q; RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION "manager.popova";   :q; RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION "manager.sokolova"; :q; RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION "florist.morozova"; :q; RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION "seller.semenov";   :q; RESET SESSION AUTHORIZATION;
\set QUIET off
SELECT * FROM rls_demo;
\set QUIET on
ROLLBACK;
