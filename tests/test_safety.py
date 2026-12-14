"""Проверки блокировок и доступа. Только отдельная тестовая БД: часть тестов фиксирует изменения."""
import importlib.util
import os
from pathlib import Path
import sys
import threading
import time
import unittest

import psycopg2

import test_regressions as regression


@unittest.skipUnless(os.environ.get('FLOWER_TEST_DSN'), 'Нужна отдельная БД в FLOWER_TEST_DSN')
class SafetyChecks(unittest.TestCase):
    value = regression.DatabaseRegressions.value
    create_order = regression.DatabaseRegressions.create_order

    def setUp(self):
        self.dsn = os.environ['FLOWER_TEST_DSN']
        self.conn = psycopg2.connect(self.dsn)
        self.cur = self.conn.cursor()

    def tearDown(self):
        self.conn.rollback()
        self.conn.close()

    def prepare_schedule(self):
        self.conn.close()
        regression.DatabaseRegressions.setUp(self)
        self.cur.execute('INSERT INTO shop_product(shop_id,product_id,price) VALUES(2,3,2000) ON CONFLICT DO NOTHING')
        self.cur.execute('''INSERT INTO stock_batch(shop_id,material_id,qty_received,qty_left,expires_on)
                           SELECT sh,pm.material_id,1000,1000,current_date+30
                           FROM product_material pm CROSS JOIN generate_series(1,2) sh WHERE pm.product_id=3''')
        self.conn.commit()

    def test_reserved_and_unmanaged_roles_cannot_be_claimed(self):
        employee = self.value("SELECT employee_id FROM app_user WHERE login='seller.mikhailova'")
        self.cur.execute('CREATE ROLE "safety.unmanaged" LOGIN')
        for login in ('postgres', 'flower_app', 'grp_admin', 'pg_monitor', 'safety.unmanaged'):
            with self.subTest(login=login):
                self.cur.execute('SAVEPOINT protected_role')
                self.cur.execute('SET ROLE grp_admin')
                with self.assertRaises(psycopg2.errors.InsufficientPrivilege):
                    self.cur.execute('CALL sp_admin_create_user(%s,%s,%s,true)',(employee,login,'Check2026'))
                self.cur.execute('ROLLBACK TO SAVEPOINT protected_role')

    def test_editing_account_login_cannot_claim_an_unmanaged_role(self):
        employee = self.value("SELECT employee_id FROM app_user WHERE login='seller.mikhailova'")
        self.cur.execute('CREATE ROLE "safety.external" LOGIN')
        self.cur.execute('SET ROLE grp_admin')
        self.cur.execute("UPDATE app_user SET login='safety.external' WHERE employee_id=%s",(employee,))
        with self.assertRaises(psycopg2.errors.InsufficientPrivilege):
            self.cur.execute("CALL sp_admin_create_user(%s,'safety.external','Check2026',true)",(employee,))

    def test_blocked_web_session_cannot_read_or_create_orders(self):
        # Состояние сотрудника также проверяется при каждом новом HTTP-запросе.
        self.cur.execute('UPDATE employee SET is_active=true')
        self.conn.commit()
        spec = importlib.util.spec_from_file_location('flower_safety_app',Path(__file__).resolve().parents[1]/'app/app.py')
        mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = mod
        spec.loader.exec_module(mod)
        mod.DSN = self.dsn.replace('user=postgres','user=flower_app')
        mod.app.config.update(TESTING=True,SECRET_KEY='temporary-test-session-key')
        uid = self.value("SELECT user_id FROM app_user WHERE login='seller.semenov'")
        try:
            with mod.app.test_client() as client:
                client.post('/login',data={'login':'seller.semenov','password':'Flower2026'})
                self.assertEqual(client.get('/orders').status_code,200)
                self.cur.execute('CALL sp_admin_set_user_state(%s,false)',(uid,))
                self.conn.commit()
                r = client.post('/orders/new',data={})
                self.assertEqual(r.status_code,302)
                self.assertIn('/login',r.headers['Location'])
                self.assertEqual(client.get('/orders').status_code,302)
        finally:
            self.conn.rollback()
            self.cur.execute('CALL sp_admin_set_user_state(%s,true)',(uid,))
            self.conn.commit()

    def test_delete_order_retains_movements_and_returns_stock(self):
        self.prepare_schedule()
        before = self.value('SELECT fn_material_stock(1,4)')
        oid = self.create_order()
        self.cur.execute('DELETE FROM orders WHERE order_id=%s',(oid,))
        self.assertEqual(self.value('SELECT fn_material_stock(1,4)'),before)
        self.assertGreater(self.value("SELECT count(*) FROM stock_movement WHERE order_id IS NULL AND kind='return'"),0)
        self.assertEqual(self.value('SELECT count(*) FROM orders WHERE order_id=%s',(oid,)),0)

    def test_new_consumption_without_order_is_rejected(self):
        bid = self.value('SELECT batch_id FROM stock_batch LIMIT 1')
        with self.assertRaises(psycopg2.errors.CheckViolation):
            self.cur.execute("INSERT INTO stock_movement(batch_id,kind,quantity) VALUES(%s,'consume',1)",(bid,))

    def run_competing(self, first, second):
        result = {}
        ready = threading.Event()
        def worker():
            c = psycopg2.connect(self.dsn)
            result['pid'] = c.get_backend_pid()
            ready.set()
            try:
                second(c)
                c.commit()
                result['accepted'] = True
            except psycopg2.Error as exc:
                result['error'] = exc.pgcode
                c.rollback()
            finally:
                c.close()
        thread = threading.Thread(target=worker,daemon=True)
        thread.start()
        try:
            self.assertTrue(ready.wait(3))
            for _ in range(100):
                # Статистика не должна оставаться закешированной в транзакции наблюдателя.
                self.cur.execute('SELECT pg_stat_clear_snapshot()')
                self.cur.execute('SELECT wait_event_type FROM pg_stat_activity WHERE pid=%s',(result['pid'],))
                row = self.cur.fetchone()
                if row and row[0]=='Lock':
                    break
                if not thread.is_alive():
                    break
                time.sleep(.02)
            else:
                self.fail('Второй запрос не дождался блокировки')
        finally:
            first.commit()
            first.close()
            thread.join(10)
        self.assertFalse(thread.is_alive(),'Второй запрос не завершился')
        return result

    def insert_order(self, c, shop, phone):
        cur = c.cursor()
        cur.execute("SET statement_timeout='8s'")
        cur.execute('SET ROLE grp_admin')
        cur.execute("SELECT fn_create_order(%s,%s,'Параллельная проверка','pickup',%s,'[{\"product_id\":3,\"qty\":1}]')",(shop,phone,self.due))
        return cur.fetchone()[0]

    def test_concurrent_shops_cannot_double_book_shared_florist(self):
        self.prepare_schedule()
        first = psycopg2.connect(self.dsn)
        self.insert_order(first,1,'+79990001001')
        result = self.run_competing(first,lambda c:self.insert_order(c,2,'+79990001002'))
        self.assertNotIn('accepted',result)
        self.assertEqual(result.get('error'),'FLW01')
        self.assertEqual(self.value('SELECT count(*) FROM orders'),1)

    def test_concurrent_stock_does_not_accept_incomplete_consumption(self):
        self.prepare_schedule()
        self.cur.execute('UPDATE stock_batch SET qty_left=0 WHERE shop_id=1 AND material_id=4')
        bid = self.value('SELECT batch_id FROM stock_batch WHERE shop_id=1 AND material_id=4 ORDER BY expires_on DESC LIMIT 1')
        self.cur.execute('UPDATE stock_batch SET qty_left=21 WHERE batch_id=%s',(bid,))
        self.conn.commit()
        def raw_item(c):
            cur = c.cursor()
            cur.execute("SET statement_timeout='8s'")
            cur.execute('SET ROLE grp_admin')
            cur.execute('INSERT INTO orders(shop_id,customer_id,due_at) VALUES(1,1,%s) RETURNING order_id',(self.due,))
            oid = cur.fetchone()[0]
            cur.execute('INSERT INTO order_item(order_id,product_id,quantity) VALUES(%s,3,1)',(oid,))
        first = psycopg2.connect(self.dsn)
        raw_item(first)
        result = self.run_competing(first,raw_item)
        self.assertNotIn('accepted',result)
        self.assertEqual(result.get('error'),'FLW02')
        self.assertEqual(self.value('SELECT count(*) FROM orders'),1)
        self.assertEqual(self.value('SELECT fn_material_stock(1,4)'),0)


if __name__ == '__main__':
    unittest.main()
