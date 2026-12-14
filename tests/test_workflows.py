"""Проверки форм, прав и жизненного цикла. Используется только одноразовая БД."""
from datetime import timedelta
import importlib.util
import os
from pathlib import Path
import sys
import unittest

import psycopg2
from psycopg2.extras import RealDictCursor

import test_regressions as regression
import test_safety as safety


@unittest.skipUnless(os.environ.get('FLOWER_TEST_DSN'), 'Нужна одноразовая FLOWER_TEST_DSN')
class WorkflowChecks(unittest.TestCase):
    value = regression.DatabaseRegressions.value
    create_order = regression.DatabaseRegressions.create_order
    prepare_schedule = safety.SafetyChecks.prepare_schedule

    def setUp(self):
        self.dsn = os.environ['FLOWER_TEST_DSN']
        self.conn = psycopg2.connect(self.dsn)
        self.prepare_schedule()
        self.cur.execute('UPDATE employee SET is_active=true')
        self.conn.commit()
        spec = importlib.util.spec_from_file_location('workflow_app',Path(__file__).resolve().parents[1]/'app/app.py')
        self.mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = self.mod
        spec.loader.exec_module(self.mod)
        self.mod.DSN = self.dsn.replace('user=postgres','user=flower_app')
        self.mod.app.config.update(TESTING=True,SECRET_KEY='temporary-workflow-test-key')

    def tearDown(self):
        self.conn.rollback()
        self.conn.close()

    def login(self, client, user='admin', password='Admin2026'):
        r = client.post('/login',data={'login':user,'password':password})
        self.assertEqual(r.status_code,302)
        with client.session_transaction() as sess:
            self.assertIn('user',sess)

    def employee_form(self):
        with self.conn.cursor(cursor_factory=RealDictCursor) as c:
            c.execute("SELECT * FROM employee WHERE employee_id=(SELECT employee_id FROM app_user WHERE login='manager.popova')")
            e = c.fetchone()
        fields=['last_name','first_name','middle_name','birth_date','hire_date','phone','email','position_id','salary','city_id','about']
        data={k:str(e[k]) if e[k] is not None else '' for k in fields}
        data['is_active']='on'
        self.cur.execute('SELECT shop_id FROM employee_shop WHERE employee_id=%s',(e['employee_id'],))
        data['shops']=[str(r[0]) for r in self.cur.fetchall()]
        return e,data

    def test_position_change_revokes_old_direct_privileges(self):
        e,data=self.employee_form()
        data['position_id']=str(self.value("SELECT position_id FROM position WHERE name='Продавец'"))
        try:
            with self.mod.app.test_client() as client:
                self.login(client)
                self.assertEqual(client.post(f"/employees/{e['employee_id']}/edit",data=data).status_code,302)
            self.assertFalse(self.value("SELECT pg_has_role('manager.popova','grp_manager','MEMBER')"))
            self.assertTrue(self.value("SELECT pg_has_role('manager.popova','grp_seller','MEMBER')"))
            self.assertFalse(self.value("SELECT has_table_privilege('manager.popova','orders','DELETE')"))
        finally:
            self.conn.rollback()
            self.cur.execute('UPDATE employee SET position_id=%s WHERE employee_id=%s',(e['position_id'],e['employee_id']))
            self.conn.commit()

    def test_self_password_change_updates_both_password_stores(self):
        uid=self.value("SELECT user_id FROM app_user WHERE login='seller.semenov'")
        before=self.value("SELECT rolpassword FROM pg_authid WHERE rolname='seller.semenov'")
        try:
            with self.mod.app.test_client() as client:
                self.login(client,'seller.semenov','Flower2026')
                r=client.post('/profile',data={'old':'Flower2026','new':'Changed2026','new2':'Changed2026'})
                self.assertEqual(r.status_code,200)
            self.assertTrue(self.value("SELECT password_hash=crypt('Changed2026',password_hash) FROM app_user WHERE user_id=%s",(uid,)))
            self.assertNotEqual(before,self.value("SELECT rolpassword FROM pg_authid WHERE rolname='seller.semenov'"))
            self.assertTrue(self.value("SELECT rolpassword LIKE 'SCRAM-SHA-256$%%' FROM pg_authid WHERE rolname='seller.semenov'"))
        finally:
            self.conn.rollback()
            self.cur.execute("CALL sp_admin_set_user_state(%s,true,'Flower2026')",(uid,))
            self.conn.commit()

    def test_no_assigned_shop_has_a_clear_message(self):
        self.cur.execute("DELETE FROM employee_shop WHERE employee_id=(SELECT employee_id FROM app_user WHERE login='seller.semenov')")
        self.conn.commit()
        with self.mod.app.test_client() as client:
            self.login(client,'seller.semenov','Flower2026')
            r=client.get('/orders/new')
            self.assertEqual(r.status_code,409)
            self.assertIn('Нет доступных магазинов',r.get_data(as_text=True))
        # Восстановление для остальных тестов.
        self.cur.execute("INSERT INTO employee_shop(employee_id,shop_id,city_id) SELECT employee_id,1,1 FROM app_user WHERE login='seller.semenov'")
        self.conn.commit()

    def test_city_transfer_and_invalid_transfer_are_atomic(self):
        e,data=self.employee_form()
        original=data.copy()
        data.update(city_id='2',shops=['5'])
        try:
            with self.mod.app.test_client() as client:
                self.login(client)
                self.assertEqual(client.post(f"/employees/{e['employee_id']}/edit",data=data).status_code,302)
                self.assertEqual(self.value('SELECT city_id FROM employee WHERE employee_id=%s',(e['employee_id'],)),2)
                self.assertEqual(self.value('SELECT array_agg(shop_id) FROM employee_shop WHERE employee_id=%s',(e['employee_id'],)),[5])
                # Магазин другого города отклоняется без потери действующей привязки.
                data.update(city_id='1',shops=['5'])
                self.assertEqual(client.post(f"/employees/{e['employee_id']}/edit",data=data).status_code,200)
                self.assertEqual(self.value('SELECT city_id FROM employee WHERE employee_id=%s',(e['employee_id'],)),2)
                self.assertEqual(client.post(f"/employees/{e['employee_id']}/edit",data=original).status_code,302)
        finally:
            self.conn.rollback()
            self.cur.execute('DELETE FROM employee_shop WHERE employee_id=%s',(e['employee_id'],))
            self.cur.execute('UPDATE employee SET city_id=%s WHERE employee_id=%s',(e['city_id'],e['employee_id']))
            for shop in original['shops']:
                self.cur.execute('INSERT INTO employee_shop(employee_id,shop_id,city_id) VALUES(%s,%s,%s)',(e['employee_id'],shop,e['city_id']))
            self.conn.commit()

    def shared_orders(self, kind='pickup'):
        self.cur.execute("SELECT employee_id FROM employee JOIN position USING(position_id) WHERE position.name='Флорист' AND city_id=1 ORDER BY employee_id LIMIT 2")
        staff=[r[0] for r in self.cur.fetchall()]
        for emp in staff+[self.courier]:
            self.cur.execute('INSERT INTO employee_shop(employee_id,shop_id,city_id) VALUES(%s,1,1),(%s,2,1) ON CONFLICT DO NOTHING',(emp,emp))
        a=self.create_order(shop=1,kind=kind)
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(staff[0],a))
        if kind=='delivery':
            self.cur.execute('UPDATE orders SET courier_id=%s WHERE order_id=%s',(self.courier,a))
        b=self.create_order(shop=2,kind=kind)
        return a,b,staff

    def test_manual_assignment_rejects_busy_florist_on_site(self):
        a,b,staff=self.shared_orders()
        self.conn.commit()
        with self.mod.app.test_client() as client:
            self.login(client)
            r=client.post(f'/orders/{b}',data={'action':'assign','florist_id':str(staff[0]),'courier_id':''},follow_redirects=True)
            self.assertEqual(r.status_code,200)
            self.assertIn('уже занят',r.get_data(as_text=True))
        self.assertIsNone(self.value('SELECT florist_id FROM orders WHERE order_id=%s',(b,)))
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(staff[1],b))

    def test_manual_assignment_rejects_busy_courier(self):
        # Второй курьер позволяет принять второй заказ до явного назначения.
        position=self.value("SELECT position_id FROM position WHERE name='Курьер'")
        self.cur.execute("INSERT INTO employee(last_name,first_name,birth_date,hire_date,phone,position_id,salary,city_id) VALUES('Тест','Курьер','1990-01-01',current_date,'+79999990088',%s,50000,1) RETURNING employee_id",(position,))
        second=self.cur.fetchone()[0]
        self.cur.execute('INSERT INTO employee_shop(employee_id,shop_id,city_id) VALUES(%s,1,1),(%s,2,1)',(second,second))
        a,b,staff=self.shared_orders('delivery')
        self.cur.execute('SAVEPOINT courier_check')
        with self.assertRaises(psycopg2.Error):
            self.cur.execute('UPDATE orders SET courier_id=%s WHERE order_id=%s',(self.courier,b))
        self.cur.execute('ROLLBACK TO SAVEPOINT courier_check')
        self.cur.execute('UPDATE orders SET courier_id=%s WHERE order_id=%s',(second,b))

    def test_cannot_add_items_to_completed_or_cancelled_order(self):
        oid=self.create_order()
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(self.florist,oid))
        for status in ['accepted','assembling','ready','completed']:
            self.cur.execute('UPDATE orders SET status=%s WHERE order_id=%s',(status,oid))
        cancelled=self.create_order(due=self.due.replace(hour=17))
        self.cur.execute("SET ROLE grp_admin")
        self.cur.execute("UPDATE orders SET status='cancelled' WHERE order_id=%s",(cancelled,))
        self.cur.execute('RESET ROLE')
        for order in [oid,cancelled]:
            self.cur.execute('SAVEPOINT historical')
            self.cur.execute('SET SESSION AUTHORIZATION "manager.popova"')
            with self.assertRaises(psycopg2.Error):
                self.cur.execute('INSERT INTO order_item(order_id,product_id,quantity) VALUES(%s,1,1)',(order,))
            self.cur.execute('ROLLBACK TO SAVEPOINT historical')

    def test_assigned_staff_conflict_is_checked_after_due_or_quantity_change(self):
        a=self.create_order()
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(self.florist,a))
        b=self.create_order(due=self.due+timedelta(minutes=self.minutes))
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(self.florist,b))
        self.cur.execute('SAVEPOINT changed_due')
        with self.assertRaises(psycopg2.Error):
            self.cur.execute('UPDATE orders SET due_at=%s WHERE order_id=%s',(self.due,b))
        self.cur.execute('ROLLBACK TO SAVEPOINT changed_due')
        self.cur.execute('SAVEPOINT changed_quantity')
        with self.assertRaises(psycopg2.Error):
            self.cur.execute('UPDATE order_item SET quantity=2 WHERE order_id=%s',(b,))
        self.cur.execute('ROLLBACK TO SAVEPOINT changed_quantity')
        self.assertEqual(self.value('SELECT quantity FROM order_item WHERE order_id=%s',(b,)),1)

    def test_invalid_inputs_return_400(self):
        with self.mod.app.test_client() as client:
            self.login(client)
            for path in ['/orders/new?shop_id=abc','/reports?from=abc','/orders?date_from=bad',
                         '/assortment?category_id=abc','/stock?shop=bad',
                         '/api/alternatives?shop_id=1&items=bad&date=2026-12-20&time=18:00&kind=pickup']:
                # Параметр фильтра категории называется category.
                path=path.replace('category_id=','category=')
                with self.subTest(path=path):self.assertEqual(client.get(path).status_code,400)
            self.assertEqual(client.post('/orders/new',data={'shop_id':'1','qty_3':'abc'}).status_code,400)
        with self.mod.app.test_client() as client:
            r=client.post('/register',data={'login':'test','password':'Test2026','password2':'Test2026','employee_id':'abc','phone':'+79991112233'})
            self.assertEqual(r.status_code,400)

    def test_authentication_rejects_null_and_empty_passwords(self):
        for password in [None,'']:
            self.cur.execute('SAVEPOINT invalid_password')
            self.cur.execute('SET ROLE flower_app')
            with self.assertRaises(psycopg2.errors.InvalidPassword):
                self.cur.execute("SELECT * FROM fn_authenticate('admin',%s)",(password,))
            self.cur.execute('ROLLBACK TO SAVEPOINT invalid_password')


if __name__ == '__main__':
    unittest.main()
