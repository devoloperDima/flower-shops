"""Проверки на отдельной учебной БД: FLOWER_TEST_DSN='...' python -m unittest discover -s tests -v."""
import os
import unittest

import psycopg2


@unittest.skipUnless(os.environ.get('FLOWER_TEST_DSN'), 'Нужна отдельная БД в FLOWER_TEST_DSN')
class DatabaseRegressions(unittest.TestCase):
    def setUp(self):
        self.conn = psycopg2.connect(os.environ['FLOWER_TEST_DSN'])
        self.cur = self.conn.cursor()
        self.cur.execute('TRUNCATE orders RESTART IDENTITY CASCADE')
        self.cur.execute("UPDATE shop SET open_time='00:00', close_time='23:59', assembly_slots=10")
        self.cur.execute('UPDATE employee SET is_active=false')
        self.cur.execute("""SELECT e.employee_id FROM employee e JOIN position p USING (position_id)
                            WHERE p.name='Флорист' AND e.city_id=1 ORDER BY employee_id""")
        self.florist, self.other_florist = [x[0] for x in self.cur.fetchall()][:2]
        self.cur.execute("""SELECT e.employee_id FROM employee e JOIN position p USING (position_id)
                            WHERE p.name='Курьер' AND e.city_id=1 ORDER BY employee_id LIMIT 1""")
        self.courier = self.cur.fetchone()[0]
        self.cur.execute('UPDATE employee SET is_active=true WHERE employee_id=ANY(%s)',
                         ([self.florist, self.courier],))
        for employee in (self.florist, self.courier):
            self.cur.execute('''INSERT INTO employee_shop(employee_id, shop_id, city_id)
                                VALUES (%s,1,1),(%s,2,1) ON CONFLICT DO NOTHING''', (employee, employee))
        self.cur.execute("SELECT date_trunc('day',now()) + interval '7 days 15 hours'")
        self.due = self.cur.fetchone()[0]
        self.cur.execute("SELECT assembly_minutes FROM product WHERE product_id=3")
        self.minutes = self.cur.fetchone()[0]

    def tearDown(self):
        self.conn.rollback()
        self.conn.close()

    def value(self, query, args=()):
        self.cur.execute(query, args)
        return self.cur.fetchone()[0]

    def create_order(self, shop=1, kind='pickup', excluded=None, due=None):
        self.cur.execute('SET ROLE grp_admin')
        oid = self.value('''SELECT fn_create_order(%s,'+79990009999','Тестовый клиент',%s,%s,
                            '[{"product_id":3,"qty":1}]',%s,NULL,NULL,NULL,%s)''',
                         (shop, kind, due or self.due, 'Тестовый адрес' if kind=='delivery' else None, excluded))
        self.cur.execute('RESET ROLE')
        return oid

    def capacity(self, shop=2, kind='pickup', due=None, exclude=None):
        return self.value('SELECT fn_check_capacity(%s,%s,%s,%s,%s)',
                          (shop, due or self.due, self.minutes, kind, exclude))

    def test_excluded_flowers_are_not_required_consumed_or_returned(self):
        self.cur.execute('UPDATE stock_batch SET qty_left=0 WHERE shop_id=1 AND material_id=4')
        self.assertFalse(self.value("SELECT fn_items_available(1,'[{\"product_id\":3,\"qty\":1}]')"))
        oid = self.create_order(excluded=[4])
        self.assertEqual(self.value('SELECT count(*) FROM order_exclusion WHERE order_id=%s', (oid,)), 1)
        self.assertGreater(self.value("SELECT count(*) FROM stock_movement WHERE order_id=%s AND kind='consume'", (oid,)), 0)
        self.cur.execute('UPDATE order_item SET quantity=2 WHERE order_id=%s', (oid,))
        self.cur.execute("SET ROLE grp_admin")
        self.cur.execute("UPDATE orders SET status='cancelled' WHERE order_id=%s", (oid,))
        self.cur.execute('RESET ROLE')
        self.assertEqual(self.value('''SELECT count(*) FROM stock_movement m JOIN stock_batch b USING(batch_id)
                                      WHERE m.order_id=%s AND b.material_id=4''', (oid,)), 0)
        self.assertEqual(self.value("SELECT fn_material_stock(1,4)"), 0)

    def test_unassigned_florist_is_not_promised_to_two_shops(self):
        oid = self.create_order()
        self.assertIsNotNone(self.capacity())
        self.assertIsNone(self.capacity(exclude=oid))
        self.assertIsNone(self.value("SELECT fn_check_capacity(2,%s+make_interval(mins=>%s),%s,'pickup')",
                                     (self.due,self.minutes,self.minutes)))

    def test_in_stock_excluded_flowers_remain_untouched(self):
        before = self.value('SELECT fn_material_stock(1,4)')
        self.assertGreater(before, 0)
        oid = self.create_order(excluded=[4])
        self.assertEqual(self.value('SELECT fn_material_stock(1,4)'), before)
        self.assertEqual(self.value('''SELECT count(*) FROM stock_movement m JOIN stock_batch b USING(batch_id)
                                      WHERE m.order_id=%s AND b.material_id=4''', (oid,)), 0)

    def test_assigned_florist_is_busy_in_other_shop(self):
        oid = self.create_order()
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s', (self.florist,oid))
        self.assertIsNotNone(self.capacity())

    def test_other_assigned_employee_does_not_block_free_shared_florist(self):
        oid = self.create_order()
        self.cur.execute('UPDATE employee SET is_active=true WHERE employee_id=%s',(self.other_florist,))
        self.cur.execute('''INSERT INTO employee_shop(employee_id,shop_id,city_id) VALUES(%s,1,1)
                            ON CONFLICT DO NOTHING''',(self.other_florist,))
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(self.other_florist,oid))
        self.assertIsNone(self.capacity())

    def test_shared_courier_is_busy_even_with_nonoverlapping_assembly(self):
        oid = self.create_order(kind='delivery')
        self.cur.execute('SELECT %s::timestamptz+interval \'30 minutes\'',(self.due,))
        due = self.cur.fetchone()[0]
        self.assertIsNotNone(self.capacity(kind='delivery',due=due))
        self.cur.execute('UPDATE orders SET courier_id=%s WHERE order_id=%s',(self.courier,oid))
        self.assertIsNotNone(self.capacity(kind='delivery',due=due))

    def test_same_shop_assembly_limit_still_applies(self):
        self.create_order()
        self.assertIsNotNone(self.capacity(shop=1))

    def test_block_reactivate_and_reset_direct_role(self):
        employee = self.value("SELECT employee_id FROM app_user WHERE login='seller.mikhailova'")
        self.cur.execute("UPDATE employee SET is_active=true WHERE employee_id=%s",(employee,))
        self.cur.execute("CALL sp_admin_create_user(%s,'regression.seller','Before2026',true)",(employee,))
        old_verifier = self.value("SELECT rolpassword FROM pg_authid WHERE rolname='regression.seller'")
        uid = self.value("SELECT user_id FROM app_user WHERE login='regression.seller'")
        self.cur.execute('CALL sp_admin_set_user_state(%s,false)',(uid,))
        self.assertFalse(self.value("SELECT rolcanlogin FROM pg_roles WHERE rolname='regression.seller'"))
        self.assertFalse(self.value('SELECT is_active FROM app_user WHERE user_id=%s',(uid,)))
        self.cur.execute("SET password_encryption='md5'")
        self.cur.execute("CALL sp_admin_set_user_state(%s,true,'After2026')",(uid,))
        self.assertTrue(self.value("SELECT rolcanlogin FROM pg_roles WHERE rolname='regression.seller'"))
        self.assertTrue(self.value("SELECT password_hash=crypt('After2026',password_hash) FROM app_user WHERE user_id=%s",(uid,)))
        self.assertTrue(self.value("SELECT rolpassword LIKE 'SCRAM-SHA-256$%%' FROM pg_authid WHERE rolname='regression.seller'"))
        self.assertNotEqual(self.value("SELECT rolpassword FROM pg_authid WHERE rolname='regression.seller'"),old_verifier)
        self.assertGreater(self.value("SELECT count(*) FROM fn_authenticate('regression.seller','After2026')"),0)

    def test_web_only_account_does_not_get_a_direct_role(self):
        uid = self.value("SELECT user_id FROM app_user WHERE login='seller.mikhailova'")
        self.cur.execute('CALL sp_admin_set_user_state(%s,true)',(uid,))
        self.cur.execute('CALL sp_admin_set_user_state(%s,false)',(uid,))
        self.assertEqual(self.value("SELECT count(*) FROM pg_roles WHERE rolname='seller.mikhailova'"),0)


if __name__ == '__main__':
    unittest.main()
