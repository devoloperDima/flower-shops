
import io
import json
import os
from datetime import date, datetime, timedelta
from decimal import Decimal, InvalidOperation
from functools import wraps

import psycopg2
import psycopg2.extras
from flask import (Flask, abort, flash, g, redirect, render_template, request,
                   send_file, session, url_for)
from openpyxl import Workbook
from openpyxl.styles import Font, PatternFill
from werkzeug.datastructures import MultiDict

DSN = os.environ.get(
    "FLOWER_DSN",
    "host=127.0.0.1 port=5432 dbname=flower_shop user=flower_app password=FlowerApp#2026")

app = Flask(__name__)
app.secret_key = os.environ.get("FLOWER_SECRET", "dev-secret-change-me")
app.config.update(SESSION_COOKIE_HTTPONLY=True, SESSION_COOKIE_SAMESITE="Lax",
                  PERMANENT_SESSION_LIFETIME=timedelta(hours=8))

GROUPS = {"grp_admin", "grp_analyst", "grp_manager", "grp_florist", "grp_seller"}
ROLE_NAMES = {"grp_admin": "Администратор", "grp_analyst": "Аналитик", "grp_manager": "Менеджер",
              "grp_florist": "Флорист", "grp_seller": "Продавец"}
STATUS = {"new": "Новый", "accepted": "Принят", "assembling": "Собирается", "ready": "Готов",
          "delivering": "Доставляется", "completed": "Выполнен", "cancelled": "Отменён"}
STATUS_COLOR = {"new": "secondary", "accepted": "info", "assembling": "warning", "ready": "primary",
                "delivering": "primary", "completed": "success", "cancelled": "danger"}
REQ_STATUS = {"new": "Новая", "approved": "Одобрена", "ordered": "Заказана у поставщика",
              "received": "Получена", "rejected": "Отклонена"}
KIND = {"pickup": "Самовывоз", "delivery": "Доставка"}

# Переходы статусов, которые показываются кнопками (окончательную проверку делает триггер)
TRANSITIONS = {
    "new": ["accepted", "cancelled"], "accepted": ["assembling", "cancelled"],
    "assembling": ["ready", "cancelled"], "ready": ["delivering", "completed", "cancelled"],
    "delivering": ["completed", "cancelled"],
}
ROLE_STATUSES = {"grp_florist": {"assembling", "ready"},
                 "grp_seller": {"accepted", "delivering", "completed"}}



def db():
    """Соединение текущего запроса, переключённое в группу пользователя."""
    if "db" not in g:
        g.db = psycopg2.connect(DSN, cursor_factory=psycopg2.extras.RealDictCursor)
        user = session.get("user")
        if user:
            with g.db.cursor() as cur:
                cur.execute("SELECT fn_session_valid(%s, %s, %s) AS valid",
                            (user.get("user_id"), user.get("employee_id"), user.get("group")))
                if user.get("group") not in GROUPS or not cur.fetchone()["valid"]:
                    session.clear()
                    abort(401)
                cur.execute(f'SET ROLE "{user["group"]}"')
                cur.execute("SELECT set_config('app.employee_id', %s, false)", (str(user["employee_id"]),))
            g.db.commit()
    return g.db


@app.teardown_appcontext
def close_db(exc):
    conn = g.pop("db", None)
    if conn is not None:
        conn.close()


def q(sql, params=None, one=False):
    with db().cursor() as cur:
        cur.execute(sql, params)
        rows = cur.fetchall() if cur.description else None
    return (rows[0] if rows else None) if one else rows


def ex(sql, params=None):
    """Выполнить изменяющий запрос; при ошибке СУБД — откат и сообщение пользователю."""
    try:
        with db().cursor() as cur:
            cur.execute(sql, params)
            res = cur.fetchone() if cur.description else None
        db().commit()
        return True, res
    except psycopg2.Error as e:
        db().rollback()
        flash(pg_message(e), "danger")
        return False, e


def input_int(value, label, minimum=1):
    try:
        number = int(value)
    except (ValueError, TypeError):
        abort(400, description=f'{label}: укажите целое число')
    if number < minimum:
        abort(400, description=f'{label}: значение должно быть не меньше {minimum}')
    return number


def input_date(value, label):
    try:
        parsed = date.fromisoformat(value)
        if parsed.isoformat() != value:
            raise ValueError
        return parsed
    except (ValueError, TypeError):
        abort(400, description=f'{label}: укажите дату в формате ГГГГ-ММ-ДД')


def input_decimal(value, label, minimum=Decimal('0')):
    try:
        number = Decimal(str(value))
        if not number.is_finite() or number < minimum:
            raise InvalidOperation
        return number
    except (InvalidOperation, ValueError):
        abort(400, description=f'{label}: укажите число не меньше {minimum}')


def pg_message(e):
    if e.pgcode == "42501" or (e.diag.message_primary or "").startswith("permission denied"):
        return "Недостаточно прав для выполнения операции"
    if e.pgcode == "23505":
        return "Запись с такими данными уже существует"
    if e.pgcode == "23514":
        return "Значение не прошло проверку ограничений: " + (e.diag.constraint_name or "")
    return e.diag.message_primary or str(e)



def login_required(*groups):
    def deco(fn):
        @wraps(fn)
        def wrapper(*a, **kw):
            user = session.get("user")
            if not user:
                return redirect(url_for("login", next=request.path))
            db()
            if groups and user["group"] not in groups:
                abort(403)
            return fn(*a, **kw)
        return wrapper
    return deco


def role():
    return session["user"]["group"]


@app.context_processor
def inject():
    return dict(user=session.get("user"), ROLE_NAMES=ROLE_NAMES, STATUS=STATUS,
                STATUS_COLOR=STATUS_COLOR, REQ_STATUS=REQ_STATUS, KIND=KIND)


@app.template_filter("money")
def money(v):
    return "—" if v is None else f"{v:,.0f} ₽".replace(",", " ")


@app.template_filter("dt")
def dt(v):
    return "" if v is None else v.strftime("%d.%m.%Y %H:%M")


@app.errorhandler(400)
def invalid_input(error):
    return render_template('error.html', msg=error.description), 400


@app.errorhandler(403)
def forbidden(_):
    return render_template("error.html", msg="Раздел недоступен для вашей роли"), 403


@app.errorhandler(401)
def session_expired(_):
    return redirect(url_for("login"))


@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "POST":
        try:
            row = q("SELECT * FROM fn_authenticate(%s, %s)",
                    (request.form["login"].strip(), request.form["password"]), one=True)
            db().commit()   # сохраняем счётчик неудачных попыток / время входа
        except psycopg2.Error as e:
            db().rollback()
            flash(pg_message(e), "danger")
            return render_template("login.html")
        if not row:
            flash("Неверный логин или пароль", "danger")
            return render_template("login.html")
        session.clear()
        session.permanent = True
        session["user"] = {"user_id": row["user_id"], "employee_id": row["employee_id"],
                           "name": row["full_name"], "position": row["position_name"],
                           "group": row["db_group"], "shops": row["shop_ids"]}
        return redirect(request.args.get("next") or url_for("index"))
    return render_template("login.html")


@app.route("/register", methods=["GET", "POST"])
def register():
    if request.method == "POST":
        f = request.form
        if f["password"] != f["password2"]:
            flash("Пароли не совпадают", "danger")
        else:
            ok, _ = ex("SELECT fn_register(%s, %s, %s, %s)",
                       (f["login"].strip(), f["password"], input_int(f["employee_id"], "Номер сотрудника"), f["phone"].strip()))
            if ok:
                flash("Заявка на регистрацию отправлена. Вход станет доступен после активации администратором.",
                      "success")
                return redirect(url_for("login"))
    return render_template("register.html")


@app.route("/logout")
def logout():
    session.clear()
    return redirect(url_for("login"))


@app.route("/profile", methods=["GET", "POST"])
@login_required()
def profile():
    if request.method == "POST":
        if request.form["new"] != request.form["new2"]:
            flash("Новые пароли не совпадают", "danger")
        else:
            ok, _ = ex("CALL sp_change_own_password(%s, %s)", (request.form["old"], request.form["new"]))
            if ok:
                flash("Пароль изменён", "success")
    me = q("SELECT phone, email, hire_date FROM employee WHERE employee_id = current_employee_id()", one=True)
    return render_template("profile.html", me=me)



@app.route("/")
@login_required()
def index():
    r = role()
    stats = {}
    if r in ("grp_admin", "grp_analyst"):
        stats = q("SELECT * FROM v_report_network_revenue", one=True)
    if r != "grp_analyst":
        stats_orders = q("""SELECT status, count(*) AS n FROM v_order_summary
                             WHERE status NOT IN ('completed','cancelled') GROUP BY status""")
        stats["orders"] = {x["status"]: x["n"] for x in stats_orders}
        stats["today"] = q("""SELECT * FROM v_order_summary
                               WHERE status NOT IN ('completed','cancelled')
                               ORDER BY due_at LIMIT 8""")
    if r in ("grp_admin", "grp_manager", "grp_florist"):
        stats["expiring"] = q("SELECT * FROM v_batches_expiring ORDER BY expires_on LIMIT 8")
        stats["requests"] = q("""SELECT count(*) AS n FROM purchase_request
                                  WHERE status IN ('new','approved','ordered')""", one=True)["n"]
    if r == "grp_admin":
        stats["pending_users"] = q("SELECT count(*) AS n FROM app_user WHERE NOT is_active", one=True)["n"]
    return render_template("index.html", stats=stats)



@app.route("/shops")
@login_required()
def shops():
    return render_template("shops.html", shops=q("SELECT * FROM v_shop_info ORDER BY city, name"))


@app.route("/shops/new", methods=["GET", "POST"])
@app.route("/shops/<int:shop_id>/edit", methods=["GET", "POST"])
@login_required("grp_admin")
def shop_edit(shop_id=None):
    if request.method == "POST":
        f = request.form
        vals = (f["name"], f["format_id"], f["city_id"], f["address"], f["postal_code"], f["phone"],
                f["email"] or None, f["open_time"], f["close_time"], f["assembly_slots"],
                f["latitude"] or None, f["longitude"] or None, "is_active" in f)
        if shop_id:
            ok, _ = ex("""UPDATE shop SET name=%s, format_id=%s, city_id=%s, address=%s, postal_code=%s,
                          phone=%s, email=%s, open_time=%s, close_time=%s, assembly_slots=%s,
                          latitude=%s, longitude=%s, is_active=%s WHERE shop_id=%s""", vals + (shop_id,))
        else:
            ok, _ = ex("""INSERT INTO shop (name, format_id, city_id, address, postal_code, phone, email,
                          open_time, close_time, assembly_slots, latitude, longitude, is_active)
                          VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""", vals)
        if ok:
            flash("Магазин сохранён", "success")
            return redirect(url_for("shops"))
    shop = q("SELECT * FROM shop WHERE shop_id=%s", (shop_id,), one=True) if shop_id else None
    return render_template("shop_edit.html", shop=shop, cities=q("SELECT * FROM city ORDER BY name"),
                           formats=q("SELECT * FROM shop_format ORDER BY name"))



@app.route("/employees")
@login_required("grp_admin", "grp_analyst", "grp_manager")
def employees():
    if role() == "grp_manager":
        rows = q("""SELECT p.employee_id, p.short_name AS full_name, p.position,
                           e.phone, e.email, e.hire_date
                      FROM v_employee_public p JOIN employee e USING (employee_id) ORDER BY 3, 2""")
        return render_template("employees.html", rows=rows, full=False)
    rows = q("SELECT * FROM v_employee_info ORDER BY position, full_name")
    return render_template("employees.html", rows=rows, full=True)


@app.route("/employees/new", methods=["GET", "POST"])
@app.route("/employees/<int:emp_id>/edit", methods=["GET", "POST"])
@login_required("grp_admin")
def employee_edit(emp_id=None):
    if request.method == "POST":
        f = request.form
        vals = (f["last_name"], f["first_name"], f["middle_name"] or None, f["birth_date"], f["hire_date"],
                f["phone"], f["email"] or None, f["position_id"], f["salary"], f["city_id"],
                f["about"] or None, "is_active" in f)
        try:
            with db().cursor() as cur:
                if emp_id:
                    cur.execute('SELECT city_id FROM employee WHERE employee_id=%s FOR UPDATE', (emp_id,))
                    old = cur.fetchone()
                    if old is None:
                        abort(404)
                    if old['city_id'] != input_int(f['city_id'], 'Номер города'):
                        cur.execute('DELETE FROM employee_shop WHERE employee_id=%s', (emp_id,))
                    cur.execute("""UPDATE employee SET last_name=%s, first_name=%s, middle_name=%s,
                                   birth_date=%s, hire_date=%s, phone=%s, email=%s, position_id=%s,
                                   salary=%s, city_id=%s, about=%s, is_active=%s
                                   WHERE employee_id=%s""", vals + (emp_id,))
                else:
                    cur.execute("""INSERT INTO employee (last_name, first_name, middle_name, birth_date,
                                   hire_date, phone, email, position_id, salary, city_id, about, is_active)
                                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)
                                   RETURNING employee_id""", vals)
                    emp_id = cur.fetchone()["employee_id"]
                shops_sel = [input_int(s, "Номер магазина") for s in f.getlist("shops")]
                cur.execute("DELETE FROM employee_shop WHERE employee_id=%s AND shop_id <> ALL(%s)",
                            (emp_id, shops_sel))
                for s in shops_sel:
                    cur.execute("""INSERT INTO employee_shop (employee_id, shop_id) VALUES (%s,%s)
                                   ON CONFLICT DO NOTHING""", (emp_id, s))
            db().commit()
            flash("Сотрудник сохранён", "success")
            return redirect(url_for("employees"))
        except psycopg2.Error as e:
            db().rollback()
            msg = pg_message(e)
            if e.pgcode == "23503" and "employee_shop" in (e.diag.table_name or ""):
                msg = "Сотрудник может работать только в магазинах своего города"
            flash(msg, "danger")
    emp = q("SELECT * FROM employee WHERE employee_id=%s", (emp_id,), one=True) if emp_id else None
    emp_shops = [r["shop_id"] for r in q("SELECT shop_id FROM employee_shop WHERE employee_id=%s", (emp_id,))] \
        if emp_id else []
    return render_template("employee_edit.html", emp=emp, emp_shops=emp_shops,
                           positions=q("SELECT * FROM position ORDER BY position_id"),
                           cities=q("SELECT * FROM city ORDER BY name"),
                           shops=q("SELECT shop_id, name, city_id FROM shop ORDER BY name"))



@app.route("/assortment", methods=["GET", "POST"])
@login_required("grp_admin", "grp_manager", "grp_florist", "grp_seller", "grp_analyst")
def assortment():
    if request.method == "POST":
        f = request.form
        if f["action"] == "toggle" and role() in ("grp_admin", "grp_manager"):
            ex("UPDATE shop_product SET is_on_sale = NOT is_on_sale WHERE shop_id=%s AND product_id=%s",
               (f["shop_id"], f["product_id"]))
        elif f["action"] == "price" and role() == "grp_admin":
            ex("UPDATE shop_product SET price=%s WHERE shop_id=%s AND product_id=%s",
               (input_decimal(f["price"], "Цена", Decimal('0.01')), f["shop_id"], f["product_id"]))
        elif f["action"] == "add" and role() == "grp_admin":
            if ex("INSERT INTO shop_product (shop_id, product_id, price) VALUES (%s,%s,%s)",
                  (f["shop_id"], f["product_id"], input_decimal(f["price"], "Цена", Decimal('0.01'))))[0]:
                flash("Позиция добавлена в ассортимент", "success")
        return redirect(request.full_path)

    a = request.args
    where, params = ["true"], []
    if a.get("shop"):
        where.append("shop_id = %s"); params.append(input_int(a["shop"], "Номер магазина"))
    if a.get("category"):
        where.append("category_id = %s"); params.append(input_int(a["category"], "Категория"))
    if a.get("search"):
        where.append("product ILIKE %s"); params.append(f"%{a['search']}%")
    if a.get("price_min"):
        where.append("price >= %s"); params.append(input_decimal(a["price_min"], "Цена от"))
    if a.get("price_max"):
        where.append("price <= %s"); params.append(input_decimal(a["price_max"], "Цена до"))
    if a.get("available"):
        where.append("is_available AND is_on_sale")
    if a.get("max_minutes"):
        where.append("assembly_minutes <= %s"); params.append(input_int(a["max_minutes"], "Время сборки"))
    order = {"price": "price", "price_desc": "price DESC", "name": "product",
             "time": "assembly_minutes"}.get(a.get("sort"), "shop_name, category, product")
    rows = q(f"SELECT * FROM v_assortment WHERE {' AND '.join(where)} ORDER BY {order}", params)
    return render_template("assortment.html", rows=rows,
                           shops=q("SELECT shop_id, name FROM shop WHERE shop_id = ANY(fn_my_shops()) ORDER BY name"),
                           categories=q("SELECT * FROM category ORDER BY name"),
                           products=q("SELECT product_id, name FROM product WHERE NOT is_archived ORDER BY name"),
                           catalog=q("SELECT p.*, c.name AS category FROM product p JOIN category c USING(category_id) ORDER BY p.name")
                           if role() == "grp_admin" else [])


@app.route('/products/new', methods=['GET', 'POST'])
@app.route('/products/<int:product_id>/edit', methods=['GET', 'POST'])
@login_required('grp_admin')
def product_edit(product_id=None):
    product = q('SELECT * FROM product WHERE product_id=%s', (product_id,), one=True) if product_id else None
    if product_id and not product:
        abort(404)
    if request.method == 'POST':
        f = request.form
        minutes = input_int(f['assembly_minutes'], 'Время сборки')
        if minutes > 480:
            abort(400, description='Время сборки должно быть не больше 480 минут')
        recipe = [(input_int(k[4:], 'Материал'), input_decimal(v, 'Количество материала'))
                  for k, v in f.items() if k.startswith('mat_') and v]
        recipe = [(mid, qty) for mid, qty in recipe if qty > 0]
        if not f['name'].strip() or not recipe:
            abort(400, description='Укажите название и хотя бы один материал техкарты')
        try:
            with db().cursor() as cur:
                vals = (f['name'].strip(), input_int(f['category_id'], 'Категория'),
                        f.get('description') or None, minutes, 'is_archived' in f)
                if product_id:
                    cur.execute('SELECT product_id FROM product WHERE product_id=%s FOR UPDATE', (product_id,))
                    cur.execute('UPDATE product SET name=%s,category_id=%s,description=%s,assembly_minutes=%s,is_archived=%s WHERE product_id=%s', vals+(product_id,))
                else:
                    cur.execute('INSERT INTO product(name,category_id,description,assembly_minutes,is_archived) VALUES(%s,%s,%s,%s,%s) RETURNING product_id', vals)
                    product_id = cur.fetchone()['product_id']
                cur.execute('DELETE FROM product_material WHERE product_id=%s', (product_id,))
                for mid, qty in recipe:
                    cur.execute('INSERT INTO product_material(product_id,material_id,quantity) VALUES(%s,%s,%s)', (product_id,mid,qty))
            db().commit()
            flash('Букет и состав сохранены', 'success')
            return redirect(url_for('assortment'))
        except psycopg2.Error as exc:
            db().rollback()
            flash(pg_message(exc), 'danger')
    recipe = {r['material_id']:r['quantity'] for r in q('SELECT material_id,quantity FROM product_material WHERE product_id=%s', (product_id,))} if product_id else {}
    return render_template('product_edit.html', product=product, recipe=recipe,
                           categories=q('SELECT * FROM category ORDER BY name'),
                           materials=q('SELECT * FROM material ORDER BY name'))



@app.route("/orders")
@login_required("grp_admin", "grp_manager", "grp_florist", "grp_seller", "grp_analyst")
def orders():
    a = request.args
    where, params = ["true"], []
    if a.get("shop"):
        where.append("shop_id = %s"); params.append(input_int(a["shop"], "Номер магазина"))
    if a.get("status") == "active":
        where.append("status NOT IN ('completed','cancelled')")
    elif a.get("status"):
        where.append("status = %s"); params.append(a["status"])
    if a.get("kind"):
        where.append("kind = %s"); params.append(a["kind"])
    if a.get("date_from"):
        where.append("due_at >= %s"); params.append(input_date(a["date_from"], "Начало периода"))
    if a.get("date_to"):
        where.append("due_at < %s::date + 1"); params.append(input_date(a["date_to"], "Конец периода"))
    if a.get("search"):
        where.append("(customer ILIKE %s OR customer_phone LIKE %s OR order_id::text = %s)")
        params += [f"%{a['search']}%", f"%{a['search']}%", a["search"]]
    if role() == "grp_florist" and not a:
        where.append("status IN ('accepted','assembling')")
    rows = q(f"""SELECT * FROM v_order_summary WHERE {' AND '.join(where)}
                 ORDER BY (status IN ('completed','cancelled')), due_at DESC LIMIT 300""", params)
    return render_template("orders.html", rows=rows,
                           shops=q("SELECT shop_id, name FROM shop WHERE shop_id = ANY(fn_my_shops()) ORDER BY name"))


@app.route("/orders/new", methods=["GET", "POST"])
@login_required("grp_admin", "grp_manager", "grp_seller")
def order_new():
    my_shops = q("SELECT shop_id, name FROM shop WHERE shop_id = ANY(fn_my_shops()) AND is_active ORDER BY name")
    f = request.form if request.method == "POST" else request.args
    if not my_shops:
        return render_template('error.html', msg='Нет доступных магазинов. Обратитесь к администратору для назначения места работы.'), 409
    shop_id = input_int(f.get("shop_id") or my_shops[0]["shop_id"], 'Номер магазина')
    if not any(shop['shop_id'] == shop_id for shop in my_shops):
        abort(403)
    alternatives = None

    if request.method == "POST":
        items = [{"product_id": input_int(k[4:], "Номер товара"), "qty": input_int(v, "Количество", minimum=0)}
                 for k, v in f.items() if k.startswith("qty_") and v and input_int(v, "Количество", minimum=0) > 0]
        due = f"{f['due_date']} {f['due_time']}"
        try:
            with db().cursor() as cur:
                cur.execute("""SELECT fn_create_order(%s, %s, %s, %s, %s::timestamptz, %s::jsonb, %s, %s, %s, %s, %s)
                               AS id""",
                            (shop_id, f["phone"].strip(), f["customer"].strip(), f["kind"], due,
                             json.dumps(items), f.get("address") or None, f.get("palette") or None,
                             f.get("card") or None, f.get("wishes") or None,
                             [input_int(x, "Исключаемый материал") for x in f.getlist("exclude")] or None))
                order_id = cur.fetchone()["id"]
            db().commit()
            flash(f"Заказ № {order_id} оформлен", "success")
            return redirect(url_for("order_view", order_id=order_id))
        except psycopg2.Error as e:
            db().rollback()
            flash(pg_message(e), "danger")
            if e.pgcode == "FLW01":
                alternatives = json.loads(e.diag.message_detail or "[]")
                for alt in alternatives:
                    t = datetime.fromisoformat(alt["suggested_due"])
                    alt["date"], alt["time"] = t.strftime("%Y-%m-%d"), t.strftime("%H:%M")
                    alt["mine"] = any(s["shop_id"] == alt["shop_id"] for s in my_shops)

    products = q("""SELECT * FROM v_assortment WHERE shop_id=%s AND is_on_sale
                    ORDER BY is_available DESC, category, product""", (shop_id,))
    flowers = q("""SELECT m.material_id, m.name FROM material m JOIN material_type t USING (type_id)
                   WHERE t.name = 'Цветы' ORDER BY m.name""")
    tomorrow = (date.today() + timedelta(days=1)).isoformat()
    return render_template("order_new.html", shops=my_shops, shop_id=shop_id, products=products,
                           flowers=flowers, f=f, alternatives=alternatives, tomorrow=tomorrow, editing_id=None)


@app.route('/orders/<int:order_id>/edit', methods=['GET', 'POST'])
@login_required('grp_admin', 'grp_manager')
def order_edit(order_id):
    o = q('SELECT * FROM orders WHERE order_id=%s', (order_id,), one=True)
    if not o:
        abort(404)
    if o['status'] not in ('new', 'accepted'):
        abort(409, description='Редактировать можно только новый или принятый заказ')
    if request.method == 'POST':
        f = request.form
        due_date = input_date(f['due_date'], 'Дата выдачи')
        try:
            datetime.strptime(f['due_time'], '%H:%M')
        except ValueError:
            abort(400, description='Укажите время в формате ЧЧ:ММ')
        items = [{'product_id': input_int(k[4:], 'Товар'), 'qty': input_int(v, 'Количество', 0)}
                 for k,v in f.items() if k.startswith('qty_') and v and input_int(v, 'Количество', 0) > 0]
        ok, _ = ex('CALL sp_update_order(%s,%s::timestamptz,%s,%s::jsonb,%s,%s,%s,%s,%s)',
                   (order_id, f"{due_date} {f['due_time']}", f['kind'], json.dumps(items),
                    f.get('address') or None, f.get('palette') or None, f.get('card') or None,
                    f.get('wishes') or None, [input_int(x,'Исключаемый материал') for x in f.getlist('exclude')] or None))
        if ok:
            flash('Заказ обновлён', 'success')
            return redirect(url_for('order_view',order_id=order_id))
    else:
        customer = q('SELECT * FROM customer WHERE customer_id=%s',(o['customer_id'],),one=True)
        f = MultiDict({'phone':customer['phone'],'customer':customer['full_name'],'kind':o['kind'],
                      'due_date':o['due_at'].strftime('%Y-%m-%d'),'due_time':o['due_at'].strftime('%H:%M'),
                      'address':o['delivery_address'],'palette':o['color_palette'],'card':o['card_text'],
                      'wishes':o['wishes']})
        for item in q('SELECT product_id,quantity FROM order_item WHERE order_id=%s',(order_id,)):
            f[f"qty_{item['product_id']}"] = str(item['quantity'])
        for item in q('SELECT material_id FROM order_exclusion WHERE order_id=%s',(order_id,)):
            f.add('exclude',str(item['material_id']))
    return render_template('order_new.html', editing_id=order_id, shop_id=o['shop_id'],
                           shops=q('SELECT shop_id,name FROM shop WHERE shop_id=%s',(o['shop_id'],)),
                           products=q('''SELECT p.product_id,p.name AS product,c.name AS category,
                                               coalesce(oi.unit_price,sp.price) AS price,p.assembly_minutes,
                                               fn_max_producible(sp.shop_id,p.product_id) AS can_make,
                                               fn_max_producible(sp.shop_id,p.product_id)>0 AS is_available
                                          FROM shop_product sp JOIN product p USING(product_id)
                                          JOIN category c USING(category_id)
                                          LEFT JOIN order_item oi ON oi.product_id=p.product_id AND oi.order_id=%s
                                         WHERE sp.shop_id=%s AND ((sp.is_on_sale AND NOT p.is_archived) OR oi.order_id IS NOT NULL)
                                         ORDER BY c.name,p.name''',(order_id,o['shop_id'])),
                           flowers=q("SELECT m.material_id,m.name FROM material m JOIN material_type t USING(type_id) WHERE t.name='Цветы' ORDER BY m.name"),
                           f=f, alternatives=None, tomorrow=(date.today()+timedelta(days=1)).isoformat())


@app.route("/orders/<int:order_id>", methods=["GET", "POST"])
@login_required("grp_admin", "grp_manager", "grp_florist", "grp_seller", "grp_analyst")
def order_view(order_id):
    r = role()
    if request.method == "POST":
        f = request.form
        act = f["action"]
        if act == "status":
            if ex("UPDATE orders SET status=%s WHERE order_id=%s", (f["status"], order_id))[0]:
                flash(f"Статус изменён: {STATUS[f['status']]}", "success")
        elif act == "assign":
            if r == 'grp_seller':
                ok = ex('UPDATE orders SET courier_id=%s WHERE order_id=%s',
                        (f.get('courier_id') or None, order_id))[0]
            elif r in ('grp_admin', 'grp_manager'):
                ok = ex("UPDATE orders SET florist_id=%s, courier_id=%s WHERE order_id=%s",
                        (f.get("florist_id") or None, f.get("courier_id") or None, order_id))[0]
            else:
                abort(403)
            if ok:
                flash("Исполнители назначены", "success")
        elif act == "feedback":
            if ex("""INSERT INTO feedback (order_id, rating, comment) VALUES (%s,%s,%s)
                     ON CONFLICT (order_id) DO UPDATE SET rating=EXCLUDED.rating, comment=EXCLUDED.comment""",
                  (order_id, f["rating"], f.get("comment") or None))[0]:
                flash("Оценка клиента сохранена", "success")
        elif act == "delete":
            if ex("DELETE FROM orders WHERE order_id=%s", (order_id,))[0]:
                flash(f"Заказ № {order_id} удалён", "success")
                return redirect(url_for("orders"))
        return redirect(url_for("order_view", order_id=order_id))

    o = q("SELECT * FROM v_order_summary WHERE order_id=%s", (order_id,), one=True)
    if not o:
        abort(404)
    raw = q("SELECT florist_id, courier_id FROM orders WHERE order_id=%s", (order_id,), one=True)
    items = q("""SELECT p.name, oi.quantity, oi.unit_price, oi.quantity * oi.unit_price AS sum,
                        p.assembly_minutes * oi.quantity AS minutes
                   FROM order_item oi JOIN product p USING (product_id) WHERE order_id=%s""", (order_id,))
    recipe = q("""SELECT m.name, m.unit, sum(pm.quantity * oi.quantity) AS qty
                    FROM order_item oi JOIN product_material pm USING (product_id)
                    JOIN material m USING (material_id)
                   WHERE oi.order_id=%s
                     AND NOT EXISTS (SELECT 1 FROM order_exclusion x
                                      WHERE x.order_id = oi.order_id AND x.material_id = pm.material_id)
                   GROUP BY m.name, m.unit ORDER BY 1""", (order_id,))
    log = q("""SELECT l.*, e.short_name FROM order_status_log l
                LEFT JOIN v_employee_public e ON e.employee_id = l.changed_by
               WHERE order_id=%s ORDER BY changed_at""", (order_id,))
    staff = q("SELECT * FROM v_employee_public WHERE %s = ANY(shop_ids) ORDER BY short_name", (o["shop_id"],))
    nxt = [s for s in TRANSITIONS.get(o["status"], [])
           if not (s == "delivering" and o["kind"] != "delivery")
           and not (s == "completed" and o["status"] == "ready" and o["kind"] == "delivery")
           and (r in ("grp_admin", "grp_manager") or s in ROLE_STATUSES.get(r, set()))]
    if r == "grp_analyst":
        nxt = []
    return render_template("order_view.html", o=o, raw=raw, items=items, recipe=recipe, log=log, nxt=nxt,
                           florists=[s for s in staff if s["position"] == "Флорист"],
                           couriers=[s for s in staff if s["position"] == "Курьер"])


@app.route("/api/alternatives")
@login_required("grp_admin", "grp_manager", "grp_seller")
def api_alternatives():
    """Проверка мощности до оформления: возвращает причину и варианты."""
    a = request.args
    try:
        items = json.loads(a['items'])
    except json.JSONDecodeError:
        abort(400, description='Некорректный список позиций заказа')
    if not isinstance(items, list) or not items or not all(isinstance(i, dict) for i in items):
        abort(400, description='Укажите позиции заказа')
    items = [{'product_id': input_int(i.get('product_id'), 'Номер товара'),
              'qty': input_int(i.get('qty'), 'Количество')} for i in items]
    shop_id = input_int(a['shop_id'], 'Номер магазина')
    if not q('SELECT %s = ANY(fn_my_shops()) AS allowed', (shop_id,), one=True)['allowed']:
        abort(403)
    day = input_date(a['date'], 'Дата выдачи')
    try:
        datetime.strptime(a['time'], '%H:%M')
    except ValueError:
        abort(400, description='Укажите время в формате ЧЧ:ММ')
    if a['kind'] not in KIND:
        abort(400, description='Неизвестный способ получения')
    due = f"{day.isoformat()} {a['time']}"
    excluded = [input_int(x, "Исключаемый материал") for x in a.getlist("exclude")] or None
    exclude_order = input_int(a['order_id'], 'Номер заказа') if a.get('order_id') else None
    if exclude_order and not q('SELECT order_id FROM orders WHERE order_id=%s AND shop_id=%s', (exclude_order,shop_id), one=True):
        abort(403)
    reason = q("SELECT fn_check_capacity(%s, %s::timestamptz, fn_items_minutes(%s::jsonb), %s, %s) AS r",
               (shop_id, due, json.dumps(items), a["kind"], exclude_order), one=True)["r"]
    alts = [] if reason is None else q("SELECT * FROM fn_suggest_alternatives(%s, %s::timestamptz, %s::jsonb, %s, 3, %s)",
                                       (shop_id, due, json.dumps(items), a["kind"], excluded))
    return {"ok": reason is None, "reason": reason,
            "alternatives": [{**x, "suggested_due": x["suggested_due"].isoformat(),
                              "distance_km": float(x["distance_km"] or 0)} for x in alts]}



@app.route("/stock", methods=["GET", "POST"])
@login_required("grp_admin", "grp_manager", "grp_florist", "grp_analyst")
def stock():
    r = role()
    if request.method == "POST":
        f = request.form
        act = f["action"]
        if act == "adjust":
            if ex("CALL sp_adjust_stock(%s, %s)", (f["batch_id"], f["qty"]))[0]:
                flash("Остаток партии обновлён", "success")
        elif act == "receive_new":
            if ex("""INSERT INTO stock_batch (shop_id, material_id, supplier_id, qty_received, unit_cost, expires_on)
                     VALUES (%s,%s,%s,%s,%s,%s)""",
                  (f["shop_id"], f["material_id"], f.get("supplier_id") or None, f["qty"],
                   f.get("unit_cost") or None, f.get("expires_on") or None))[0]:
                flash("Поставка оприходована", "success")
        elif act == "request":
            if ex("""INSERT INTO purchase_request (shop_id, material_id, quantity, supplier_id, comment)
                     VALUES (%s,%s,%s,%s,%s)""",
                  (f["shop_id"], f["material_id"], f["qty"], f.get("supplier_id") or None,
                   f.get("comment") or None))[0]:
                flash("Заявка на закупку создана", "success")
        elif act == "req_status":
            if ex("UPDATE purchase_request SET status=%s, supplier_id=coalesce(%s::int, supplier_id) "
                  "WHERE request_id=%s", (f["status"], f.get("supplier_id") or None, f["request_id"]))[0]:
                flash("Статус заявки изменён", "success")
        elif act == "req_receive":
            if ex("CALL sp_receive_purchase(%s, %s, %s, %s)",
                  (f["request_id"], f["qty"], f.get("unit_cost") or 0, f.get("expires_on") or None))[0]:
                flash("Поставка по заявке оприходована, доступность букетов пересчитана", "success")
        elif act == "maintenance":
            if ex("CALL sp_daily_maintenance()")[0]:
                flash("Просроченные партии списаны, доступность пересчитана", "success")
        return redirect(request.full_path)

    a = request.args
    shop = input_int(a["shop"], "Номер магазина") if a.get("shop") else None
    cond = "true" if shop is None else "shop_id = %s"
    p = [] if shop is None else [shop]
    low = " AND in_stock < min_stock" if a.get("low") else ""
    stock_rows = q(f"SELECT * FROM v_stock WHERE {cond}{low} ORDER BY shop_name, material_type, material", p)
    expiring = q(f"SELECT * FROM v_batches_expiring WHERE {cond} ORDER BY expires_on", p)
    batches = q(f"""SELECT b.batch_id, b.shop_id, s.name AS shop_name, m.name AS material, m.unit,
                           b.qty_received, b.qty_left, b.received_at, b.expires_on, sp.name AS supplier
                      FROM stock_batch b JOIN shop s USING (shop_id) JOIN material m USING (material_id)
                      LEFT JOIN supplier sp USING (supplier_id)
                     WHERE b.qty_left > 0 {'' if shop is None else 'AND b.shop_id = %s'}
                     ORDER BY s.name, m.name, b.expires_on""", p) if r in ("grp_admin", "grp_manager") else []
    requests_ = q(f"""SELECT pr.*, s.name AS shop_name, m.name AS material, m.unit, sp.name AS supplier,
                             e.short_name AS author
                        FROM purchase_request pr JOIN shop s USING (shop_id) JOIN material m USING (material_id)
                        LEFT JOIN supplier sp USING (supplier_id)
                        LEFT JOIN v_employee_public e ON e.employee_id = pr.requested_by
                       WHERE {'true' if shop is None else 'pr.shop_id = %s'}
                       ORDER BY (pr.status IN ('received','rejected')), pr.created_at DESC LIMIT 100""", p)
    suppliers = q("SELECT supplier_id, name FROM supplier WHERE is_active ORDER BY name") \
        if r in ("grp_admin", "grp_manager", "grp_analyst") else []
    return render_template("stock.html", stock=stock_rows, expiring=expiring, batches=batches,
                           requests=requests_, suppliers=suppliers, shop=shop,
                           shops=q("SELECT shop_id, name FROM shop WHERE shop_id = ANY(fn_my_shops()) ORDER BY name"),
                           materials=q("SELECT material_id, name, unit FROM material ORDER BY name"))



def report_data(d_from, d_to):
    if input_date(d_from, 'Начало периода') > input_date(d_to, 'Конец периода'):
        abort(400, description='Начало периода должно быть не позже конца')
    return {
        "network": q("SELECT * FROM fn_report_network(%s, %s)", (d_from, d_to), one=True),
        "shops": q("SELECT * FROM fn_report_revenue(%s, %s)", (d_from, d_to)),
        "monthly": q("SELECT * FROM fn_report_monthly(%s, %s)", (d_from, d_to)),
        "products": q("SELECT * FROM fn_report_popularity(%s, %s)", (d_from, d_to)),
        "perf": q("SELECT * FROM fn_employee_performance(%s, %s)", (d_from, d_to)),
    }


@app.route("/reports")
@login_required("grp_admin", "grp_analyst")
def reports():
    d_to = request.args.get("to") or date.today().isoformat()
    d_from = request.args.get("from") or (date.today() - timedelta(days=90)).isoformat()
    data = report_data(d_from, d_to)
    months = sorted({r["month"] for r in data["monthly"]})
    shops_m = sorted({r["shop_name"] for r in data["monthly"]})
    series = {s: [float(next((r["revenue"] for r in data["monthly"]
                              if r["shop_name"] == s and r["month"] == m), 0)) for m in months] for s in shops_m}
    chart = {"months": [m.strftime("%m.%Y") for m in months], "series": series,
             "products": [p["product"] for p in data["products"]],
             "units": [int(p["units_sold"]) for p in data["products"]]}
    return render_template("reports.html", d=data, d_from=d_from, d_to=d_to, chart=chart)


@app.route("/reports/export.xlsx")
@login_required("grp_admin", "grp_analyst")
def reports_export():
    d_to = request.args.get("to") or date.today().isoformat()
    d_from = request.args.get("from") or (date.today() - timedelta(days=90)).isoformat()
    data = report_data(d_from, d_to)
    wb = Workbook()
    sheets = [
        ("Доход магазинов", data["shops"],
         [("shop_name", "Магазин"), ("orders_completed", "Выполнено заказов"), ("revenue", "Выручка, ₽"),
          ("avg_check", "Средний чек, ₽")]),
        ("Доход по месяцам", data["monthly"],
         [("month", "Месяц"), ("shop_name", "Магазин"), ("orders_completed", "Заказов"), ("revenue", "Выручка, ₽")]),
        ("Популярность", data["products"],
         [("popularity_rank", "Место"), ("product", "Позиция"), ("category", "Категория"),
          ("orders_count", "Заказов"), ("units_sold", "Продано, шт"), ("revenue", "Выручка, ₽")]),
        ("Сотрудники", data["perf"],
         [("full_name", "Сотрудник"), ("position_name", "Должность"), ("orders_total", "Заказов"),
          ("completion_rate", "Доля выполненных"), ("avg_assembly_min", "Ср. время сборки, мин"),
          ("speed_index", "Индекс скорости"), ("on_time_rate", "Доля в срок"), ("avg_rating", "Ср. оценка"),
          ("revenue", "Выручка, ₽"), ("score", "Итоговый балл"), ("rank_in_position", "Место в должности"),
          ("improve", "Область для улучшения")]),
    ]
    head_fill = PatternFill("solid", fgColor="DDEBDD")
    for i, (title, rows, cols) in enumerate(sheets):
        ws = wb.active if i == 0 else wb.create_sheet()
        ws.title = title
        ws.append([c[1] for c in cols])
        for cell in ws[1]:
            cell.font, cell.fill = Font(bold=True), head_fill
        for r in rows:
            ws.append([float(r[k]) if hasattr(r[k], "as_integer_ratio") and not isinstance(r[k], int)
                       else r[k] for k, _ in cols])
        for col in ws.columns:
            ws.column_dimensions[col[0].column_letter].width = max(12, min(45, max(len(str(c.value or "")) for c in col) + 2))
    n = data["network"]
    ws = wb.create_sheet("Сеть", 0)
    ws.append(["Показатель", "Значение"])
    ws.append(["Период отчёта", f"{d_from} — {d_to}"])
    ws.append(["Выполнено заказов за период", n["orders_completed"]])
    ws.append(["Общий доход сети, ₽", float(n["revenue"])])
    ws.append(["Средний чек, ₽", float(n["avg_check"] or 0)])
    ws.append(["Текущий месяц в пределах периода, ₽", float(n["revenue_this_month"])])
    ws.column_dimensions["A"].width, ws.column_dimensions["B"].width = 32, 24
    buf = io.BytesIO()
    wb.save(buf)
    buf.seek(0)
    return send_file(buf, as_attachment=True, download_name=f"flower_report_{d_from}_{d_to}.xlsx",
                     mimetype="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")


# ---------------------------------------------------------------------------
# Администрирование пользователей
# ---------------------------------------------------------------------------
@app.route("/users", methods=["GET", "POST"])
@login_required("grp_admin")
def users():
    if request.method == "POST":
        f = request.form
        if f["action"] == "state":
            if ex("CALL sp_admin_set_user_state(%s, %s, %s)",
                  (f["user_id"], f["active"] == "1", f.get("password") or None))[0]:
                flash("Учётная запись обновлена", "success")
        elif f["action"] == "create":
            if ex("CALL sp_admin_create_user(%s, %s, %s, %s)",
                  (f["employee_id"], f["login"], f["password"], "db_role" in f))[0]:
                flash("Учётная запись создана", "success")
        return redirect(url_for("users"))
    rows = q("""SELECT u.user_id, u.login, u.is_active, u.failed_attempts, u.created_at, u.last_login_at,
                       left(u.password_hash, 7) || '…' AS hash_prefix,
                       concat_ws(' ', e.last_name, e.first_name) AS name, p.name AS position, p.db_group
                  FROM app_user u JOIN employee e USING (employee_id) JOIN position p USING (position_id)
                 ORDER BY u.is_active, p.position_id, u.login""")
    free = q("""SELECT e.employee_id, concat_ws(' ', e.last_name, e.first_name, e.middle_name) AS name,
                       p.name AS position
                  FROM employee e JOIN position p USING (position_id)
                 WHERE p.db_group IS NOT NULL AND e.is_active
                   AND NOT EXISTS (SELECT 1 FROM app_user u WHERE u.employee_id = e.employee_id)
                 ORDER BY 2""")
    groups = q("""SELECT r.rolname AS grp,
                         (SELECT string_agg(m.rolname, ', ' ORDER BY m.rolname) FROM pg_auth_members am
                            JOIN pg_roles m ON m.oid = am.member
                           WHERE am.roleid = r.oid AND m.rolname <> 'flower_app') AS members
                    FROM pg_roles r WHERE r.rolname LIKE 'grp\\_%%' ORDER BY 1""")
    return render_template("users.html", rows=rows, free=free, groups=groups)


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=int(os.environ.get("PORT", 5000)), debug=False)
