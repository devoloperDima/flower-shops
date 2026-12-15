"""Проверки требований ТЗ на одноразовой базе, включая операции с фиксацией."""
import io
import os
import unittest

import psycopg2
from openpyxl import load_workbook

import test_safety as safety
import test_workflows as workflows


@unittest.skipUnless(os.environ.get('FLOWER_TEST_DSN'), 'Нужна одноразовая FLOWER_TEST_DSN')
class RequirementsChecks(unittest.TestCase):
    setUp = workflows.WorkflowChecks.setUp
    tearDown = workflows.WorkflowChecks.tearDown
    value = workflows.WorkflowChecks.value
    prepare_schedule = workflows.WorkflowChecks.prepare_schedule
    create_order = workflows.WorkflowChecks.create_order
    login = workflows.WorkflowChecks.login
    run_competing = safety.SafetyChecks.run_competing

    def test_normalized_workplaces_validate_links_and_city_changes(self):
        self.assertEqual(self.value("SELECT count(*) FROM information_schema.columns WHERE table_name='employee_shop' AND column_name='city_id'"), 0)
        for sql, args in [
            ('INSERT INTO employee_shop(employee_id,shop_id) VALUES(%s,5)', (self.florist,)),
            ('UPDATE employee SET city_id=2 WHERE employee_id=%s', (self.florist,)),
            ('UPDATE shop SET city_id=2 WHERE shop_id=1', ()),
        ]:
            self.cur.execute('SAVEPOINT city_check')
            with self.assertRaises(psycopg2.errors.CheckViolation):
                self.cur.execute(sql, args)
            self.cur.execute('ROLLBACK TO SAVEPOINT city_check')

    def test_concurrent_city_change_cannot_accept_stale_workplace(self):
        self.cur.execute("INSERT INTO employee(last_name,first_name,birth_date,phone,position_id,salary,city_id) VALUES('Тест','Город','1990-01-01','+79999990801',4,50000,1) RETURNING employee_id")
        emp = self.cur.fetchone()[0]
        self.conn.commit()
        first = psycopg2.connect(self.dsn)
        with first.cursor() as cur:
            cur.execute('UPDATE employee SET city_id=2 WHERE employee_id=%s', (emp,))
        def link(c):
            with c.cursor() as cur:
                cur.execute("SET statement_timeout='8s'")
                cur.execute('INSERT INTO employee_shop(employee_id,shop_id) VALUES(%s,1)', (emp,))
        result = self.run_competing(first, link)
        self.assertEqual(result.get('error'), '23514')
        self.assertEqual(self.value('SELECT count(*) FROM employee_shop WHERE employee_id=%s', (emp,)), 0)

    def test_manager_cannot_read_foreign_totals_clients_or_stock_functions(self):
        self.cur.execute("INSERT INTO customer(full_name,phone) VALUES('Другой клиент','+79999990802') RETURNING customer_id")
        cid = self.cur.fetchone()[0]
        self.cur.execute('INSERT INTO orders(shop_id,customer_id,due_at) VALUES(5,%s,%s) RETURNING order_id', (cid,self.due))
        oid = self.cur.fetchone()[0]
        self.cur.execute("SET session_replication_role='replica'")
        self.cur.execute('INSERT INTO order_item(order_id,product_id,quantity,unit_price) VALUES(%s,3,1,1000)', (oid,))
        self.cur.execute("SET session_replication_role='origin'")
        self.cur.execute('SET SESSION AUTHORIZATION "manager.popova"')
        self.assertEqual(self.value('SELECT count(*) FROM v_order_total WHERE order_id=%s',(oid,)),0)
        self.assertEqual(self.value('SELECT count(*) FROM customer WHERE customer_id=%s',(cid,)),0)
        self.cur.execute("UPDATE customer SET full_name='Нельзя' WHERE customer_id=%s",(cid,))
        self.assertEqual(self.cur.rowcount,0)
        for function in ('fn_material_stock','fn_max_producible'):
            self.cur.execute('SAVEPOINT foreign_stock')
            with self.assertRaises(psycopg2.errors.InsufficientPrivilege):
                self.cur.execute(f'SELECT {function}(5,1)')
            self.cur.execute('ROLLBACK TO SAVEPOINT foreign_stock')
        self.cur.execute('SAVEPOINT internal_function')
        with self.assertRaises(psycopg2.errors.InsufficientPrivilege):
            self.cur.execute('SELECT fn_material_stock_internal(5,1)')

    def test_manager_maintenance_leaves_foreign_batches_untouched(self):
        ids=[]
        for shop in (1,5):
            self.cur.execute("INSERT INTO stock_batch(shop_id,material_id,received_at,expires_on,qty_received,qty_left) VALUES(%s,1,now()-interval '2 days',current_date-1,5,5) RETURNING batch_id",(shop,))
            ids.append(self.cur.fetchone()[0])
        self.cur.execute('SET SESSION AUTHORIZATION "manager.popova"')
        self.cur.execute('CALL sp_daily_maintenance()')
        self.cur.execute('RESET SESSION AUTHORIZATION')
        self.assertEqual(self.value('SELECT qty_left FROM stock_batch WHERE batch_id=%s',(ids[0],)),0)
        self.assertEqual(self.value('SELECT qty_left FROM stock_batch WHERE batch_id=%s',(ids[1],)),5)

    def test_assortment_expires_without_a_stock_write_or_scheduled_job(self):
        self.cur.execute("SET TIMEZONE='Etc/GMT+12'")
        self.cur.execute('UPDATE stock_batch SET qty_left=0 WHERE shop_id=1 AND material_id IN (SELECT material_id FROM product_material WHERE product_id=3)')
        self.cur.execute('''INSERT INTO stock_batch(shop_id,material_id,received_at,expires_on,qty_received,qty_left)
                            SELECT 1,material_id,current_date::timestamptz,current_date,1000,1000 FROM product_material WHERE product_id=3''')
        self.assertTrue(self.value('SELECT is_available FROM v_assortment WHERE shop_id=1 AND product_id=3'))
        self.cur.execute("SET TIMEZONE='Etc/GMT-14'")
        self.assertFalse(self.value('SELECT is_available FROM v_assortment WHERE shop_id=1 AND product_id=3'))
        self.assertEqual(self.value('SELECT can_make FROM v_assortment WHERE shop_id=1 AND product_id=3'),0)

    def ready_order(self,kind='pickup'):
        oid=self.create_order(kind=kind)
        self.cur.execute('SET ROLE grp_admin')
        self.cur.execute('UPDATE orders SET florist_id=%s WHERE order_id=%s',(self.florist,oid))
        for status in ('accepted','assembling','ready'):
            self.cur.execute('UPDATE orders SET status=%s WHERE order_id=%s',(status,oid))
        self.cur.execute('RESET ROLE')
        return oid

    def test_seller_assigns_courier_without_changing_florist(self):
        oid=self.ready_order('delivery');self.conn.commit()
        with self.mod.app.test_client() as client:
            self.login(client,'seller.semenov','Flower2026')
            response=client.post(f'/orders/{oid}',data={'action':'assign','courier_id':str(self.courier),'florist_id':'99999'},follow_redirects=True)
            self.assertEqual(response.status_code,200)
            self.assertNotIn('Недостаточно прав',response.get_data(as_text=True))
        self.assertEqual(self.value('SELECT courier_id FROM orders WHERE order_id=%s',(oid,)),self.courier)
        self.assertEqual(self.value('SELECT florist_id FROM orders WHERE order_id=%s',(oid,)),self.florist)

    def test_admin_creates_and_edits_catalog_and_recipe(self):
        with self.mod.app.test_client() as client:
            self.login(client)
            self.assertEqual(client.get('/products/new').status_code,200)
            response=client.post('/products/new',data={'name':'Тестовый букет ТЗ','category_id':'1','assembly_minutes':'12','description':'Описание','mat_4':'3'})
            self.assertEqual(response.status_code,302)
            pid=self.value("SELECT product_id FROM product WHERE name='Тестовый букет ТЗ'")
            self.assertEqual(self.value('SELECT quantity FROM product_material WHERE product_id=%s AND material_id=4',(pid,)),3)
            self.assertEqual(client.get(f'/products/{pid}/edit').status_code,200)
            response=client.post(f'/products/{pid}/edit',data={'name':'Обновлённый букет ТЗ','category_id':'2','assembly_minutes':'25','description':'Новый состав','mat_1':'2','mat_4':'0'})
            self.assertEqual(response.status_code,302)
            self.assertEqual(self.value('SELECT assembly_minutes FROM product WHERE product_id=%s',(pid,)),25)
            self.assertEqual(self.value('SELECT array_agg(material_id) FROM product_material WHERE product_id=%s',(pid,)),[1])
        with self.mod.app.test_client() as client:
            self.login(client,'seller.semenov','Flower2026')
            self.assertEqual(client.get(f'/products/{pid}/edit').status_code,403)

    def order_form(self,qty=1,excluded=None):
        f={'due_date':self.due.strftime('%Y-%m-%d'),'due_time':self.due.strftime('%H:%M'),
           'kind':'pickup','qty_3':str(qty),'address':'','palette':'Розовая','card':'Открытка','wishes':'Аккуратно'}
        if excluded:f['exclude']=[str(x) for x in excluded]
        return f

    def test_order_editor_reconciles_exclusions_quantities_and_preserves_price(self):
        before=self.value('SELECT fn_material_stock(1,4)');oid=self.create_order()
        price=self.value('SELECT unit_price FROM order_item WHERE order_id=%s',(oid,))
        self.cur.execute('UPDATE shop_product SET price=price+100,is_on_sale=false WHERE shop_id=1 AND product_id=3')
        self.cur.execute('UPDATE product SET is_archived=true WHERE product_id=3');self.conn.commit()
        with self.mod.app.test_client() as client:
            self.login(client,'manager.popova','Flower2026')
            self.assertEqual(client.get(f'/orders/{oid}/edit').status_code,200)
            response=client.post(f'/orders/{oid}/edit',data=self.order_form(2,[4]))
            self.assertEqual(response.status_code,302)
            self.assertEqual(self.value('SELECT fn_material_stock(1,4)'),before)
            self.assertEqual(self.value('SELECT quantity FROM order_item WHERE order_id=%s',(oid,)),2)
            self.assertEqual(self.value('SELECT unit_price FROM order_item WHERE order_id=%s',(oid,)),price)
            self.assertEqual(client.post(f'/orders/{oid}/edit',data=self.order_form(2)).status_code,302)
            need=self.value('SELECT quantity FROM product_material WHERE product_id=3 AND material_id=4')
            self.assertEqual(self.value('SELECT fn_material_stock(1,4)'),before-2*need)
            self.assertEqual(self.value('SELECT count(*) FROM order_exclusion WHERE order_id=%s',(oid,)),0)
        self.cur.execute('UPDATE product SET is_archived=false WHERE product_id=3')
        self.cur.execute('UPDATE shop_product SET is_on_sale=true WHERE shop_id=1 AND product_id=3');self.conn.commit()

    def test_order_editor_rolls_back_all_changes_on_shortage(self):
        oid=self.create_order();self.conn.commit()
        stock=self.value('SELECT fn_material_stock(1,4)')
        with self.mod.app.test_client() as client:
            self.login(client,'manager.popova','Flower2026')
            response=client.post(f'/orders/{oid}/edit',data=self.order_form(30000),follow_redirects=True)
            self.assertEqual(response.status_code,200)
            self.assertIn('Не хватает материалов',response.get_data(as_text=True))
        self.assertEqual(self.value('SELECT fn_material_stock(1,4)'),stock)
        self.assertEqual(self.value('SELECT quantity FROM order_item WHERE order_id=%s',(oid,)),1)
        self.assertIsNone(self.value('SELECT wishes FROM orders WHERE order_id=%s',(oid,)))

    def test_period_applies_to_every_excel_sheet(self):
        oid=self.ready_order();self.cur.execute('SET ROLE grp_admin')
        self.cur.execute("UPDATE orders SET status='completed' WHERE order_id=%s",(oid,));self.cur.execute('RESET ROLE');self.conn.commit()
        self.assertEqual(self.value("SELECT orders_completed FROM v_report_network_revenue"),1)
        with self.mod.app.test_client() as client:
            self.login(client,'analyst','Analyst2026')
            response=client.get('/reports/export.xlsx?from=1900-01-01&to=1900-01-02')
            self.assertEqual(response.status_code,200)
            wb=load_workbook(io.BytesIO(response.data),read_only=True,data_only=True)
            network=list(wb['Сеть'].values)
            self.assertEqual(network[2][1],0);self.assertEqual(network[3][1],0)
            self.assertEqual(sum(r[1] for r in list(wb['Доход магазинов'].values)[1:]),0)
            self.assertEqual(wb['Доход по месяцам'].max_row,1)
            self.assertEqual(sum(r[4] for r in list(wb['Популярность'].values)[1:]),0)

    def test_order_creation_reuses_customer_without_overwriting_other_shop_name(self):
        self.cur.execute("INSERT INTO customer(full_name,phone) VALUES('Существующее имя','+79999990803') RETURNING customer_id")
        cid=self.cur.fetchone()[0];self.conn.commit()
        f=self.order_form();f.update(shop_id='1',phone='+79999990803',customer='Другое имя')
        with self.mod.app.test_client() as client:
            self.login(client,'manager.popova','Flower2026')
            self.assertEqual(client.post('/orders/new',data=f).status_code,302)
        self.assertEqual(self.value('SELECT full_name FROM customer WHERE customer_id=%s',(cid,)),'Существующее имя')
        self.assertEqual(self.value('SELECT count(*) FROM orders WHERE customer_id=%s AND shop_id=1',(cid,)),1)
